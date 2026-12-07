import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart' show Connectivity;
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veserve_vphone/l10n/app_localizations.dart';
import 'package:veserve_vphone/main.dart';
import 'package:veserve_vphone/src/services/pjsip_service.dart';

class _Network extends ConnectivityPlatform {
  late final Completer<List<ConnectivityResult>> pending = Completer();
  int reads = 0;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() {
    reads++;
    return pending.future;
  }
}

class _Phone extends PjsipService {
  _Phone() : super(connectivity: Connectivity());

  void setLines(Iterable<SipAccountInfo> lines, {required int defaultId}) {
    state = state.copyWith(
      accounts: {for (final line in lines) line.accId: line},
      defaultAccountId: defaultId,
    );
  }

  @override
  PjsipUIState build() => PjsipUIState(
    logs: [PjsipLog('Existing log entry')],
    accounts: {
      7: SipAccountInfo(
        accId: 7,
        username: '8002',
        host: 'example.invalid',
        registrationEnabled: false,
        password: 'private-test-password',
      ),
    },
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Network network;

  setUp(() {
    final original = ConnectivityPlatform.instance;
    network = _Network();
    ConnectivityPlatform.instance = network;
    addTearDown(() => ConnectivityPlatform.instance = original);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const audioChannel = MethodChannel('voip_desk/audio_device_changes');
    const permissionChannel = MethodChannel('voip_desk/audio_permission');
    messenger.setMockMethodCallHandler(permissionChannel, (call) async {
      expect(call.method, 'microphoneAuthorizationStatus');
      return 'authorized';
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(permissionChannel, null),
    );
    messenger.setMockMethodCallHandler(audioChannel, (call) async {
      expect(call.method, 'readAudioRoute');
      return {
        'input': {'id': 'mic', 'name': 'USB microphone'},
        'output': {'id': 'display', 'name': 'Desk display'},
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(audioChannel, null));
  });

  testWidgets('诊断页弹窗自动检测、可复检，关闭保留日志，每次完成仅追加一条摘要', (tester) async {
    Future<void> render() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    tester.view.physicalSize = const Size(1100, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = ProviderContainer(
      overrides: [pjsipServiceProvider.overrideWith(_Phone.new)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const MyApp()),
    );
    await tester.pump();
    final start = find.byKey(const Key('phoneDiagnosticsStart'));
    expect(start, findsNothing);
    final text = AppLocalizations.of(
      tester.element(find.byType(Scaffold).first),
    );
    await tester.tap(find.byTooltip(text.settings));
    await render();
    await tester.tap(find.text(text.settingsDiagnostics));
    await render();
    expect(find.text(text.diagnosticsExportLogs), findsOneWidget);
    final resultLog = container.read(pjsipServiceProvider).logs.first;
    await tester.tap(start);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(network.reads, 1);
    expect(find.byKey(const Key('phoneDiagnosticsDialog')), findsOneWidget);
    final rerun = find.byKey(const Key('phoneDiagnosticsRerun'));
    expect(rerun, findsNothing);
    network.pending.complete([ConnectivityResult.ethernet]);
    await render();
    expect(
      find.descendant(
        of: find.byKey(const Key('phoneDiagnosticsDialog')),
        matching: find.text('8002'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('phoneDiagnosticsDialog')),
        matching: find.textContaining('Desk display'),
      ),
      findsOneWidget,
    );
    expect(rerun, findsOneWidget);
    await tester.tap(rerun);
    await render();
    expect(network.reads, 2);
    await tester.tap(find.byKey(const Key('phoneDiagnosticsClose')));
    await render();
    expect(start, findsOneWidget);
    expect(find.byKey(const Key('phoneDiagnosticsDialog')), findsNothing);
    final logs = container.read(pjsipServiceProvider).logs;
    expect(logs.first, same(resultLog));
    final summaries = logs.where((log) => log.message.startsWith('[一键诊断]'));
    expect(summaries, hasLength(2));
    expect(summaries.first.message, contains('有线网络'));
    expect(summaries.first.message, isNot(contains('private-test-password')));
    expect(tester.takeException(), isNull);
  });

  test('六条线路保持开始时的顺序和默认标记，跳过检测中被替换的线路', () async {
    final container = ProviderContainer(
      overrides: [pjsipServiceProvider.overrideWith(_Phone.new)],
    );
    addTearDown(container.dispose);
    final phone = container.read(pjsipServiceProvider.notifier) as _Phone;
    addTearDown(phone.clearLogs);
    const ids = [6, 1, 5, 3, 8, 2];
    const defaultId = 8;
    final lines = [
      for (final id in ids)
        SipAccountInfo(
          accId: id,
          username: '80$id',
          host: 'original.invalid',
          registrationEnabled: id.isEven,
        ),
    ];
    phone.setLines(lines, defaultId: defaultId);

    final reports = <PhoneDiagnosticProgress>[];
    await for (final report in phone.runPhoneDiagnostics()) {
      if (reports.isEmpty) {
        // 网络查询尚未完成。模拟账号 ID 被复用，同时调整顺序和默认线路。
        phone.setLines([
          for (final line in lines.reversed)
            line.accId == defaultId ? line.copyWith(host: 'new.invalid') : line,
        ], defaultId: 2);
        network.pending.complete([ConnectivityResult.ethernet]);
      }
      reports.add(report);
      final rows = report.items.where(
        (item) => item.kind == PhoneDiagnosticKind.line,
      );
      expect(rows.map((item) => item.account!.accId), ids);
      expect(
        rows.singleWhere((item) => item.isDefaultLine).account!.accId,
        defaultId,
      );
    }

    expect(reports.where((report) => report.isComplete), hasLength(1));
    final rows = reports.last.items.where(
      (item) => item.kind == PhoneDiagnosticKind.line,
    );
    expect(rows.map((item) => item.line?.reason), [
      SipLineDiagnosticReason.engineUnavailable,
      SipLineDiagnosticReason.disabled,
      SipLineDiagnosticReason.disabled,
      SipLineDiagnosticReason.disabled,
      SipLineDiagnosticReason.unavailableAccount,
      SipLineDiagnosticReason.engineUnavailable,
    ]);
    final replaced = rows.singleWhere((item) => item.isDefaultLine);
    expect(replaced.account!.host, 'original.invalid');
    expect(replaced.line!.signaling, SipLineSignaling.skipped);
  });

  test('关闭未完成的诊断不会留下完成摘要', () async {
    final container = ProviderContainer(
      overrides: [pjsipServiceProvider.overrideWith(_Phone.new)],
    );
    addTearDown(container.dispose);
    final service = container.read(pjsipServiceProvider.notifier);
    final first = await service.runPhoneDiagnostics().first;
    expect(first.isComplete, isFalse);
    network.pending.complete([ConnectivityResult.ethernet]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(container.read(pjsipServiceProvider).logs, hasLength(1));
  });

  test('OPTIONS 的拒绝响应与 REGISTER 的拒绝分别说明', () {
    final text = lookupAppLocalizations(const Locale('en'));
    final account = SipAccountInfo(
      accId: 1,
      username: '8001',
      host: 'example.invalid',
    );
    final item = PhoneDiagnosticItem(
      PhoneDiagnosticKind.line,
      account: account,
      status: PhoneDiagnosticStatus.passed,
      line: const SipLineDiagnosticResult(
        registration: SipLineRegistration.registered,
        signaling: SipLineSignaling.responded,
        evidence: SipLineEvidence.options,
        sipCode: 405,
        registrationCode: 200,
      ),
    );
    final detail = PhoneDiagnosticLocalizer.detail(text, item);
    expect(detail, contains('OPTIONS 405'));
    expect(detail, contains('REGISTER 200'));
    expect(detail, contains('Account registered'));
    expect(detail, isNot(contains('rejected')));
  });
}
