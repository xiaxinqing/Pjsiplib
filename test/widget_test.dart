import 'dart:ui';

import 'package:drift/native.dart';
import 'package:flutter/material.dart'
    show
        Dialog,
        FilledButton,
        Icons,
        Material,
        MaterialType,
        MenuItemButton,
        SizedBox,
        OutlinedButton,
        TextField,
        ValueKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:veserve_vphone/l10n/app_localizations.dart';
import 'package:veserve_vphone/main.dart';
import 'package:veserve_vphone/src/services/call_history_database.dart';
import 'package:veserve_vphone/src/services/contact_service.dart';
import 'package:veserve_vphone/src/services/pjsip_service.dart';

class FakePjsipService extends PjsipService {
  @override
  PjsipUIState build() => PjsipUIState(logs: []);

  void setPlayingRecordingIdForTest(int? recordingId) {
    state = state.copyWith(playingRecordingId: recordingId);
  }

  void setAccountsForTest(
    List<SipAccountInfo> accounts, {
    bool network = true,
    int? dialingAccount,
    String number = "123",
  }) {
    state = state.copyWith(
      isInitialized: true,
      isNetworkAvailable: network,
      pendingDial: dialingAccount == null
          ? null
          : (accountId: dialingAccount, number: number),
      accounts: {for (final account in accounts) account.accId: account},
      defaultAccountId: accounts.first.accId,
    );
  }

  void acceptPendingDialForTest() {
    final pending = state.pendingDial!;
    final call = CallInfo(
      callId: 7,
      accountId: pending.accountId,
      state: 1,
      remoteUri: 'sip:${pending.number}@example.com',
    );
    state = state.copyWith(
      pendingDial: null,
      activeCallId: call.callId,
      calls: {...state.calls, call.callId: call},
    );
  }
}

class FakeActiveCallPjsipService extends PjsipService {
  @override
  PjsipUIState build() {
    final connectedAt = DateTime.now().subtract(const Duration(seconds: 20));
    return PjsipUIState(
      logs: [],
      isInitialized: true,
      calls: {
        1: CallInfo(
          callId: 1,
          state: 5,
          remoteUri: 'sip:6545@example.com',
          connectedAt: connectedAt,
          mediaConnectedAt: connectedAt,
        ),
      },
    );
  }

  void finishCallForTest() {
    state = state.copyWith(calls: const {}, activeCallId: null);
  }
}

void main() {
  test('网络恢复状态可以独立记录', () {
    final offline = PjsipUIState(logs: []).copyWith(
      isNetworkAvailable: false,
      networkState: PjsipNetworkState.offline,
    );

    expect(offline.isNetworkAvailable, isFalse);
    expect(offline.networkState, PjsipNetworkState.offline);
  });

  test('会议暂停时保留原会议成员和中断通话', () {
    final state = PjsipUIState(
      logs: [],
      conferenceCallIds: const {1, 2},
      isConferencePaused: true,
      conferenceInterruptionCallId: 3,
      activeCallId: 3,
    );

    expect(state.hasConference, isTrue);
    expect(state.isConferenceActive, isFalse);
    expect(state.isInConference(1), isTrue);
    expect(state.conferenceInterruptionCallId, 3);
  });

  test('单路麦克风静音不影响其他通话或全局设置', () {
    final state = PjsipUIState(logs: [], microphoneMutedCallIds: const {1});

    expect(state.isMicrophoneMuted, isFalse);
    expect(state.isMicrophoneMutedForCall(1), isTrue);
    expect(state.isMicrophoneMutedForCall(2), isFalse);
  });

  test('会议麦克风状态要求全部成员静音且服从全局静音', () {
    final partiallyMuted = PjsipUIState(
      logs: [],
      conferenceCallIds: const {1, 2},
      microphoneMutedCallIds: const {1},
    );
    final fullyMuted = partiallyMuted.copyWith(
      microphoneMutedCallIds: const {1, 2},
    );
    final globallyMuted = partiallyMuted.copyWith(isMicrophoneMuted: true);

    expect(partiallyMuted.isConferenceMicrophoneMuted, isFalse);
    expect(fullyMuted.isConferenceMicrophoneMuted, isTrue);
    expect(globallyMuted.isConferenceMicrophoneMuted, isTrue);
  });

  test('断开连接时账号状态应回到未登录', () {
    final disconnected = PjsipUIState(
      logs: [],
      isInitialized: true,
      accId: 0,
      host: '139.59.100.15',
    ).copyWith(isInitialized: false, accId: -1, host: '');

    expect(disconnected.isInitialized, isFalse);
    expect(disconnected.accId, -1);
    expect(disconnected.host, isEmpty);
  });

  test('多线路状态可以记录默认外呼线路', () {
    final account6523 = SipAccountInfo(
      accId: 0,
      username: '6523',
      host: '139.59.100.15',
      registrationStatus: 200,
      registrationStatusText: 'OK',
    );
    final account6529 = SipAccountInfo(
      accId: 1,
      username: '6529',
      host: '139.59.100.15',
      registrationStatus: 200,
      registrationStatusText: 'OK',
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {0: account6523, 1: account6529},
      defaultAccountId: 1,
      accId: 1,
      host: account6529.host,
    );

    expect(state.accounts.length, 2);
    expect(state.defaultAccount?.username, '6529');
    expect(state.hasRegisteredAccount, isTrue);
  });

  test('注册失败线路不能被当成在线或外呼默认线路', () {
    final failedAccount = SipAccountInfo(
      accId: 1,
      username: '65299',
      host: '139.59.100.15',
      registrationStatus: 401,
      registrationStatusText: 'Unauthorized',
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {1: failedAccount},
      defaultAccountId: 1,
      accId: 1,
      host: failedAccount.host,
    );

    expect(state.hasRegisteredAccount, isFalse);
    expect(state.bestOutgoingAccount, isNull);
  });

  test('默认线路失败时优先选择已注册线路外呼', () {
    final failedAccount = SipAccountInfo(
      accId: 1,
      username: '65299',
      host: '139.59.100.15',
      registrationStatus: 401,
      registrationStatusText: 'Unauthorized',
    );
    final registeredAccount = SipAccountInfo(
      accId: 2,
      username: '6529',
      host: '139.59.100.15',
      registrationStatus: 200,
      registrationStatusText: 'OK',
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {1: failedAccount, 2: registeredAccount},
      defaultAccountId: 1,
    );

    expect(state.bestOutgoingAccount?.username, '6529');
    expect(state.hasRegisteredAccount, isTrue);
  });

  test('注销成功的线路即使返回 200 也不应算在线', () {
    final pausedAccount = SipAccountInfo(
      accId: 1,
      username: '6529',
      host: '139.59.100.15',
      registrationStatus: 200,
      registrationStatusText: 'OK',
      registrationExpires: 0,
      registrationEnabled: false,
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {1: pausedAccount},
      defaultAccountId: 1,
    );

    expect(pausedAccount.isRegistered, isFalse);
    expect(state.bestOutgoingAccount, isNull);
    expect(state.hasRegisteredAccount, isFalse);
  });

  test('暂停确认中的线路不能因为旧 expires 被当成在线', () {
    final pausingAccount = SipAccountInfo(
      accId: 1,
      username: '6529',
      host: '139.59.100.15',
      registrationStatus: 200,
      registrationStatusText: 'OK',
      registrationExpires: 299,
      registrationEnabled: false,
      registrationActionInProgress: true,
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {1: pausingAccount},
      defaultAccountId: 1,
    );

    expect(pausingAccount.isRegistered, isFalse);
    expect(state.bestOutgoingAccount, isNull);
    expect(state.hasRegisteredAccount, isFalse);
  });

  test('注册操作中线路不应被当成在线', () {
    final registeringAccount = SipAccountInfo(
      accId: 1,
      username: '6529',
      host: '139.59.100.15',
      registrationStatus: null,
      registrationStatusText: '注册中',
      registrationActionInProgress: true,
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {1: registeringAccount},
      defaultAccountId: 1,
    );

    expect(registeringAccount.isRegistered, isFalse);
    expect(state.bestOutgoingAccount, isNull);
    expect(state.hasRegisteredAccount, isFalse);
  });

  test('通话可以关联到具体线路', () {
    final account = SipAccountInfo(
      accId: 7,
      username: '售后',
      host: 'pbx.example.com',
    );
    final call = CallInfo(
      callId: 3,
      state: 2,
      remoteUri: 'sip:10086@pbx.example.com',
      accountId: 7,
    );
    final state = PjsipUIState(
      logs: [],
      accounts: {7: account},
      calls: {3: call},
    );

    expect(state.accountForCall(call)?.username, '售后');
  });

  test('联系人备用号码可以被识别为重复号码', () {
    final existing = ContactEntry(
      id: 'contact-a',
      name: '客户 A',
      number: '10086',
      phones: const [
        ContactPhoneEntry(label: '默认', number: '10086', isPrimary: true),
        ContactPhoneEntry(label: '备用', number: '20086'),
      ],
    );
    final state = ContactBookState(contacts: [existing]);

    final conflict = state.findPhoneConflict(const [
      ContactPhoneEntry(label: '手机', number: '20086'),
    ]);

    expect(conflict?.contact.id, 'contact-a');
    expect(conflict?.phone.label, '备用');
  });

  test('保存联系人后会自动关联已有通话记录', () async {
    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);

    final startedAt = DateTime(2026, 7, 23, 10);
    await database.recordCall(
      callId: 88,
      direction: CallHistoryDirection.outbound,
      status: CallHistoryStatus.completed,
      remoteUri: 'sip:10086@pbx.example.com',
      phoneNumber: '10086',
      startedAt: startedAt,
      answeredAt: startedAt.add(const Duration(seconds: 2)),
      endedAt: startedAt.add(const Duration(seconds: 32)),
    );
    await database.recordCall(
      callId: 89,
      direction: CallHistoryDirection.inbound,
      status: CallHistoryStatus.missed,
      remoteUri: 'sip:20086@pbx.example.com',
      phoneNumber: '20086',
      startedAt: startedAt.add(const Duration(minutes: 1)),
      endedAt: startedAt.add(const Duration(minutes: 1, seconds: 8)),
    );

    await database.upsertContact(
      StoredContactRow(
        id: 'contact-10086',
        name: '移动客服',
        number: '10086',
        phones: const [
          StoredContactPhoneRow(label: '热线', number: '10086', isPrimary: true),
          StoredContactPhoneRow(label: '备用', number: '20086', isPrimary: false),
        ],
        company: '客户中心',
        department: '热线',
        remark: '',
        isFavorite: true,
        createdAt: startedAt,
        updatedAt: startedAt,
      ),
    );

    final contact = await database.findContactByPhoneNumber('10086');
    final backupContact = await database.findContactByPhoneNumber('20086');
    final entries = await database
        .watchRecentForContact(
          contactId: 'contact-10086',
          phoneNumber: '10086',
          phoneNumbers: const ['10086', '20086'],
        )
        .first;

    expect(contact?.name, '移动客服');
    expect(backupContact?.id, 'contact-10086');
    expect(contact?.phones, hasLength(2));
    expect(entries, hasLength(2));
    expect(entries.map((entry) => entry.contactId).toSet(), {'contact-10086'});
    expect(entries.map((entry) => entry.displayName).toSet(), {'移动客服'});
  });

  test('通话备注会保存到通话记录', () async {
    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);

    final startedAt = DateTime(2026, 7, 24, 9);
    await database.recordCall(
      callId: 90,
      direction: CallHistoryDirection.outbound,
      status: CallHistoryStatus.completed,
      remoteUri: 'sip:10010@pbx.example.com',
      phoneNumber: '10010',
      startedAt: startedAt,
      answeredAt: startedAt.add(const Duration(seconds: 3)),
      endedAt: startedAt.add(const Duration(seconds: 63)),
      note: '客户要求下午回访',
    );

    final entries = await database.watchRecent(keyword: '回访', limit: 1).first;

    expect(entries, hasLength(1));
    expect(entries.single.note, '客户要求下午回访');

    await database.updateEntryNote(entries.single.id, '客户已确认明天回访');
    final updated = await database.watchRecent(keyword: '明天', limit: 1).first;
    expect(updated.single.note, '客户已确认明天回访');

    await database.updateEntryNote(entries.single.id, '');
    final cleared = await database.watchRecent(limit: 1).first;
    expect(cleared.single.note, isNull);
  });

  test('数据库关闭会等待已接受的写入并拒绝新写入', () async {
    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final startedAt = DateTime(2026, 7, 31, 10);

    final writes = List<Future<void>>.generate(
      20,
      (index) => database.recordCall(
        callId: index,
        direction: CallHistoryDirection.outbound,
        status: CallHistoryStatus.canceled,
        remoteUri: 'sip:$index@pbx.example.com',
        phoneNumber: '$index',
        startedAt: startedAt.add(Duration(seconds: index)),
        endedAt: startedAt.add(Duration(seconds: index + 1)),
      ),
    );

    final closeFuture = database.close();
    await Future.wait(writes);
    await closeFuture;

    await expectLater(database.clearAll(), throwsA(isA<StateError>()));
  });

  test('进程退出准备会等待写入但不主动关闭数据库连接', () async {
    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final startedAt = DateTime(2026, 8, 3, 10);

    final write = database.recordCall(
      callId: 101,
      direction: CallHistoryDirection.outbound,
      status: CallHistoryStatus.canceled,
      remoteUri: 'sip:101@pbx.example.com',
      phoneNumber: '101',
      startedAt: startedAt,
      endedAt: startedAt.add(const Duration(seconds: 1)),
    );

    await database.prepareForProcessExit();
    await write;

    final rows = await database.listRecentPage(limit: 10);
    expect(rows, hasLength(1));
    await expectLater(database.clearAll(), throwsA(isA<StateError>()));
  });

  testWidgets('VoIP 主界面可以正常构建', (WidgetTester tester) async {
    tester.binding.platformDispatcher.localesTestValue = const [
      Locale('zh', 'CN'),
    ];
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
        child: const MyApp(),
      ),
    );
    await tester.pump();

    expect(find.text('VPhone'), findsOneWidget);
    expect(find.text('拨号'), findsWidgets);
    expect(find.byIcon(AppIcons.settings), findsOneWidget);
  });

  testWidgets('账号线路按配置显示 STUN，更多菜单跟随线路状态', (tester) async {
    Future<void> pumpTransition() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
    }

    tester.view.physicalSize = const Size(920, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.binding.platformDispatcher.localesTestValue = const [Locale('en')];
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
        child: const MyApp(),
      ),
    );
    final phone =
        ProviderScope.containerOf(
              tester.element(find.byType(MyApp)),
            ).read(pjsipServiceProvider.notifier)
            as FakePjsipService;
    final online = SipAccountInfo(
      accId: 1,
      username: '100',
      host: 'example.test',
      registrationStatus: 200,
      iceConfig: const IceConfig(stunEnabled: true),
    );
    final disabled = online.copyWith(
      accId: 2,
      username: '101',
      registrationEnabled: false,
      iceConfig: const IceConfig(enabled: true),
    );
    await tester.pump();
    await tester.tap(find.byIcon(AppIcons.settings));
    await pumpTransition();
    phone.setAccountsForTest([online, disabled]);
    await pumpTransition();
    Finder inLine(int id, Finder target) => find.descendant(
      of: find.byKey(ValueKey('settings-account-$id')),
      matching: target,
    );
    expect(inLine(1, find.text(l10n.accountStatusOnline)), findsOneWidget);
    expect(inLine(2, find.text(l10n.accountStatusDisabled)), findsOneWidget);
    void expectStatusGap(int id, String label, String name) {
      final statusRight = tester.getTopRight(inLine(id, find.text(label))).dx;
      final nameLeft = tester.getTopLeft(inLine(id, find.text(name))).dx;
      expect(nameLeft - statusRight, closeTo(4, 0.01));
    }

    expectStatusGap(1, l10n.accountStatusOnline, '100');
    expectStatusGap(2, l10n.accountStatusDisabled, '101');
    final onlineLabel = inLine(1, find.text(l10n.accountStatusOnline));
    final disabledLabel = inLine(2, find.text(l10n.accountStatusDisabled));
    expect(
      tester.getSize(onlineLabel).width,
      lessThan(tester.getSize(disabledLabel).width),
    );
    expect(
      tester.getTopLeft(onlineLabel).dx,
      tester.getTopLeft(disabledLabel).dx,
    );
    for (final id in [1, 2]) {
      final dot = inLine(id, find.byIcon(Icons.circle));
      final detail = inLine(id, find.textContaining('example.test'));
      expect(tester.getTopLeft(dot).dx, tester.getTopLeft(detail).dx);
    }
    expect(inLine(1, find.textContaining('STUN')), findsOneWidget);
    expect(inLine(2, find.textContaining('STUN')), findsNothing);
    expect(inLine(2, find.textContaining('ICE')), findsOneWidget);
    expect(inLine(2, find.text(l10n.sidebarEnableLine)), findsOneWidget);
    expect(inLine(1, find.text(l10n.sidebarEditLine)), findsNothing);
    expect(inLine(1, find.text(l10n.sidebarDisableLine)), findsOneWidget);
    expect(
      inLine(1, find.text(l10n.accountSettingsDefaultOutgoing)),
      findsOneWidget,
    );
    expect(find.text(l10n.sidebarDeleteLine), findsNothing);
    await tester.tap(inLine(1, find.byIcon(AppIcons.more)));
    await pumpTransition();
    Finder action(String label) => find.widgetWithText(MenuItemButton, label);
    expect(action(l10n.sidebarRefreshLine), findsOneWidget);
    expect(action(l10n.sidebarDisableLine), findsNothing);
    expect(action(l10n.sidebarEditLine), findsOneWidget);
    expect(action(l10n.accountSettingsSetDefault), findsNothing);
    expect(action(l10n.sidebarRestartLine), findsOneWidget);
    phone.setAccountsForTest([
      online.copyWith(registrationActionInProgress: true),
      disabled,
    ]);
    await tester.pump();
    expect(
      tester.widget<MenuItemButton>(action(l10n.sidebarDeleteLine)).onPressed,
      isNull,
    );
    await tester.tap(inLine(1, find.byIcon(AppIcons.more)));
    await pumpTransition();
    await tester.tap(inLine(2, find.byIcon(AppIcons.more)));
    await pumpTransition();
    expect(action(l10n.sidebarRefreshLine), findsNothing);
    await tester.tap(action(l10n.sidebarDeleteLine));
    await pumpTransition();
    expect(find.text(l10n.sidebarDeleteLineQuestion), findsOneWidget);
    await tester.tap(find.text(l10n.commonCancel));
    await pumpTransition();
    expect(inLine(2, find.text('101')), findsOneWidget);
    final failed = online.copyWith(registrationStatus: 403);
    final other = disabled.copyWith(registrationEnabled: true);
    phone.setAccountsForTest(
      [failed, other],
      network: false,
      dialingAccount: 2,
    );
    await pumpTransition();
    expect(
      inLine(1, find.text(l10n.accountSettingsDefaultOutgoing)),
      findsOneWidget,
    );
    expect(inLine(1, find.text(l10n.accountStatusFailed)), findsOneWidget);
    expectStatusGap(1, l10n.accountStatusFailed, '100');
    expectStatusGap(2, l10n.accountStatusOnline, '101');
    Finder button(int id, String label) =>
        inLine(id, find.widgetWithText(OutlinedButton, label));
    expect(
      tester
          .widget<OutlinedButton>(button(1, l10n.settingsStartupRetry))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(button(2, l10n.sidebarDisableLine))
          .onPressed,
      isNull,
    );
    expect(
      inLine(
        2,
        find.byTooltip(
          l10n.runtimeLineActiveCallBlocked(l10n.runtimeActionDisable),
        ),
      ),
      findsOneWidget,
    );
    await tester.tap(inLine(1, find.byIcon(AppIcons.more)));
    await pumpTransition();
    expect(action(l10n.sidebarRefreshLine), findsNothing);
    expect(action(l10n.sidebarDisableLine), findsOneWidget);
    await tester.tap(inLine(1, find.byIcon(AppIcons.more)));
    await pumpTransition();
    phone.setAccountsForTest([failed, other]);
    await pumpTransition();
    expect(
      tester
          .widget<OutlinedButton>(button(1, l10n.settingsStartupRetry))
          .onPressed,
      isNotNull,
    );
    await tester.tap(inLine(2, find.byIcon(AppIcons.more)));
    await pumpTransition();
    expect(
      tester
          .widget<MenuItemButton>(action(l10n.accountSettingsSetDefault))
          .onPressed,
      isNotNull,
    );
    await tester.tap(inLine(2, find.byIcon(AppIcons.more)));
    await pumpTransition();
    phone.setAccountsForTest([
      disabled.copyWith(accId: 1, registrationActionInProgress: true),
      other.copyWith(
        registrationActionInProgress: true,
        registrationStatusText: '启用中',
      ),
    ]);
    await pumpTransition();
    expect(inLine(1, find.text(l10n.accountStatusDisabling)), findsOneWidget);
    expect(button(1, l10n.sidebarEnableLine), findsNothing);
    expect(inLine(2, find.text(l10n.accountStatusEnabling)), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('鼠标或触摸可长按线路名称排序，默认线路固定置顶', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
        child: const MyApp(),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MyApp)),
    );
    final phone =
        container.read(pjsipServiceProvider.notifier) as FakePjsipService;
    await tester.tap(find.byIcon(AppIcons.settings));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    phone.setAccountsForTest([
      for (final id in [1, 2, 3])
        SipAccountInfo(accId: id, username: 'line-$id', host: 'example.test'),
    ]);
    await tester.pump();

    Finder name(int id) => find.descendant(
      of: find.byKey(ValueKey('settings-account-$id')),
      matching: find.text('line-$id'),
    );
    Future<void> move(int from, int to, PointerDeviceKind kind) async {
      final start = tester.getCenter(name(from));
      final target = tester.getCenter(name(to));
      final gesture = await tester.startGesture(start, kind: kind);
      await tester.pump(const Duration(milliseconds: 50));
      if (from != 1) {
        final surface = tester.widget<Material>(
          find.ancestor(of: name(from), matching: find.byType(Material)).first,
        );
        expect(surface.type, MaterialType.transparency);
        expect(surface.elevation, 0);
      }
      for (var step = 1; step <= 8; step++) {
        await gesture.moveTo(Offset.lerp(start, target, step / 8)!);
        await tester.pump(const Duration(milliseconds: 32));
      }
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.up();
      if (kind == PointerDeviceKind.mouse) await gesture.removePointer();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    Iterable<int> order() => container.read(pjsipServiceProvider).accounts.keys;
    // 快速滑动按实际距离模拟，避免行高变化也改变滑动速度。
    await tester.timedDrag(
      name(2),
      const Offset(0, 80),
      const Duration(milliseconds: 100),
    );
    await tester.pump();
    expect(order(), [1, 2, 3]);
    await move(2, 3, PointerDeviceKind.mouse);
    expect(order(), [1, 3, 2]);
    await move(2, 1, PointerDeviceKind.touch);
    expect(order(), [1, 2, 3]);
    await move(1, 3, PointerDeviceKind.mouse);
    expect(order(), [1, 2, 3]);
    final moreButton = find.descendant(
      of: find.byKey(const ValueKey('settings-account-2')),
      matching: find.byIcon(AppIcons.more),
    );
    final click = await tester.startGesture(tester.getCenter(moreButton));
    await tester.pump(const Duration(milliseconds: 120));
    await click.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.widgetWithIcon(MenuItemButton, AppIcons.edit));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(AddAccountDialog), findsOneWidget);
    expect(order(), [1, 2, 3]);
  });

  for (final locale in const [
    Locale('zh'),
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
    Locale('en'),
  ]) {
    testWidgets('设置页使用 ${locale.toLanguageTag()} 文案且布局正常', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      tester.binding.platformDispatcher.localesTestValue = [locale];
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
      final l10n = await AppLocalizations.delegate.load(locale);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
          child: const MyApp(),
        ),
      );
      await tester.pump();
      await tester.tap(find.byIcon(AppIcons.settings));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      expect(find.text(l10n.accountSettingsEmpty), findsOneWidget);
      await tester.tap(
        find.widgetWithText(FilledButton, l10n.accountSettingsAddLine).last,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(find.text(l10n.accountDialogUsername), findsOneWidget);
      expect(find.text(l10n.accountDialogServer), findsOneWidget);
      expect(find.textContaining(l10n.accountDialogStunOff), findsOneWidget);
      await tester.tap(find.text(l10n.commonCancel).last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();

      final settingsDialog = find.byType(Dialog);
      final callsNavigation = find.descendant(
        of: settingsDialog,
        matching: find.text(l10n.settingsCalls),
      );
      await tester.tap(callsNavigation);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      expect(find.text(l10n.callSettingsControls), findsOneWidget);
      expect(find.text(l10n.callSettingsAutoHold), findsOneWidget);
      expect(find.text(l10n.callSettingsLocalRecording), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: settingsDialog,
          matching: find.text(l10n.settingsDiagnostics),
        ),
      );
      await tester.pump();
      expect(find.text(l10n.diagnosticsShowLogs), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: settingsDialog,
          matching: find.text(l10n.settingsAbout),
        ),
      );
      await tester.pump();
      expect(find.text(l10n.aboutTagline), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('英文通话记录在窄屏和宽屏都使用方向下拉', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 740);
    tester.view.devicePixelRatio = 1;
    tester.binding.platformDispatcher.localesTestValue = const [Locale('en')];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);

    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pjsipServiceProvider.overrideWith(FakePjsipService.new),
          callHistoryDatabaseProvider.overrideWithValue(database),
        ],
        child: const MyApp(),
      ),
    );
    await tester.pump();
    await tester.tap(find.text(l10n.navCallHistory).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    final searchField = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.hintText == l10n.historySearchPlaceholder,
    );
    expect(searchField, findsOneWidget);
    expect(tester.getSize(searchField).width, greaterThanOrEqualTo(100));
    expect(tester.takeException(), isNull);

    await tester.tap(find.text(l10n.historyFilterAll).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final outboundMenuItem = find.text(l10n.historyFilterOutbound);
    expect(outboundMenuItem, findsOneWidget);
    await tester.tap(outboundMenuItem);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(l10n.historyFilterOutbound), findsOneWidget);

    tester.view.physicalSize = const Size(1454, 740);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.historyFilterOutbound), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('未读操作出现和清零时方向筛选保持下拉', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1079, 710);
    tester.view.devicePixelRatio = 1;
    tester.binding.platformDispatcher.localesTestValue = const [Locale('zh')];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);

    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final startedAt = DateTime.now().subtract(const Duration(minutes: 2));
    await database.recordCall(
      callId: 102,
      direction: CallHistoryDirection.inbound,
      status: CallHistoryStatus.missed,
      remoteUri: 'sip:6545@pbx.example.com',
      phoneNumber: '6545',
      startedAt: startedAt,
      endedAt: startedAt.add(const Duration(seconds: 5)),
    );
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pjsipServiceProvider.overrideWith(FakePjsipService.new),
          callHistoryDatabaseProvider.overrideWithValue(database),
        ],
        child: const MyApp(),
      ),
    );
    await tester.pump();
    await tester.tap(find.text(l10n.navCallHistory).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text(l10n.historyMarkAllReadCount(1)), findsOneWidget);
    expect(find.text(l10n.historyFilterAll), findsOneWidget);
    expect(tester.takeException(), isNull);

    await database.markAllMissedCallsRead();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text(l10n.historyMarkAllReadCount(1)), findsNothing);
    expect(find.text(l10n.historyFilterAll), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('双栏历史列表变窄时隐藏时长列且详情保留时长', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1079, 710);
    tester.view.devicePixelRatio = 1;
    tester.binding.platformDispatcher.localesTestValue = const [Locale('zh')];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);

    final database = CallHistoryDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    final startedAt = DateTime.now().subtract(const Duration(minutes: 2));
    const recordingSessionKey = 'history-recording-widget-101';
    await database.recordCall(
      callId: 101,
      direction: CallHistoryDirection.outbound,
      status: CallHistoryStatus.completed,
      remoteUri: 'sip:6545@pbx.example.com',
      phoneNumber: '6545',
      displayName: '风清扬',
      accountLabel: '6543@143.198.197.101:5061',
      startedAt: startedAt,
      answeredAt: startedAt.add(const Duration(seconds: 2)),
      endedAt: startedAt.add(const Duration(seconds: 32)),
      recordingSessionKey: recordingSessionKey,
      note: '已确认需要回访',
    );
    final recordingId = await database.beginCallRecording(
      sessionKey: recordingSessionKey,
      callId: 101,
      relativePath: '2026/08/history-recording-widget-101.partial.wav',
      startedAt: startedAt.add(const Duration(seconds: 2)),
    );
    await database.finalizeCallRecording(
      id: recordingId,
      status: CallRecordingStatus.completed,
      endedAt: startedAt.add(const Duration(seconds: 32)),
      duration: const Duration(seconds: 30),
      fileSizeBytes: 480044,
      relativePath: '2026/08/history-recording-widget-101.wav',
    );
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pjsipServiceProvider.overrideWith(FakePjsipService.new),
          callHistoryDatabaseProvider.overrideWithValue(database),
        ],
        child: const MyApp(),
      ),
    );
    await tester.pump();
    await tester.tap(find.text(l10n.navCallHistory).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    // Drift 首次发送录音查询结果后再构建一帧。
    await tester.pump();

    expect(find.text(l10n.historyColumnDuration), findsNothing);
    expect(find.text(l10n.historyFieldDuration), findsOneWidget);
    expect(find.text(l10n.historyRecordingTitle), findsOneWidget);
    expect(find.text(l10n.historyRecordingSegment(1)), findsOneWidget);
    expect(find.text(l10n.historyRecordingCompleted), findsOneWidget);
    final noteBadge = find.byTooltip(l10n.historyHasNoteTooltip);
    final recordingBadge = find.byTooltip(l10n.historyHasRecordingTooltip);
    expect(noteBadge, findsOneWidget);
    expect(recordingBadge, findsOneWidget);
    expect(
      tester.getTopLeft(recordingBadge).dy,
      greaterThan(tester.getTopLeft(noteBadge).dy),
    );
    expect(
      tester.getCenter(recordingBadge).dx,
      closeTo(tester.getCenter(noteBadge).dx, 0.1),
    );
    expect(tester.takeException(), isNull);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(MyApp)),
    );
    final service =
        container.read(pjsipServiceProvider.notifier) as FakePjsipService;
    service.setPlayingRecordingIdForTest(recordingId);
    await tester.pump();
    expect(find.text(l10n.historyRecordingPlaying), findsOneWidget);
    expect(find.text(l10n.historyRecordingCompleted), findsNothing);
    service.setPlayingRecordingIdForTest(null);
    await tester.pump();
    expect(find.text(l10n.historyRecordingCompleted), findsOneWidget);

    // 窄窗口使用独立详情弹窗，弹窗内的录音卡片也必须自主订阅
    // 播放状态，不能依赖弹窗外层的主页重建。
    tester.view.physicalSize = const Size(900, 710);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.historyRecordingTitle), findsNothing);
    await tester.tap(find.text('风清扬').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.text(l10n.historyRecordingCompleted), findsOneWidget);
    service.setPlayingRecordingIdForTest(recordingId);
    await tester.pump();
    expect(find.text(l10n.historyRecordingPlaying), findsOneWidget);
    expect(find.text(l10n.historyRecordingCompleted), findsNothing);
    service.setPlayingRecordingIdForTest(null);
    await tester.pump();
    expect(find.text(l10n.historyRecordingCompleted), findsOneWidget);
    await tester.tap(find.text(l10n.commonClose).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    tester.view.physicalSize = const Size(1454, 710);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text(l10n.historyColumnDuration), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('拨号准备显示所选线路，第二通准备保留原主舞台', (tester) async {
    tester.view.physicalSize = const Size(1200, 740);
    tester.view.devicePixelRatio = 1;
    tester.binding.platformDispatcher.localesTestValue = const [Locale('zh')];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
        child: const MyApp(),
      ),
    );
    final phone =
        ProviderScope.containerOf(
              tester.element(find.byType(MyApp)),
            ).read(pjsipServiceProvider.notifier)
            as FakePjsipService;
    final accounts = [
      SipAccountInfo(accId: 1, username: '6523', host: 'example.com'),
      SipAccountInfo(accId: 2, username: '6524', host: 'example.com'),
    ];
    phone.setAccountsForTest(accounts, dialingAccount: 2, number: '6520');
    await tester.pump();
    await tester.tap(find.text(l10n.navCurrentCalls).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    final preparing = find.text(l10n.activeCallPreparing);
    final hangup = find.text(l10n.activeCallHangUp);
    expect(preparing, findsOneWidget);
    expect(find.byTooltip('6520'), findsOneWidget);
    expect(
      find.text('${l10n.dialOutgoingLine} · 6524@example.com'),
      findsOneWidget,
    );
    expect(hangup, findsNothing);

    // 准备失败时，清除 pendingDial 应立即退出准备状态。
    phone.setAccountsForTest(accounts);
    await tester.pump();
    expect(preparing, findsNothing);
    expect(find.text(l10n.activeCallGoToDialpad), findsOneWidget);

    phone.setAccountsForTest(accounts, dialingAccount: 2, number: '6520');
    await tester.pump();
    phone.acceptPendingDialForTest();
    await tester.pump();
    expect(preparing, findsNothing);
    expect(hangup, findsWidgets);
    final hangupPosition = tester.getTopLeft(hangup.first);

    phone.setAccountsForTest(accounts, dialingAccount: 1, number: '6529');
    await tester.pump();
    expect(preparing, findsOneWidget);
    expect(find.text('6529'), findsOneWidget);
    expect(tester.getTopLeft(preparing).dx, greaterThan(hangupPosition.dx));
    expect(tester.getTopLeft(hangup.first), hangupPosition);
    phone.setAccountsForTest(accounts);
    await tester.pump();
    expect(preparing, findsNothing);
    expect(tester.getTopLeft(hangup.first), hangupPosition);
  });

  testWidgets('通话中键盘以浮层显示且不推动主舞台操作区', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 740);
    tester.view.devicePixelRatio = 1;
    tester.binding.platformDispatcher.localesTestValue = const [Locale('zh')];
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.binding.platformDispatcher.clearLocalesTestValue);
    final l10n = await AppLocalizations.delegate.load(const Locale('zh'));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pjsipServiceProvider.overrideWith(FakeActiveCallPjsipService.new),
        ],
        child: const MyApp(),
      ),
    );
    await tester.pump();
    await tester.tap(find.text(l10n.navCurrentCalls).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));

    final hangUpLabel = find.text(l10n.activeCallHangUp).first;
    final hangUpPosition = tester.getTopLeft(hangUpLabel);
    final keypadIcon = find.byIcon(AppIcons.dialpad).last;
    final keypadTop = tester.getRect(keypadIcon).top;
    await tester.tap(keypadIcon);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 160));

    expect(find.text(l10n.activeCallDtmfTitle), findsOneWidget);
    expect(tester.getTopLeft(hangUpLabel), hangUpPosition);
    final popoverRect = tester.getRect(find.text(l10n.activeCallDtmfTitle));
    expect(popoverRect.top, greaterThanOrEqualTo(64));
    expect(popoverRect.right, lessThanOrEqualTo(1200));
    expect(popoverRect.bottom, lessThan(keypadTop));

    await tester.tap(find.text(l10n.activeCallPanelCurrentCalls).last);
    await tester.pump();
    expect(find.text(l10n.activeCallDtmfTitle), findsNothing);

    await tester.tap(keypadIcon);
    await tester.pump();
    expect(find.text(l10n.activeCallDtmfTitle), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.text(l10n.activeCallDtmfTitle), findsNothing);

    // OverlayPortal 已关闭并因切页脱离 widget tree 后，通话结束还会触发一次
    // 焦点清理。该路径必须保持幂等，不能重复 hide 触发 _zOrderIndex 断言。
    await tester.tap(find.text(l10n.navContacts).first);
    await tester.pump();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MyApp)),
    );
    final service =
        container.read(pjsipServiceProvider.notifier)
            as FakeActiveCallPjsipService;
    service.finishCallForTest();
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

  testWidgets('VoIP 主界面在矮窗口下可以滚动布局', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [pjsipServiceProvider.overrideWith(FakePjsipService.new)],
        child: const MyApp(),
      ),
    );
    await tester.pump();

    expect(find.text('VPhone'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
