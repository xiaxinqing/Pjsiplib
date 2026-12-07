import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
import 'package:flutter/foundation.dart';

/// 在隔离局域网中，macOS 即使没有默认网络路径，也可能有可用的本地接口。
class MacosLanConnectivity implements Connectivity {
  MacosLanConnectivity({
    ConnectivityPlatform? platform,
    this.hasLanConnection = _hasMacosLanConnection,
    this.recheckInterval = const Duration(seconds: 5),
  }) : _platform = platform ?? ConnectivityPlatform.instance;

  final ConnectivityPlatform _platform;
  final Future<bool> Function() hasLanConnection;
  final Duration recheckInterval;
  int _revision = 0;
  late Future<List<ConnectivityResult>> _latest;
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  Timer? _recheck;
  int _listeningSession = 0;
  late final _changes = StreamController<List<ConnectivityResult>>.broadcast(
    onListen: _startListening,
    onCancel: _stopListening,
  );

  Future<List<ConnectivityResult>> _check([List<ConnectivityResult>? event]) {
    return _latest = _resolve(event, ++_revision);
  }

  Future<List<ConnectivityResult>> _resolve(
    List<ConnectivityResult>? event,
    int revision,
  ) async {
    try {
      final raw = event ?? await _platform.checkConnectivity();
      if (revision != _revision) return _latest;
      if (raw.any((type) => type != ConnectivityResult.none)) {
        _scheduleRecheck(false);
        return raw;
      }
      final lan = await hasLanConnection();
      if (revision != _revision) return _latest;
      _scheduleRecheck(true);
      return [lan ? ConnectivityResult.other : ConnectivityResult.none];
    } catch (_) {
      if (revision != _revision) return _latest;
      _scheduleRecheck(true);
      rethrow;
    }
  }

  @override
  Future<List<ConnectivityResult>> checkConnectivity() => _check();

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      _changes.stream.distinct(listEquals);

  void _startListening() {
    final session = ++_listeningSession;
    _subscription = _platform.onConnectivityChanged.listen(
      (raw) => _publish(session, raw),
      onError: (Object error, StackTrace stack) {
        if (session != _listeningSession) return;
        _scheduleRecheck(true);
        _changes.addError(error, stack);
      },
    );
  }

  Future<void> _publish(int session, [List<ConnectivityResult>? raw]) async {
    try {
      final result = await _check(raw);
      if (session == _listeningSession) _changes.add(result);
    } catch (error, stack) {
      if (session == _listeningSession) _changes.addError(error, stack);
    }
  }

  void _scheduleRecheck(bool needed) {
    _recheck?.cancel();
    _recheck = null;
    if (!_changes.hasListener || !needed) return;
    // 插拔网线时，默认路径可能一直显示 none。需要补查时只保留一个定时器。
    final session = _listeningSession;
    _recheck = Timer(recheckInterval, () => _publish(session));
  }

  void _stopListening() {
    _listeningSession++;
    _recheck?.cancel();
    _recheck = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
  }
}

final _physicalEthernetName = RegExp(r'^en[0-9]+$');

@visibleForTesting
bool isMacosLanAddress(String interface, InternetAddress address) {
  if (!_physicalEthernetName.hasMatch(interface) ||
      address.isLoopback ||
      address.isMulticast) {
    return false;
  }
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return bytes[0] > 0 && bytes[0] < 224;
  }
  // IPv6 链路本地地址可访问同一链路上的设备，调用方还会检查对应 en 接口的链路状态。
  return bytes.any((byte) => byte != 0);
}

@visibleForTesting
bool hasActiveMacosLanLink(Set<String> candidates, String status) {
  var checking = false;
  for (final line in status.split('\n')) {
    if (line.isEmpty) continue;
    if (line[0].trim().isNotEmpty) {
      final colon = line.indexOf(':');
      checking =
          colon > 0 &&
          candidates.contains(line.substring(0, colon)) &&
          line.contains(RegExp(r'<[^>]*\bUP\b[^>]*>'));
    } else if (checking && line.trim() == 'status: active') {
      return true;
    }
  }
  return false;
}

Future<bool> _hasMacosLanConnection() async {
  final interfaces = await NetworkInterface.list(includeLinkLocal: true);
  final candidates = {
    for (final interface in interfaces)
      if (interface.addresses.any(
        (address) => isMacosLanAddress(interface.name, address),
      ))
        interface.name,
  };
  if (candidates.isEmpty) return false;
  // 拔线后静态 IPv4 地址可能仍然存在，还需在本机确认链路是否连通。
  final media = await Process.run(
    '/sbin/ifconfig',
    const ['-a'],
    environment: const {'LC_ALL': 'C'},
  );
  if (media.exitCode != 0) {
    throw const SocketException('Unable to read macOS interface link state');
  }
  return hasActiveMacosLanLink(candidates, media.stdout as String);
}
