part of '../../../services/pjsip_service.dart';

enum SipLineRegistration {
  registered,
  registering,
  disabled,
  unregistered,
  rejected,
  unavailable,
}

enum SipLineSignaling {
  responded,
  noResponse,
  transportError,
  unconfirmed,
  skipped,
}

enum SipLineEvidence { registration, options, none }

enum SipLineDiagnosticReason {
  none,
  disabled,
  restoring,
  busy,
  offline,
  networkChanging,
  engineUnavailable,
  unavailableAccount,
  unsupportedRoute,
  cancelled,
  dns,
  tls,
  socket,
  timeout,
}

class SipLineDiagnosticResult {
  const SipLineDiagnosticResult({
    required this.registration,
    required this.signaling,
    this.evidence = SipLineEvidence.none,
    this.reason = SipLineDiagnosticReason.none,
    this.sipCode,
    this.registrationCode,
    this.registrationObservedAt,
    this.observedAt,
  });

  factory SipLineDiagnosticResult._skipped(SipLineDiagnosticReason reason) =>
      SipLineDiagnosticResult(
        registration: switch (reason) {
          SipLineDiagnosticReason.disabled => SipLineRegistration.disabled,
          SipLineDiagnosticReason.restoring => SipLineRegistration.registering,
          _ => SipLineRegistration.unavailable,
        },
        signaling: SipLineSignaling.skipped,
        reason: reason,
      );

  final SipLineRegistration registration;
  final SipLineSignaling signaling;
  final SipLineEvidence evidence;
  final SipLineDiagnosticReason reason;

  /// 只有实际收到 SIP 响应时，才记录此状态码。
  final int? sipCode;
  final int? registrationCode;
  final DateTime? registrationObservedAt;

  /// 本机记录 REGISTER 回调或 OPTIONS 应答的时间，用于区分当前和历史结果。
  final DateTime? observedAt;
}

class _SipRegistrationObservation {
  const _SipRegistrationObservation(this.code, this.time, this.accepted);
  final int code;
  final DateTime time;
  final bool accepted;
}

typedef _DiagnosticNetworkSnapshot = ({
  Set<ConnectivityResult>? interfaces,
  DateTime? ipChange,
  bool offline,
});

typedef _DiagnosticRegistrationSnapshot = ({
  SipLineRegistration status,
  int? code,
  _SipRegistrationObservation? observation,
});

typedef _SipOptionsTarget = ({
  String registrar,
  String proxy,
  SipTransport transport,
  bool ipv6,
  Set<ConnectivityResult>? interfaces,
  DateTime? ipChange,
});

/// 一次手动诊断期间，相同 SIP 节点可复用已经核实的 OPTIONS 响应。
/// 每条线路的注册状态仍需单独读取。
class SipLineDiagnosticRun {
  _DiagnosticNetworkSnapshot? _networkAtCheck;
  final _responses = <_SipOptionsTarget, ({int code, DateTime receivedAt})>{};
}

extension PjsipLineDiagnostics on PjsipService {
  _DiagnosticNetworkSnapshot get _diagnosticNetwork => (
    interfaces: _lastConnectivityTypes,
    ipChange: _lastSipIpChangeAt,
    offline:
        !_uiState.isNetworkAvailable ||
        _uiState.networkState == PjsipNetworkState.offline,
  );

  /// 查询系统网络状态前，先记录后台监听器当时的网络状态，
  /// 以便识别其他线路检测期间发生的网卡切换。
  SipLineDiagnosticRun beginSipLineDiagnosticRun() =>
      SipLineDiagnosticRun().._networkAtCheck = _diagnosticNetwork;

  /// 分别报告本账号的注册状态和 SIP 节点的可达性。只有走到第 4 步才会主动发包。
  Future<SipLineDiagnosticResult> diagnoseSipLine(
    int accId, {
    bool? networkAvailable,
    bool Function()? isCancelled,
    SipLineDiagnosticRun? run,
  }) async {
    bool cancelled() =>
        _isDisposed ||
        _applicationShutdownFuture != null ||
        isCancelled?.call() == true;

    // 第 1 步：确认线路仍然启用，并在访问原生账号前检查网络与引擎状态。
    if (cancelled()) {
      return SipLineDiagnosticResult._skipped(
        SipLineDiagnosticReason.cancelled,
      );
    }
    final account = _uiState.accounts[accId];
    if (account == null) {
      return SipLineDiagnosticResult._skipped(
        SipLineDiagnosticReason.unavailableAccount,
      );
    }
    if (!account.registrationEnabled) {
      return SipLineDiagnosticResult._skipped(SipLineDiagnosticReason.disabled);
    }
    if (account.isRestoringPlaceholder) {
      return SipLineDiagnosticResult._skipped(
        SipLineDiagnosticReason.restoring,
      );
    }

    final networkAtCheck = run?._networkAtCheck ?? _diagnosticNetwork;
    final freshLanOverCachedOffline =
        networkAvailable == true && networkAtCheck.offline;
    SipLineDiagnosticReason? blocked({bool activeProbe = false}) => cancelled()
        ? SipLineDiagnosticReason.cancelled
        : _lineDiagnosticBlock(
            account,
            networkAtCheck,
            networkAvailable: networkAvailable,
            freshLanOverCachedOffline: freshLanOverCachedOffline,
            activeProbe: activeProbe,
          );

    final initialBlock = blocked();
    if (initialBlock != null) {
      return SipLineDiagnosticResult._skipped(initialBlock);
    }

    // 第 2 步：读取本线路的注册快照，优先采用最近 30 秒内确认过的 REGISTER 成功响应。
    _DiagnosticRegistrationSnapshot readRegistration() =>
        _readLineDiagnosticRegistration(
          accId,
          readNative: !freshLanOverCachedOffline,
        );
    final registration = readRegistration();
    final recent = registration.recentConfirmation;
    if (recent != null) {
      return registration.report(
        SipLineSignaling.responded,
        evidence: SipLineEvidence.registration,
        code: registration.code,
        time: recent.time,
      );
    }

    // 第 3 步：检查本轮是否已收到相同目标的 OPTIONS 应答。注册服务器、出站代理、
    // 传输方式、IPv6 设置和网络快照均须一致；其他线路的应答只用于判断节点可达。
    final target = _lineOptionsTarget(account, networkAtCheck);
    final previous = run?._responses[target];
    if (previous != null) {
      return registration.report(
        SipLineSignaling.responded,
        evidence: SipLineEvidence.options,
        code: previous.code,
        time: previous.receivedAt,
      );
    }

    // 第 4 步：当前没有通话、待拨号或本线路注册操作时，向配置的下一跳发送无凭据的 OPTIONS。
    // 超时表示本次未收到匹配的 SIP 应答。
    final probeBlock = blocked(activeProbe: true);
    if (probeBlock != null) {
      return registration.report(SipLineSignaling.skipped, reason: probeBlock);
    }
    final probe = await probeSipOptions(
      registrar: target.registrar,
      proxy: target.proxy,
      transport: target.transport.uriParam,
      ipv6Enabled: target.ipv6,
      isCancelled: () => blocked(activeProbe: true) != null,
    );
    final changed = blocked(activeProbe: true);
    if (changed != null) return SipLineDiagnosticResult._skipped(changed);

    // 等待应答期间，原生层可能已完成重新注册。
    final latestRegistration = readRegistration();
    final code = probe.code;
    final receivedAt = code == null ? null : DateTime.now();
    if (code != null && receivedAt != null) {
      run?._responses[target] = (code: code, receivedAt: receivedAt);
    }
    return latestRegistration.reportProbe(probe, receivedAt);
  }

  _SipOptionsTarget _lineOptionsTarget(
    SipAccountInfo account,
    _DiagnosticNetworkSnapshot network,
  ) => (
    registrar: account.host,
    proxy: _normalizeOutboundProxyUri(account.outboundProxy, account.transport),
    transport: account.transport,
    ipv6: account.ipv6Enabled,
    interfaces: network.interfaces,
    ipChange: network.ipChange,
  );

  SipLineDiagnosticReason? _lineDiagnosticBlock(
    SipAccountInfo account,
    _DiagnosticNetworkSnapshot networkAtCheck, {
    required bool? networkAvailable,
    required bool freshLanOverCachedOffline,
    required bool activeProbe,
  }) {
    if (!_uiState.isInitialized || _uiState.isPhoneServiceRestarting) {
      return SipLineDiagnosticReason.engineUnavailable;
    }
    final currentNetwork = _diagnosticNetwork;
    if (networkAvailable == false ||
        (currentNetwork.offline &&
            (!freshLanOverCachedOffline || networkAtCheck != currentNetwork))) {
      return SipLineDiagnosticReason.offline;
    }
    // 离线后，IP 恢复标记会一直保留到网络恢复。若后台仍保留旧标记，
    // 但本次检测已确认局域网可用，则允许单独探测 SIP 节点。
    if (_ipChangeInProgress ||
        (_pendingIpChange && !freshLanOverCachedOffline) ||
        networkAtCheck != currentNetwork ||
        _uiState.networkState == PjsipNetworkState.waitingForStableNetwork) {
      return SipLineDiagnosticReason.networkChanging;
    }
    final current = _uiState.accounts[account.accId];
    if (current == null ||
        current.username != account.username ||
        current.authUsername != account.authUsername ||
        current.password != account.password ||
        current.host != account.host ||
        current.outboundProxy != account.outboundProxy ||
        current.transport != account.transport ||
        current.ipv6Enabled != account.ipv6Enabled) {
      return SipLineDiagnosticReason.unavailableAccount;
    }
    if (!current.registrationEnabled) return SipLineDiagnosticReason.disabled;
    if (current.isRestoringPlaceholder ||
        current.restartPhase != SipAccountRestartPhase.none) {
      return SipLineDiagnosticReason.restoring;
    }
    if (activeProbe &&
        (current.registrationActionInProgress ||
            _uiState.calls.isNotEmpty ||
            _uiState.pendingDial != null)) {
      return SipLineDiagnosticReason.busy;
    }
    return null;
  }

  /// 读取 PJSUA 的当前状态与注册回调记录，供本次诊断使用。
  _DiagnosticRegistrationSnapshot _readLineDiagnosticRegistration(
    int accId, {
    required bool readNative,
  }) {
    final cached = _uiState.accounts[accId]!.registrationStatus;
    final observed = _lineDiagnosticObservations[accId];
    // 即使无法读取原生注册状态，也能沿已保存的线路路由发送 OPTIONS。
    // 保留上次 REGISTER 状态码，便于与本次探测结果对照。
    final unavailable = (
      status: SipLineRegistration.unavailable,
      code: cached,
      observation: observed?.code == cached ? observed : null,
    );
    if (!readNative || _bindings.pjsua_acc_is_valid(accId) == 0) {
      return unavailable;
    }
    return using((Arena arena) {
      final info = arena<pjsua_acc_info>();
      if (_bindings.pjsua_acc_get_info(accId, info) != 0) return unavailable;
      final code = info.ref.statusAsInt;
      final matchingObservation = observed?.code == code ? observed : null;
      final registration = classifySipDiagnosticRegistration(
        code,
        info.ref.expires,
        nativeError: info.ref.reg_last_err,
        inProgress: _uiState.accounts[accId]!.registrationActionInProgress,
        hasCurrentConfirmation: matchingObservation?.accepted == true,
      );
      return (
        status: registration,
        code: code,
        observation: matchingObservation,
      );
    });
  }
}

extension on _DiagnosticRegistrationSnapshot {
  // 这 30 秒从检查时刻向前计算，可以包含打开弹窗前收到的注册回调。
  _SipRegistrationObservation? get recentConfirmation {
    final observed = observation;
    final now = DateTime.now();
    if (status == SipLineRegistration.registered &&
        observed != null &&
        observed.accepted &&
        !observed.time.isAfter(now) &&
        now.difference(observed.time) <= const Duration(seconds: 30)) {
      return observed;
    }
    return null;
  }

  SipLineDiagnosticResult report(
    SipLineSignaling signaling, {
    SipLineEvidence evidence = SipLineEvidence.none,
    SipLineDiagnosticReason reason = SipLineDiagnosticReason.none,
    int? code,
    DateTime? time,
  }) => SipLineDiagnosticResult(
    registration: status,
    registrationCode: this.code,
    registrationObservedAt: observation?.time,
    signaling: signaling,
    evidence: evidence,
    reason: reason,
    sipCode: code,
    observedAt: time,
  );

  SipLineDiagnosticResult reportProbe(
    SipProbeReply probe,
    DateTime? receivedAt,
  ) {
    final (signal, reason) = switch (probe.outcome) {
      SipProbeOutcome.response => (
        SipLineSignaling.responded,
        SipLineDiagnosticReason.none,
      ),
      SipProbeOutcome.timeout => (
        SipLineSignaling.noResponse,
        SipLineDiagnosticReason.timeout,
      ),
      SipProbeOutcome.noSipReply => (
        SipLineSignaling.noResponse,
        SipLineDiagnosticReason.none,
      ),
      SipProbeOutcome.dns => (
        SipLineSignaling.transportError,
        SipLineDiagnosticReason.dns,
      ),
      SipProbeOutcome.tls => (
        SipLineSignaling.transportError,
        SipLineDiagnosticReason.tls,
      ),
      SipProbeOutcome.socket => (
        SipLineSignaling.transportError,
        SipLineDiagnosticReason.socket,
      ),
      SipProbeOutcome.unsupportedRoute => (
        SipLineSignaling.unconfirmed,
        SipLineDiagnosticReason.unsupportedRoute,
      ),
      SipProbeOutcome.cancelled => (
        SipLineSignaling.skipped,
        SipLineDiagnosticReason.cancelled,
      ),
    };
    return report(
      signal,
      reason: reason,
      evidence: probe.outcome == SipProbeOutcome.response
          ? SipLineEvidence.options
          : SipLineEvidence.none,
      code: probe.code,
      time: receivedAt,
    );
  }
}

@visibleForTesting
SipLineRegistration classifySipDiagnosticRegistration(
  int code,
  int expires, {
  required int nativeError,
  required bool inProgress,
  required bool hasCurrentConfirmation,
}) {
  if (inProgress || (code >= 100 && code < 200)) {
    return SipLineRegistration.registering;
  }
  // 没有注册会话时，PJSIP 的无符号过期时间字段用 0xffffffff 表示 -1。
  if (code == 200 && expires > 0 && expires != 0xffffffff && nativeError == 0) {
    return hasCurrentConfirmation
        ? SipLineRegistration.registered
        : SipLineRegistration.unavailable;
  }
  if (code == 401 || code == 403 || code == 407) {
    return SipLineRegistration.rejected;
  }
  return SipLineRegistration.unregistered;
}
