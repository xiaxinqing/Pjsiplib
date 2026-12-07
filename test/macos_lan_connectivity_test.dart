import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veserve_vphone/src/services/macos_lan_connectivity.dart';

const _offline = [ConnectivityResult.none];
const _wifi = [ConnectivityResult.wifi];
const _lan = [ConnectivityResult.other];

class _MacPlatform extends ConnectivityPlatform {
  final events = StreamController<List<ConnectivityResult>>.broadcast(
    sync: true,
  );
  List<ConnectivityResult> current = _offline;

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => events.stream;

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => current;

  void change(List<ConnectivityResult> value) {
    current = value;
    events.add(value);
  }
}

void main() {
  test('Mac 接受物理网卡局域网地址及 IPv4 自分配，排除内部或辅助接口', () {
    for (final ip in [
      '10.0.0.15',
      '192.168.7.5',
      '169.254.2.9',
      'fd12::a',
      'fe80::2',
    ]) {
      expect(isMacosLanAddress('en12', InternetAddress(ip)), isTrue);
    }
    for (final ip in [
      '0.0.0.0',
      '127.0.0.1',
      '224.0.0.1',
      '255.255.255.255',
      '::',
      '::1',
      'ff02::1',
    ]) {
      expect(
        isMacosLanAddress('en0', InternetAddress(ip)),
        isFalse,
        reason: ip,
      );
    }
    for (final name in [
      'awdl0',
      'llw0',
      'bridge100',
      'lo0',
      'docker0',
      'utun3',
      'en0alias',
    ]) {
      expect(isMacosLanAddress(name, InternetAddress('10.0.0.7')), isFalse);
      expect(isMacosLanAddress(name, InternetAddress('fe80::2')), isFalse);
    }
  });

  test('有静态 IPv4 但网线已拔时判离线，只有候选网卡本身的有效链路才算', () {
    const media = '''
en0: flags=8863<UP,BROADCAST,RUNNING,MULTICAST>
    status: inactive
awdl0: flags=8843<UP,BROADCAST,RUNNING,MULTICAST>
    status: active
en1: flags=8863<BROADCAST,SMART,RUNNING,MULTICAST>
    status: active
en12: flags=8863<UP,BROADCAST,SMART,RUNNING,MULTICAST>
    status: active
''';
    expect(hasActiveMacosLanLink({'en0', 'en1'}, media), isFalse);
    expect(hasActiveMacosLanLink({'en0', 'en12'}, media), isTrue);
  });

  test('默认路径始终 none 时仍能跟踪内网插拔，在线及取消监听后停止补查', () async {
    final platform = _MacPlatform();
    var hasLan = true;
    var probes = 0;
    final connectivity = MacosLanConnectivity(
      platform: platform,
      hasLanConnection: () async {
        probes++;
        return hasLan;
      },
      recheckInterval: const Duration(milliseconds: 15),
    );
    final updates = StreamIterator(connectivity.onConnectivityChanged);
    Future<void> next(
      List<ConnectivityResult> expected, [
      List<ConnectivityResult>? raw,
    ]) async {
      final pending = updates.moveNext();
      if (raw != null) platform.change(raw);
      expect(await pending.timeout(const Duration(seconds: 2)), isTrue);
      expect(updates.current, expected);
    }

    addTearDown(updates.cancel);
    await next(_lan, _offline);
    hasLan = false;
    await next(_offline);
    hasLan = true;
    await next(_lan, _offline);
    await next(_wifi, _wifi);
    final before = probes;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(probes, before);
    await next(_lan, _offline);
    await updates.cancel();
    final after = probes;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(probes, after);
    await platform.events.close();
  });

  test('慢速的 LAN 补查不能覆盖更新的 Wi-Fi 事件', () async {
    final platform = _MacPlatform();
    final pending = Completer<bool>();
    final connectivity = MacosLanConnectivity(
      platform: platform,
      hasLanConnection: () => pending.future,
    );
    final updates = <List<ConnectivityResult>>[];
    final sub = connectivity.onConnectivityChanged.listen(updates.add);
    final check = connectivity.checkConnectivity();
    await Future<void>.delayed(Duration.zero);
    platform.change(_wifi);
    await Future<void>.delayed(Duration.zero);
    pending.complete(false);
    expect(await check, _wifi);
    expect(updates, [_wifi]);
    await sub.cancel();
    await platform.events.close();
  });
}
