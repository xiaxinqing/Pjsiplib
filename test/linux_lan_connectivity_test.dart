import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nm/nm.dart';
import 'package:veserve_vphone/src/services/linux_lan_connectivity.dart';

class _Device extends Fake implements NetworkManagerDevice {
  _Device(this.deviceType, {this.capabilities = const [], this.bridge});

  @override
  final NetworkManagerDeviceType deviceType;
  @override
  final List<NetworkManagerDeviceCapability> capabilities;
  @override
  final NetworkManagerDeviceBridge? bridge;
  @override
  NetworkManagerDeviceVlan? get vlan => null;
}

class _Bridge extends Fake implements NetworkManagerDeviceBridge {
  _Bridge(this.slaves);
  @override
  final List<NetworkManagerDevice> slaves;
}

class _Connection extends Fake implements NetworkManagerActiveConnection {
  _Connection(this.devices, {this.type = '802-3-ethernet'});
  final changes = StreamController<List<String>>.broadcast();
  @override
  Stream<List<String>> get propertiesChanged => changes.stream;
  @override
  final List<NetworkManagerDevice> devices;
  @override
  final String type;
  @override
  bool get vpn => type == 'vpn';
  @override
  NetworkManagerActiveConnectionState state =
      NetworkManagerActiveConnectionState.activated;
}

class _Manager extends Fake implements NetworkManagerClient {
  final ready = Completer<void>();
  final changes = StreamController<List<String>>.broadcast();
  @override
  Stream<List<String>> get propertiesChanged => changes.stream;
  @override
  Stream<NetworkManagerActiveConnection> get activeConnectionAdded =>
      const Stream.empty();
  @override
  Stream<NetworkManagerActiveConnection> get activeConnectionRemoved =>
      const Stream.empty();
  @override
  NetworkManagerState state = NetworkManagerState.connectedLocal;
  @override
  List<NetworkManagerActiveConnection> activeConnections = [];
  @override
  NetworkManagerConnectivityState get connectivity =>
      NetworkManagerConnectivityState.none;

  int starts = 0;
  int closes = 0;
  @override
  Future<void> connect() {
    starts++;
    return ready.future;
  }

  @override
  Future<void> close() async {
    closes++;
  }
}

void main() {
  const ethernet = [ConnectivityResult.ethernet];
  const offline = [ConnectivityResult.none];
  test('无公网及默认路由时接受已激活的网线和站点 Wi-Fi', () async {
    final manager = _Manager()..ready.complete();
    final lan = LinuxLanConnectivity(createClient: () => manager);
    manager.activeConnections = [
      _Connection([_Device(NetworkManagerDeviceType.ethernet)]),
    ];
    expect(await lan.checkConnectivity(), ethernet);
    manager.state = NetworkManagerState.connectedSite;
    manager.activeConnections = [
      _Connection([_Device(NetworkManagerDeviceType.wifi)]),
    ];
    expect(await lan.checkConnectivity(), [ConnectivityResult.wifi]);
    manager.activeConnections.add(_Connection([], type: 'wireguard'));
    expect(
      await lan.checkConnectivity(),
      containsAll([ConnectivityResult.wifi, ConnectivityResult.vpn]),
    );
    expect(manager.closes, 3);
  });

  test('过滤本地软件接口，保留连接真实网卡的桥', () async {
    final manager = _Manager()..ready.complete();
    final lan = LinuxLanConnectivity(createClient: () => manager);
    final veth = _Device(NetworkManagerDeviceType.veth);
    manager.activeConnections = [
      _Connection([
        _Device(NetworkManagerDeviceType.unknown),
      ], type: 'loopback'),
      _Connection([_Device(NetworkManagerDeviceType.dummy)]),
      _Connection([
        _Device(
          NetworkManagerDeviceType.ethernet,
          capabilities: [NetworkManagerDeviceCapability.isSoftware],
        ),
      ]),
      _Connection([
        _Device(NetworkManagerDeviceType.bridge, bridge: _Bridge([veth])),
      ]),
    ];
    expect(await lan.checkConnectivity(), offline);
    manager.activeConnections.add(
      _Connection([
        _Device(
          NetworkManagerDeviceType.bridge,
          bridge: _Bridge([_Device(NetworkManagerDeviceType.ethernet)]),
        ),
      ]),
    );
    expect(await lan.checkConnectivity(), ethernet);
  });

  test('监视和查询共用会话，连接状态变化立即反映拔插', () async {
    final manager = _Manager();
    final lan = LinuxLanConnectivity(createClient: () => manager);
    final link = _Connection([_Device(NetworkManagerDeviceType.ethernet)])
      ..state = NetworkManagerActiveConnectionState.activating;
    manager.activeConnections = [link];
    final seen = <List<ConnectivityResult>>[];
    final subscription = lan.onConnectivityChanged.listen(seen.add);
    final startup = lan.checkConnectivity();
    manager.ready.complete();
    expect(await startup, offline);
    await Future<void>.delayed(Duration.zero);
    expect(manager.starts, 1);
    expect(manager.closes, 0);
    link.state = NetworkManagerActiveConnectionState.activated;
    link.changes.add(['State']);
    await Future<void>.delayed(Duration.zero);
    expect(await lan.checkConnectivity(), ethernet);
    manager.state = NetworkManagerState.disconnected;
    manager.changes.add(['State']);
    await Future<void>.delayed(Duration.zero);
    manager.state = NetworkManagerState.connectedLocal;
    manager.changes.add(['State']);
    await Future<void>.delayed(Duration.zero);
    manager.activeConnections = [];
    manager.changes.add(['ActiveConnections']);
    await Future<void>.delayed(Duration.zero);
    expect(seen, [offline, ethernet, offline, ethernet, offline]);
    await subscription.cancel();
    await Future<void>.delayed(Duration.zero);
    expect(manager.closes, 1);
    expect(link.changes.hasListener, isFalse);
  });

  test('取消未连接的监听后旧会话不影响下一次监听', () async {
    final first = _Manager();
    final next = _Manager()..ready.complete();
    var count = 0;
    final lan = LinuxLanConnectivity(
      createClient: () => count++ == 0 ? first : next,
    );
    final firstEvents = <List<ConnectivityResult>>[];
    final previous = lan.onConnectivityChanged.listen(firstEvents.add);
    await Future<void>.delayed(Duration.zero);
    final cancelled = previous.cancel();
    await Future<void>.delayed(Duration.zero);
    final result = lan.onConnectivityChanged.first;
    first.ready.complete();
    await cancelled;
    expect(await result, offline);
    expect(firstEvents, isEmpty);
    expect(first.closes, 1);
    expect(count, 2);
  });

  test('NetworkManager 未就绪时读数为未知，失败释放连接', () async {
    final manager = _Manager()
      ..ready.complete()
      ..state = NetworkManagerState.unknown;
    final lan = LinuxLanConnectivity(createClient: () => manager);
    await expectLater(lan.checkConnectivity(), throwsStateError);
    final waiting = _Manager();
    final unavailable = LinuxLanConnectivity(createClient: () => waiting);
    final failed = expectLater(
      unavailable.checkConnectivity(),
      throwsStateError,
    );
    waiting.ready.completeError(StateError('D-Bus not available'));
    await failed;
    expect(manager.closes, 1);
    expect(waiting.closes, 1);
  });
}
