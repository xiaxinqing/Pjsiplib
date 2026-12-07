import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

enum SipProbeOutcome {
  response,
  noSipReply,
  timeout,
  dns,
  tls,
  socket,
  cancelled,
  unsupportedRoute,
}

class SipProbeReply {
  const SipProbeReply(this.outcome, [this.code]);

  final SipProbeOutcome outcome;
  final int? code;
}

/// 向线路配置的 SIP 下一跳发送一次不带认证凭据的 OPTIONS 请求。
/// 配置了出站代理就探测代理，否则探测注册服务器。默认给整个探测过程 4 秒。
Future<SipProbeReply> probeSipOptions({
  required String registrar,
  required String proxy,
  required String transport,
  required bool ipv6Enabled,
  Duration timeout = const Duration(seconds: 4),
  bool Function()? isCancelled,
}) {
  final destination = _SipNode.parse(registrar, transport);
  final nextHop = proxy.isEmpty
      ? destination
      : _SipNode.parse(proxy, transport);
  if (destination == null ||
      nextHop == null ||
      destination.transport != transport ||
      nextHop.transport != transport) {
    return Future.value(const SipProbeReply(SipProbeOutcome.unsupportedRoute));
  }
  return _SipExchange(
    destination,
    nextHop,
    proxy.isNotEmpty,
    ipv6Enabled,
  ).start(timeout, isCancelled);
}

class _SipNode {
  const _SipNode(
    this.host,
    this.port,
    this.transport,
    this.uri,
    this.looseRoute,
  );

  final String host;
  final int port;
  final String transport;
  final String uri;
  final bool looseRoute;

  static _SipNode? parse(String input, String transport) {
    // 带有 maddr 参数、多个代理、认证凭据或 URI 头字段的复杂路由，
    // 应由原生协议栈按路由策略处理。这里跳过这些配置，避免探测错误的主机。
    final match = RegExp(
      r'^(?:(sips?):)?(\[[0-9a-f:.]+\]|[a-z0-9._-]+)(?::([0-9]{1,5}))?((?:;[a-z0-9=-]+)*)$',
      caseSensitive: false,
    ).firstMatch(input);
    if (match == null || match.end != input.length) return null;
    final scheme = match[1]?.toLowerCase() ?? 'sip';
    var protocol = scheme == 'sips' ? 'tls' : transport;
    var explicitTransport = false;
    var looseRoute = false;
    for (final param in match[4]!.toLowerCase().split(';').skip(1)) {
      if (param == 'lr' && !looseRoute) {
        looseRoute = true;
      } else if ({
            'transport=udp',
            'transport=tcp',
            'transport=tls',
          }.contains(param) &&
          !explicitTransport) {
        protocol = param.substring('transport='.length);
        explicitTransport = true;
      } else {
        return null;
      }
    }
    if (!{'udp', 'tcp', 'tls'}.contains(protocol) ||
        (scheme == 'sips' && protocol != 'tls')) {
      return null;
    }
    final authority = match[2]!;
    final host = authority.startsWith('[')
        ? authority.substring(1, authority.length - 1)
        : authority;
    if (authority.startsWith('[') &&
        InternetAddress.tryParse(host)?.type != InternetAddressType.IPv6) {
      return null;
    }
    final port =
        int.tryParse(match[3] ?? '') ?? (protocol == 'tls' ? 5061 : 5060);
    if (port < 1 || port > 65535) return null;
    final uri =
        '$scheme:$authority:$port;transport=$protocol${looseRoute ? ';lr' : ''}';
    return _SipNode(host, port, protocol, uri, looseRoute);
  }
}

class _SipExchange {
  _SipExchange(this.destination, this.hop, this.useProxy, this.ipv6Enabled);

  final _SipNode destination;
  final _SipNode hop;
  final bool useProxy;
  final bool ipv6Enabled;
  final _result = Completer<SipProbeReply>();
  static final _random = Random.secure();
  final _id = List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  RawSocket? _socket;
  RawDatagramSocket? _udp;
  ConnectionTask<RawSocket>? _connection;
  Timer? _deadline;
  Timer? _cancelCheck;
  bool Function()? _isCancelled;

  bool get stopped {
    if (!_result.isCompleted && _isCancelled?.call() == true) {
      _finish(const SipProbeReply(SipProbeOutcome.cancelled));
    }
    return _result.isCompleted;
  }

  Future<SipProbeReply> start(Duration timeout, bool Function()? cancel) {
    _isCancelled = cancel;
    if (!stopped) {
      _deadline = Timer(
        timeout,
        () => _finish(const SipProbeReply(SipProbeOutcome.timeout)),
      );
      if (cancel != null) {
        _cancelCheck = Timer.periodic(const Duration(milliseconds: 100), (_) {
          if (cancel()) _finish(const SipProbeReply(SipProbeOutcome.cancelled));
        });
      }
      unawaited(_run());
    }
    return _result.future;
  }

  void _finish(SipProbeReply reply) {
    if (_result.isCompleted) return;
    _result.complete(reply);
    _deadline?.cancel();
    _cancelCheck?.cancel();
    _connection?.cancel();
    _socket?.close();
    _udp?.close();
  }

  Future<void> _run() async {
    try {
      final literal = InternetAddress.tryParse(hop.host);
      final addresses = literal == null
          ? await InternetAddress.lookup(
              hop.host,
              type: ipv6Enabled
                  ? InternetAddressType.any
                  : InternetAddressType.IPv4,
            )
          : [literal];
      if (stopped) return;
      if (addresses.isEmpty) {
        _finish(const SipProbeReply(SipProbeOutcome.dns));
        return;
      }
      if (!ipv6Enabled && addresses.first.type == InternetAddressType.IPv6) {
        _finish(const SipProbeReply(SipProbeOutcome.unsupportedRoute));
        return;
      }
      if (hop.transport == 'udp') {
        await _sendDatagram(addresses.first);
      } else {
        await _sendStream(addresses);
      }
    } on HandshakeException {
      _finish(const SipProbeReply(SipProbeOutcome.tls));
    } on SocketException {
      _finish(
        SipProbeReply(
          _connecting ? SipProbeOutcome.socket : SipProbeOutcome.dns,
        ),
      );
    } on Exception {
      _finish(const SipProbeReply(SipProbeOutcome.socket));
    }
  }

  bool _connecting = false;

  String _request(String address, int port) {
    return [
      'OPTIONS ${destination.uri} SIP/2.0',
      'Via: SIP/2.0/${hop.transport.toUpperCase()} $address:$port;branch=z9hG4bK$_id;rport',
      'Max-Forwards: 70',
      if (useProxy) 'Route: <${hop.uri}${hop.looseRoute ? '' : ';lr'}>',
      'From: <sip:diagnostic@invalid>;tag=$_id',
      'To: <${destination.uri}>',
      'Call-ID: $_id@invalid',
      'CSeq: 1 OPTIONS',
      'Content-Length: 0',
      '',
      '',
    ].join('\r\n');
  }

  int? _responseCode(String packet) {
    final end = packet.indexOf('\r\n\r\n');
    if (end < 0 || end > 16384) return null;
    final lines = packet.substring(0, end).split('\r\n');
    final status = RegExp(
      r'^SIP/2\.0 ([1-6][0-9]{2})(?: |$)',
    ).firstMatch(lines.first);
    if (status == null) return null;
    final headers = <String, String>{};
    for (final line in lines.skip(1)) {
      final split = line.indexOf(':');
      if (split <= 0) continue;
      headers.putIfAbsent(
        line.substring(0, split).trim().toLowerCase(),
        () => line.substring(split + 1).trim(),
      );
    }
    // 同时核对 Via 分支、Call-ID 和 CSeq，避免把其他请求的应答算到本次探测。
    // 即使对方返回 403，也能确认 SIP 节点可达；账号能否注册由 REGISTER 结果判断。
    final via = headers['via'] ?? headers['v'] ?? '';
    final branches = via.split(';').skip(1).map((value) => value.trim());
    if (!branches.contains('branch=z9hG4bK$_id') ||
        (headers['call-id'] ?? headers['i']) != '$_id@invalid' ||
        !RegExp(r'^1[ \t]+OPTIONS$').hasMatch(headers['cseq'] ?? '')) {
      return null;
    }
    return int.parse(status[1]!);
  }

  Future<void> _sendDatagram(InternetAddress remote) async {
    _connecting = true;
    final sock = await RawDatagramSocket.bind(
      remote.type == InternetAddressType.IPv6
          ? InternetAddress.anyIPv6
          : InternetAddress.anyIPv4,
      0,
    );
    if (stopped) {
      sock.close();
      return;
    }
    _udp = sock;
    sock.writeEventsEnabled = false;
    sock.listen(
      (event) {
        if (event != RawSocketEvent.read || stopped) return;
        final packet = sock.receive();
        if (packet == null ||
            packet.port != hop.port ||
            packet.address != remote ||
            packet.data.length > 16384) {
          return;
        }
        final status = _responseCode(latin1.decode(packet.data));
        if (status != null) {
          _finish(SipProbeReply(SipProbeOutcome.response, status));
        }
      },
      onError: (Object _) =>
          _finish(const SipProbeReply(SipProbeOutcome.socket)),
    );
    // rport 参数要求服务器将响应发往收到请求时看到的源地址和端口。
    final hostname = Platform.localHostname;
    final sentBy = remote.isLoopback
        ? (remote.type == InternetAddressType.IPv6 ? '[::1]' : '127.0.0.1')
        : RegExp(
            r'^[a-zA-Z0-9](?:[a-zA-Z0-9.-]*[a-zA-Z0-9])?$',
          ).hasMatch(hostname)
        ? hostname
        : 'vphone.invalid';
    final bytes = ascii.encode(_request(sentBy, sock.port));
    if (sock.send(bytes, remote, hop.port) != bytes.length) {
      _finish(const SipProbeReply(SipProbeOutcome.socket));
    }
  }

  Future<void> _sendStream(List<InternetAddress> addresses) async {
    _connecting = true;
    RawSocket? socket;
    for (final ip in addresses) {
      if (stopped) return;
      try {
        final task = await RawSocket.startConnect(ip, hop.port);
        if (stopped) {
          unawaited(
            task.socket.then<void>((s) {
              s.close();
            }, onError: (Object _) {}),
          );
          task.cancel();
          return;
        }
        _connection = task;
        socket = await task.socket;
        _connection = null;
        break;
      } on SocketException {
        _connection = null;
      }
    }
    if (socket == null) {
      _finish(const SipProbeReply(SipProbeOutcome.socket));
      return;
    }
    if (stopped) {
      socket.close();
      return;
    }
    _socket = socket;
    if (hop.transport == 'tls') {
      // TLS 握手完成前保留底层连接，以便在对端迟迟未完成握手时，
      // 取消探测仍能关闭连接。
      socket = await RawSecureSocket.secure(socket, host: hop.host);
      if (stopped) {
        socket.close();
        return;
      }
      _socket = socket;
    }
    final stream = socket;
    final local = stream.address;
    final sentBy = local.type == InternetAddressType.IPv6
        ? '[${local.address}]'
        : local.address;
    final bytes = ascii.encode(_request(sentBy, stream.port));
    var written = 0;
    var header = '';
    stream.listen(
      (event) {
        if (stopped) return;
        try {
          if (event == RawSocketEvent.write) {
            written += stream.write(bytes, written, bytes.length - written);
            stream.writeEventsEnabled = written < bytes.length;
          } else if (event == RawSocketEvent.read) {
            final chunk = stream.read(16384 - header.length);
            if (chunk == null) return;
            header += latin1.decode(chunk);
            final code = _responseCode(header);
            if (code != null) {
              _finish(SipProbeReply(SipProbeOutcome.response, code));
            } else if (header.contains('\r\n\r\n') || header.length >= 16384) {
              _finish(const SipProbeReply(SipProbeOutcome.noSipReply));
            }
          } else if (event == RawSocketEvent.readClosed ||
              event == RawSocketEvent.closed) {
            _finish(const SipProbeReply(SipProbeOutcome.noSipReply));
          }
        } on SocketException {
          _finish(const SipProbeReply(SipProbeOutcome.socket));
        }
      },
      onError: (Object _) =>
          _finish(const SipProbeReply(SipProbeOutcome.socket)),
      onDone: () => _finish(const SipProbeReply(SipProbeOutcome.noSipReply)),
    );
    stream.writeEventsEnabled = true;
  }
}
