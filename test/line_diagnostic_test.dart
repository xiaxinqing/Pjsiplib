import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:veserve_vphone/l10n/app_localizations.dart';
import 'package:veserve_vphone/src/services/pjsip_service.dart';
import 'package:veserve_vphone/src/ui/settings/diagnostics/sip_options_probe.dart';

String replyTo(String request, int status, {bool wrongTransaction = false}) {
  final lines = request.split('\r\n');
  final via = lines.firstWhere((line) => line.startsWith('Via: '));
  final id = lines.firstWhere((line) => line.startsWith('Call-ID: '));
  return 'SIP/2.0 $status Test\r\n$via\r\n${wrongTransaction ? 'Call-ID: other' : id}\r\nCSeq: 1 OPTIONS\r\nContent-Length: 0\r\n\r\n';
}

class _UnboundPhone extends PjsipService {
  @override
  PjsipUIState build() => PjsipUIState(
    logs: const [],
    isInitialized: true,
    accounts: {
      1: SipAccountInfo(accId: 1, username: 'line', host: 'pbx.invalid'),
    },
  );

  void restarting() => state = state.copyWith(isPhoneServiceRestarting: true);
  void rejectAt(String host) => state = state.copyWith(
    accounts: {
      1: state.accounts[1]!.copyWith(host: host, registrationStatus: 403),
    },
  );
  void markNetwork(PjsipNetworkState status) => state = state.copyWith(
    isNetworkAvailable: status != PjsipNetworkState.offline,
    networkState: status,
  );
  void beginDial() =>
      state = state.copyWith(pendingDial: (accountId: 1, number: '100'));
}

void main() {
  test(
    'fresh LAN after a cached offline REGISTER rejection probes the actual SIP node',
    () async {
      final server = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);
      server.writeEventsEnabled = false;
      server.listen((event) {
        if (event != RawSocketEvent.read) return;
        final data = server.receive()!;
        server.send(
          ascii.encode(replyTo(ascii.decode(data.data), 200)),
          data.address,
          data.port,
        );
      });
      final container = ProviderContainer(
        overrides: [pjsipServiceProvider.overrideWith(_UnboundPhone.new)],
      );
      addTearDown(container.dispose);
      final phone =
          container.read(pjsipServiceProvider.notifier) as _UnboundPhone;
      phone.rejectAt('127.0.0.1:${server.port}');
      phone.handleNetworkChanged(isAvailable: false);
      addTearDown(phone.clearLogs);
      final run = phone.beginSipLineDiagnosticRun();
      final line = await phone.diagnoseSipLine(
        1,
        networkAvailable: true,
        run: run,
      );
      expect(line.evidence, SipLineEvidence.options);
      expect(line.signaling, SipLineSignaling.responded);
      expect(line.sipCode, 200);
      expect(line.registration, SipLineRegistration.unavailable);
      expect(line.registrationCode, 403);
      expect(
        container.read(pjsipServiceProvider).networkState,
        PjsipNetworkState.offline,
      );
      // 开始拨号后，新发起的诊断也应跳过主动探测。
      phone.beginDial();
      expect(
        (await phone.diagnoseSipLine(1, networkAvailable: true)).reason,
        SipLineDiagnosticReason.busy,
      );
    },
  );

  test(
    'a fresh LAN result does not override subsequent offline or changing network events',
    () async {
      final container = ProviderContainer(
        overrides: [pjsipServiceProvider.overrideWith(_UnboundPhone.new)],
      );
      addTearDown(container.dispose);
      final phone =
          container.read(pjsipServiceProvider.notifier) as _UnboundPhone;
      final run = phone.beginSipLineDiagnosticRun();
      phone.markNetwork(PjsipNetworkState.offline);
      expect(
        (await phone.diagnoseSipLine(
          1,
          networkAvailable: true,
          run: run,
        )).reason,
        SipLineDiagnosticReason.offline,
      );
      phone.markNetwork(PjsipNetworkState.waitingForStableNetwork);
      expect(
        (await phone.diagnoseSipLine(
          1,
          networkAvailable: true,
          run: run,
        )).reason,
        SipLineDiagnosticReason.networkChanging,
      );
    },
  );

  test(
    'a route change during a SIP probe discards the outstanding transaction',
    () async {
      final container = ProviderContainer(
        overrides: [pjsipServiceProvider.overrideWith(_UnboundPhone.new)],
      );
      addTearDown(container.dispose);
      final phone =
          container.read(pjsipServiceProvider.notifier) as _UnboundPhone;
      final server = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);
      server.writeEventsEnabled = false;
      server.listen((event) {
        if (event != RawSocketEvent.read) return;
        server.receive();
        phone.markNetwork(PjsipNetworkState.waitingForStableNetwork);
      });
      phone.rejectAt('127.0.0.1:${server.port}');
      phone.markNetwork(PjsipNetworkState.offline);
      final line = await phone.diagnoseSipLine(
        1,
        networkAvailable: true,
        run: phone.beginSipLineDiagnosticRun(),
      );
      expect(line.signaling, SipLineSignaling.skipped);
      expect(line.reason, SipLineDiagnosticReason.networkChanging);
      expect(line.sipCode, isNull);
    },
  );

  test(
    'a previous REGISTER refusal has its own timestamp when current OPTIONS receives no reply',
    () {
      final line = SipLineDiagnosticResult(
        registration: SipLineRegistration.rejected,
        registrationCode: 403,
        registrationObservedAt: DateTime(2024, 3, 18, 10, 15),
        signaling: SipLineSignaling.noResponse,
        reason: SipLineDiagnosticReason.timeout,
      );
      final text = lookupAppLocalizations(const Locale('zh'));
      final details = PhoneDiagnosticLocalizer.detail(
        text,
        PhoneDiagnosticItem(
          PhoneDiagnosticKind.line,
          account: SipAccountInfo(
            accId: 1,
            username: 'line',
            host: 'pbx.invalid',
          ),
          line: line,
          status: PhoneDiagnosticStatus.failed,
        ),
      );
      expect(details, contains('OPTIONS · ${text.diagResultTimeout}'));
      expect(details, contains('REGISTER 403, 2024-03-18 10:15:00'));
      expect(details, isNot(contains(text.diagResultResponded)));
    },
  );
  test(
    'offline and restarting states skip even without native bindings',
    () async {
      final container = ProviderContainer(
        overrides: [pjsipServiceProvider.overrideWith(_UnboundPhone.new)],
      );
      addTearDown(container.dispose);
      final phone =
          container.read(pjsipServiceProvider.notifier) as _UnboundPhone;
      expect(
        (await phone.diagnoseSipLine(1, networkAvailable: false)).reason,
        SipLineDiagnosticReason.offline,
      );
      phone.restarting();
      expect(
        (await phone.diagnoseSipLine(1)).reason,
        SipLineDiagnosticReason.engineUnavailable,
      );
    },
  );

  test(
    'REGISTER requires an active lease and a completed native operation',
    () {
      SipLineRegistration status(
        int code,
        int expires, {
        int error = 0,
        bool busy = false,
        bool confirmed = true,
      }) => classifySipDiagnosticRegistration(
        code,
        expires,
        nativeError: error,
        inProgress: busy,
        hasCurrentConfirmation: confirmed,
      );
      expect(status(200, 180), SipLineRegistration.registered);
      expect(
        status(200, 180, confirmed: false),
        SipLineRegistration.unavailable,
      );
      expect(status(200, 0), SipLineRegistration.unregistered);
      expect(status(200, 0xffffffff), SipLineRegistration.unregistered);
      expect(status(200, 180, error: 1), SipLineRegistration.unregistered);
      expect(status(200, 180, busy: true), SipLineRegistration.registering);
      expect(status(100, 0), SipLineRegistration.registering);
      expect(status(403, 0), SipLineRegistration.rejected);
      expect(status(408, 0), SipLineRegistration.unregistered);
    },
  );

  test(
    'unsupported routes and pre-cancelled probes finish before sending',
    () async {
      Future<SipProbeReply> probe(String proxy, {bool cancelled = false}) =>
          probeSipOptions(
            registrar: 'example.invalid:5060',
            proxy: proxy,
            transport: 'udp',
            ipv6Enabled: false,
            isCancelled: () => cancelled,
          );
      for (final route in [
        'sip:host;maddr=elsewhere',
        'sip:user:password@host',
        'sip:host;transport=tls',
        'sip:host\r\nX: y',
        'sip:host:65536',
      ]) {
        expect((await probe(route)).outcome, SipProbeOutcome.unsupportedRoute);
      }
      expect(
        (await probe('', cancelled: true)).outcome,
        SipProbeOutcome.cancelled,
      );
    },
  );

  test(
    'UDP OPTIONS uses the proxy, ignores unrelated transactions and accepts a SIP refusal as a response',
    () async {
      final server = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);
      server.writeEventsEnabled = false;
      final seen = Completer<String>();
      server.listen((event) {
        if (event != RawSocketEvent.read) return;
        final packet = server.receive()!;
        final request = ascii.decode(packet.data);
        seen.complete(request);
        for (final wrong in [true, false]) {
          server.send(
            ascii.encode(
              replyTo(request, wrong ? 200 : 405, wrongTransaction: wrong),
            ),
            packet.address,
            packet.port,
          );
        }
      });
      final reply = await probeSipOptions(
        registrar: 'pbx.example.invalid:5060',
        proxy: 'sip:127.0.0.1:${server.port};transport=udp',
        transport: 'udp',
        ipv6Enabled: false,
      );
      expect(reply.outcome, SipProbeOutcome.response);
      expect(reply.code, 405);
      final request = await seen.future;
      expect(
        request,
        startsWith(
          'OPTIONS sip:pbx.example.invalid:5060;transport=udp SIP/2.0\r\n',
        ),
      );
      expect(
        request,
        contains('Route: <sip:127.0.0.1:${server.port};transport=udp;lr>'),
      );
      expect(request.toLowerCase(), isNot(contains('authorization:')));
    },
  );

  test(
    'TCP port accepting a connection alone does not establish SIP reachability',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) {
        socket.listen((_) {
          socket.destroy();
        });
      });
      final reply = await probeSipOptions(
        registrar: '127.0.0.1:${server.port}',
        proxy: '',
        transport: 'tcp',
        ipv6Enabled: false,
      );
      expect(reply.outcome, isNot(SipProbeOutcome.response));
      expect(reply.code, isNull);
    },
  );

  test('TCP OPTIONS accepts a matching split response', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) {
      var request = '';
      socket.listen((data) async {
        request += ascii.decode(data);
        if (!request.contains('\r\n\r\n')) return;
        final reply = replyTo(request, 401);
        socket.write(reply.substring(0, 7));
        await socket.flush();
        socket.write(reply.substring(7));
        await socket.close();
      });
    });
    final reply = await probeSipOptions(
      registrar: '127.0.0.1:${server.port}',
      proxy: '',
      transport: 'tcp',
      ipv6Enabled: false,
    );
    expect(reply.outcome, SipProbeOutcome.response);
    expect(reply.code, 401);
  });

  test(
    'a stalled TLS handshake closes the TCP connection on timeout',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final closed = Completer<void>();
      server.listen((socket) {
        socket.listen(
          (_) {},
          onDone: () {
            socket.destroy();
            closed.complete();
          },
        );
      });
      final reply = await probeSipOptions(
        registrar: '127.0.0.1:${server.port}',
        proxy: '',
        transport: 'tls',
        ipv6Enabled: false,
        timeout: const Duration(milliseconds: 350),
      );
      expect(reply.outcome, SipProbeOutcome.timeout);
      await closed.future.timeout(const Duration(seconds: 2));
    },
  );

  test(
    'a silent UDP endpoint stays unconfirmed and can be cancelled',
    () async {
      final server = await RawDatagramSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(server.close);
      var cancel = false;
      Future<SipProbeReply> probe() => probeSipOptions(
        registrar: '127.0.0.1:${server.port}',
        proxy: '',
        transport: 'udp',
        ipv6Enabled: false,
        timeout: const Duration(milliseconds: 350),
        isCancelled: () => cancel,
      );
      expect((await probe()).outcome, SipProbeOutcome.timeout);
      final pending = probe();
      cancel = true;
      expect((await pending).outcome, SipProbeOutcome.cancelled);
    },
  );
}
