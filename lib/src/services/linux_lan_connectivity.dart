import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show debugPrint, listEquals;
import 'package:nm/nm.dart';

/// 纯内网可用时，NetworkManager 仍可能报告无法访问公网。
/// 读取本机链路状态和已激活的连接来判断，无需向外发送探测请求。
class LinuxLanConnectivity implements Connectivity {
  LinuxLanConnectivity({NetworkManagerClient Function()? createClient})
    : _createClient = createClient ?? NetworkManagerClient.new;

  final NetworkManagerClient Function() _createClient;
  _LinuxNetworkSession? _session;

  _LinuxNetworkSession _acquire() {
    final session = _session ??= _LinuxNetworkSession(_createClient());
    session.users++;
    return session;
  }

  Future<void> _release(
    _LinuxNetworkSession session, {
    bool waitForConnect = false,
  }) async {
    if (--session.users != 0) return;
    _session = null;
    if (waitForConnect) {
      try {
        await session.connected;
      } catch (_) {
        // 监听可能在连接建立前就已取消，建连失败时也要继续释放客户端。
      }
    }
    try {
      await session.client.close();
    } catch (error) {
      debugPrint('Failed to close NetworkManager connection: $error');
    }
  }

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async {
    final session = _acquire();
    try {
      await session.connected;
      return _readLinks(session.client);
    } finally {
      // 立即返回本次结果，异步关闭临时 D-Bus 连接，以免耽误后续检测或监听。
      unawaited(_release(session));
    }
  }

  @override
  Stream<List<ConnectivityResult>>
  get onConnectivityChanged => Stream<List<ConnectivityResult>>.multi((events) {
    var cancelled = false;
    _LinuxNetworkSession? session;
    Timer? retry;
    final subscriptions = <StreamSubscription<dynamic>>[];
    final connectionEvents =
        <NetworkManagerActiveConnection, StreamSubscription<List<String>>>{};
    List<ConnectivityResult>? last;

    void emit(NetworkManagerClient client) {
      if (cancelled) return;
      try {
        final links = _readLinks(client);
        if (!listEquals(last, links)) events.add(links);
        last = links;
      } catch (error, stack) {
        last = null;
        events.addError(error, stack);
      }
    }

    void refresh(NetworkManagerClient client) {
      if (cancelled) return;
      try {
        final current = client.activeConnections.toSet();
        for (final connection in connectionEvents.keys.toList()) {
          if (!current.contains(connection)) {
            unawaited(connectionEvents.remove(connection)!.cancel());
          }
        }
        for (final connection in current) {
          connectionEvents.putIfAbsent(
            connection,
            () => connection.propertiesChanged.listen(
              (_) => emit(client),
              onError: events.addError,
            ),
          );
        }
        emit(client);
      } catch (error, stack) {
        last = null;
        events.addError(error, stack);
      }
    }

    Future<void> stop() async {
      final old = session;
      session = null;
      final pending = [...subscriptions, ...connectionEvents.values];
      subscriptions.clear();
      connectionEvents.clear();
      try {
        await Future.wait(pending.map((s) => s.cancel()));
      } finally {
        if (old != null) await _release(old, waitForConnect: true);
      }
    }

    Future<void> start() async {
      try {
        final active = _acquire();
        session = active;
        await active.connected;
        if (cancelled) return;
        final client = active.client;
        subscriptions.addAll([
          client.propertiesChanged.listen((properties) {
            if (properties.contains('ActiveConnections')) {
              refresh(client);
            } else if (properties.contains('State') ||
                properties.contains('PrimaryConnection')) {
              emit(client);
            }
          }, onError: events.addError),
          client.activeConnectionAdded.listen(
            (_) => refresh(client),
            onError: events.addError,
          ),
          client.activeConnectionRemoved.listen(
            (_) => refresh(client),
            onError: events.addError,
          ),
        ]);
        refresh(client);
      } catch (error, stack) {
        if (cancelled) return;
        events.addError(error, stack);
        await stop();
        if (!cancelled) retry = Timer(const Duration(seconds: 5), start);
      }
    }

    events.onCancel = () {
      cancelled = true;
      retry?.cancel();
      return stop();
    };
    unawaited(start());
  }, isBroadcast: true);

  static List<ConnectivityResult> _readLinks(NetworkManagerClient client) {
    switch (client.state) {
      case NetworkManagerState.unknown:
        throw StateError('NetworkManager link state unavailable');
      case NetworkManagerState.connectedLocal:
      case NetworkManagerState.connectedSite:
      case NetworkManagerState.connectedGlobal:
        break;
      default:
        return const [ConnectivityResult.none];
    }

    final types = <ConnectivityResult>{};
    for (final connection in client.activeConnections) {
      if (connection.state != NetworkManagerActiveConnectionState.activated) {
        continue;
      }
      if (connection.vpn || connection.type == 'wireguard') {
        types.add(ConnectivityResult.vpn);
        continue;
      }
      for (final device in connection.devices) {
        // 网桥可能接入物理网段，也可能只连接 Docker 容器，需要检查其成员接口。
        final members =
            device.bridge?.slaves ?? [device.vlan?.parent ?? device];
        for (final member in members) {
          final type = _linkType(member);
          if (type != null) types.add(type);
        }
      }
    }
    return types.isEmpty
        ? const [ConnectivityResult.none]
        : ConnectivityResult.values.where(types.contains).toList();
  }

  static ConnectivityResult? _linkType(NetworkManagerDevice device) =>
      switch (device.deviceType) {
        NetworkManagerDeviceType.ethernet
            when !device.capabilities.contains(
              NetworkManagerDeviceCapability.isSoftware,
            ) =>
          ConnectivityResult.ethernet,
        NetworkManagerDeviceType.infiniband ||
        NetworkManagerDeviceType.adsl => ConnectivityResult.ethernet,
        NetworkManagerDeviceType.wifi ||
        NetworkManagerDeviceType.wifiP2p => ConnectivityResult.wifi,
        NetworkManagerDeviceType.modem ||
        NetworkManagerDeviceType.wimax ||
        NetworkManagerDeviceType.ppp => ConnectivityResult.mobile,
        NetworkManagerDeviceType.bluetooth => ConnectivityResult.bluetooth,
        _ => null,
      };
}

class _LinuxNetworkSession {
  _LinuxNetworkSession(this.client) : connected = client.connect();

  final NetworkManagerClient client;
  final Future<void> connected;
  int users = 0;
}
