import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veserve_vphone/src/services/pjsip_service.dart';

class _DiagnosticPhone extends PjsipService {
  @override
  PjsipUIState build() => PjsipUIState(logs: []);

  void simulate(PjsipUIState next) => state = next;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProviderContainer container;
  late _DiagnosticPhone phone;
  final owner = Object();
  setUp(() {
    container = ProviderContainer(
      overrides: [pjsipServiceProvider.overrideWith(_DiagnosticPhone.new)],
    );
    phone = container.read(pjsipServiceProvider.notifier) as _DiagnosticPhone;
    addTearDown(container.dispose);
  });

  test('电话服务未启动时只读取系统路由和权限，设备枚举保留待检测', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const routeChannel = MethodChannel('voip_desk/audio_device_changes');
    const permissionChannel = MethodChannel('voip_desk/audio_permission');
    final methods = <String>[];
    messenger.setMockMethodCallHandler(routeChannel, (call) async {
      methods.add(call.method);
      return {
        'output': {'id': 'usb', 'name': 'USB headset'},
      };
    });
    messenger.setMockMethodCallHandler(permissionChannel, (call) async {
      methods.add(call.method);
      return 'denied';
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(routeChannel, null);
      messenger.setMockMethodCallHandler(permissionChannel, null);
    });
    final initial = container.read(pjsipServiceProvider);
    final snapshot = await phone.readDiagnosticAudio();
    expect(snapshot.outputName, 'USB headset');
    expect(snapshot.inputName, isNull);
    expect(snapshot.hasCapture, isNull);
    expect(snapshot.hasPlayback, isNull);
    expect(
      snapshot.permission,
      Platform.isMacOS
          ? PjsipMicrophonePermissionStatus.denied
          : PjsipMicrophonePermissionStatus.unsupported,
    );
    expect(methods, [
      'readAudioRoute',
      if (Platform.isMacOS) 'microphoneAuthorizationStatus',
    ]);
    expect(container.read(pjsipServiceProvider), same(initial));
  });

  test('已有来电、正在拨号和引擎未就绪时不会启动试听', () async {
    final initial = container.read(pjsipServiceProvider);
    for (final kind in DiagnosticAudioTestKind.values) {
      phone.simulate(initial);
      expect(
        await phone.runDiagnosticAudioTest(kind, owner),
        DiagnosticAudioTestResult.unavailable,
      );
      phone.simulate(
        initial.copyWith(
          isInitialized: true,
          pendingDial: (accountId: 1, number: '123'),
        ),
      );
      expect(
        await phone.runDiagnosticAudioTest(kind, owner),
        DiagnosticAudioTestResult.busy,
      );
      phone.simulate(
        initial.copyWith(
          isInitialized: true,
          calls: {
            7: CallInfo(
              callId: 7,
              state: 2,
              remoteUri: 'sip:test@example.invalid',
            ),
          },
        ),
      );
      expect(
        await phone.runDiagnosticAudioTest(kind, owner),
        DiagnosticAudioTestResult.busy,
      );
    }
  });

  test('诊断退出时保留音频设置页已经开启的测试', () async {
    final initial = container
        .read(pjsipServiceProvider)
        .copyWith(
          isInitialized: true,
          isMicrophoneTesting: true,
          microphoneTestPhase: PjsipMicrophoneTestPhase.recording,
        );
    phone.simulate(initial);
    expect(
      await phone.runDiagnosticAudioTest(
        DiagnosticAudioTestKind.speaker,
        owner,
      ),
      DiagnosticAudioTestResult.busy,
    );
    phone.cancelDiagnosticAudioTest(owner);
    expect(container.read(pjsipServiceProvider), same(initial));
  });

  test('权限查询期间只允许发起窗口取消，异步返回后不会重新打开麦克风', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('voip_desk/audio_permission');
    final permission = Completer<String>();
    messenger.setMockMethodCallHandler(channel, (_) => permission.future);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final initial = container
        .read(pjsipServiceProvider)
        .copyWith(isInitialized: true);
    phone.simulate(initial);
    final pending = phone.runDiagnosticAudioTest(
      DiagnosticAudioTestKind.microphone,
      owner,
    );
    phone.cancelDiagnosticAudioTest(Object());
    expect(
      await phone.runDiagnosticAudioTest(
        DiagnosticAudioTestKind.speaker,
        Object(),
      ),
      DiagnosticAudioTestResult.busy,
    );
    phone.cancelDiagnosticAudioTest(owner);
    expect(await pending, DiagnosticAudioTestResult.interrupted);
    permission.complete('authorized');
    await Future<void>.delayed(Duration.zero);
    expect(container.read(pjsipServiceProvider), same(initial));
  }, skip: !Platform.isMacOS);
}
