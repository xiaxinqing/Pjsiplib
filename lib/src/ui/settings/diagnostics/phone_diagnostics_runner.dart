part of '../../../services/pjsip_service.dart';

extension PhoneDiagnostics on PjsipService {
  /// 弹窗打开或点击重新检测时订阅一次，关闭弹窗时取消本轮检测。
  Stream<PhoneDiagnosticProgress> runPhoneDiagnostics() {
    var cancelled = false;
    bool isCancelled() => cancelled || _isDisposed;

    late final StreamController<PhoneDiagnosticProgress> controller;
    controller = StreamController(
      onListen: () async {
        try {
          await _PhoneDiagnosticRun(this, controller.add, isCancelled).run();
        } catch (error, stack) {
          if (!isCancelled()) controller.addError(error, stack);
        } finally {
          unawaited(controller.close());
        }
      },
      onCancel: () => cancelled = true,
    );
    return controller.stream;
  }
}

/// 保存单次检测的各项结果；弹窗重新检测时创建新的实例。
class _PhoneDiagnosticRun {
  _PhoneDiagnosticRun(this.service, this.emit, this.isCancelled);

  final PjsipService service;
  final void Function(PhoneDiagnosticProgress) emit;
  final bool Function() isCancelled;

  late final PhoneDiagnosticItem _engine;
  late final List<PhoneDiagnosticItem> _lines;
  var _network = const PhoneDiagnosticItem(
    PhoneDiagnosticKind.network,
    status: PhoneDiagnosticStatus.checking,
  );
  var _speaker = const PhoneDiagnosticItem(
    PhoneDiagnosticKind.speaker,
    status: PhoneDiagnosticStatus.checking,
  );
  var _microphone = const PhoneDiagnosticItem(
    PhoneDiagnosticKind.microphone,
    status: PhoneDiagnosticStatus.checking,
  );

  /// 先读取电话服务状态和线路列表。音频独立检测，线路等网络结果出来后再逐条检查。
  Future<void> run() async {
    final initial = service._uiState;
    _engine = PhoneDiagnosticItem(
      PhoneDiagnosticKind.engine,
      status: initial.isPhoneServiceRestarting
          ? PhoneDiagnosticStatus.warning
          : initial.isInitialized
          ? PhoneDiagnosticStatus.passed
          : PhoneDiagnosticStatus.failed,
    );
    _lines = [
      for (final account in initial.accounts.values)
        PhoneDiagnosticItem(
          PhoneDiagnosticKind.line,
          account: account,
          isDefaultLine: account.accId == initial.defaultAccountId,
        ),
      if (initial.accounts.isEmpty)
        const PhoneDiagnosticItem(PhoneDiagnosticKind.line),
    ];
    _publishProgress();

    await Future.wait([_checkAudio(), _checkNetworkThenLines()]);
    if (isCancelled()) return;
    final report = _report;
    service._addLog(PhoneDiagnosticLocalizer.logSummary(report));
    emit(report);
  }

  PhoneDiagnosticProgress get _report => PhoneDiagnosticProgress([
    _network,
    _engine,
    ..._lines,
    _speaker,
    _microphone,
  ]);

  void _publishProgress() {
    if (isCancelled()) return;
    final report = _report;
    // 最后一次更新由 run 在写入摘要日志后统一发出。
    if (!report.isComplete) emit(report);
  }

  Future<void> _checkAudio() async {
    DiagnosticAudioSnapshot? audio;
    try {
      audio = await service.readDiagnosticAudio().timeout(
        const Duration(seconds: 4),
      );
    } catch (_) {
      // 无法读取音频设备时，仍继续其他检测。
    }
    if (isCancelled()) return;
    _speaker = _speaker.result(
      _audioDiagnosticStatus(audio, speaker: true),
      audio: audio,
    );
    _microphone = _microphone.result(
      _audioDiagnosticStatus(audio, speaker: false),
      audio: audio,
    );
    _publishProgress();
  }

  Future<void> _checkNetworkThenLines() async {
    // 查询系统网络前记录快照，以便线路检测识别中途发生的网卡切换。
    final lineRun = service.beginSipLineDiagnosticRun();
    _network = await _checkDiagnosticNetwork(service._connectivity);
    if (isCancelled()) return;
    _publishProgress();

    final networkAvailable = _network.networkTypes?.isNotEmpty;
    var next = 0;
    Future<void> checkNextLines() async {
      while (!isCancelled() && next < _lines.length) {
        final index = next++;
        await _checkLine(index, networkAvailable, lineRun);
      }
    }

    // 最多并行检查四条线路，每个结果写回自己的位置，保留弹窗中的线路顺序。
    await Future.wait(
      List.generate(math.min(4, _lines.length), (_) => checkNextLines()),
    );
  }

  Future<void> _checkLine(
    int index,
    bool? networkAvailable,
    SipLineDiagnosticRun lineRun,
  ) async {
    final item = _lines[index];
    final account = item.account;
    if (account == null) {
      _lines[index] = item.result(PhoneDiagnosticStatus.skipped);
      _publishProgress();
      return;
    }

    _lines[index] = item.result(PhoneDiagnosticStatus.checking);
    _publishProgress();
    try {
      // 排队期间 PJSUA 可能复用账号 ID，探测前用最初的线路配置核对身份。
      final current = service._uiState.accounts[account.accId];
      final sameLine =
          current != null &&
          current.username == account.username &&
          current.host == account.host &&
          current.transport == account.transport &&
          current.outboundProxy == account.outboundProxy;
      final line = sameLine
          ? await service.diagnoseSipLine(
              account.accId,
              networkAvailable: networkAvailable,
              isCancelled: isCancelled,
              run: lineRun,
            )
          : const SipLineDiagnosticResult(
              registration: SipLineRegistration.unavailable,
              signaling: SipLineSignaling.skipped,
              reason: SipLineDiagnosticReason.unavailableAccount,
            );
      if (isCancelled()) return;
      _lines[index] = item.result(_lineDiagnosticStatus(line), line: line);
    } catch (_) {
      if (isCancelled()) return;
      _lines[index] = item.result(PhoneDiagnosticStatus.warning);
    }
    _publishProgress();
  }
}
