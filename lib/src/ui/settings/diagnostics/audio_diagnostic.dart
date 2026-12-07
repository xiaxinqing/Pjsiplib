part of '../../../services/pjsip_service.dart';

class DiagnosticAudioSnapshot {
  const DiagnosticAudioSnapshot({
    this.inputName,
    this.outputName,
    this.hasCapture,
    this.hasPlayback,
    required this.permission,
    required this.microphoneMuted,
    required this.speakerMuted,
    required this.microphoneVolume,
    required this.speakerVolume,
    required this.ringtoneEnabled,
  });

  final String? inputName;
  final String? outputName;
  // null 表示未能从已就绪的电话引擎取得设备枚举结果。
  final bool? hasCapture;
  final bool? hasPlayback;
  final PjsipMicrophonePermissionStatus permission;
  final bool microphoneMuted;
  final bool speakerMuted;
  final int microphoneVolume;
  final int speakerVolume;
  final bool ringtoneEnabled;
}

enum DiagnosticAudioTestKind { speaker, microphone }

enum DiagnosticAudioTestResult {
  completed,
  busy,
  unavailable,
  interrupted,
  failed,
}

class _DiagnosticAudioRun {
  _DiagnosticAudioRun(this.owner);

  final Object owner;
  final result = Completer<DiagnosticAudioTestResult>();
  Directory? recordingDirectory;
}

extension PjsipAudioDiagnostics on PjsipService {
  /// 只查询设备路由和授权，不刷新驱动、重开声卡或申请系统权限。
  Future<DiagnosticAudioSnapshot> readDiagnosticAudio() async {
    final initial = _uiState;
    final route = await _audioDeviceChangeController.getCurrentAudioRoute(
      readOnly: true,
    );
    final permission = Platform.isMacOS
        ? _parseMicrophonePermissionStatus(
            await _readMacOsMicrophoneAuthorizationStatus(logFailure: false),
          )
        : PjsipMicrophonePermissionStatus.unsupported;
    final current = _isDisposed ? initial : _uiState;
    final devices =
        current.isInitialized &&
            !current.isPhoneServiceRestarting &&
            !_isDisposed &&
            _applicationShutdownFuture == null
        ? using((arena) => _enumerateAudioDevices(arena, 64, logFailure: false))
        : null;
    bool? available({required bool capture}) {
      if (devices == null) return null;
      final name = capture ? route?.input?.name : route?.output?.name;
      // macOS 跟随系统当前选定的音频设备，也支持用户选中的虚拟设备。
      // 按该设备检查可用性，避免列表中的其他设备掩盖当前设备缺失的问题。
      if (Platform.isMacOS &&
          current.audioDeviceMode == PjsipAudioDeviceMode.automatic &&
          route != null) {
        return PjsipAudioDevicePolicy.resolveSystemEndpointDeviceId(
              devices: devices,
              systemDeviceName: name,
              capture: capture,
            ) !=
            null;
      }
      final usable = capture ? _isUsableCaptureDevice : _isUsablePlaybackDevice;
      return devices.any((device) => device.id >= 0 && usable(device));
    }

    return DiagnosticAudioSnapshot(
      inputName: route?.input?.name,
      outputName: route?.output?.name,
      hasCapture: available(capture: true),
      hasPlayback: available(capture: false),
      permission: permission,
      microphoneMuted: current.isMicrophoneMuted,
      speakerMuted: current.isSpeakerMuted,
      microphoneVolume: current.microphoneVolume,
      speakerVolume: current.speakerVolume,
      ringtoneEnabled: current.incomingRingtoneEnabled,
    );
  }

  Future<DiagnosticAudioTestResult> runDiagnosticAudioTest(
    DiagnosticAudioTestKind kind,
    Object owner,
  ) async {
    if (_isDisposed ||
        !_uiState.isInitialized ||
        _uiState.isPhoneServiceRestarting ||
        _applicationShutdownFuture != null) {
      return DiagnosticAudioTestResult.unavailable;
    }
    if (_uiState.calls.isNotEmpty ||
        _uiState.pendingDial != null ||
        _uiState.playingRecordingId != null ||
        _audio.diagnosticRun != null ||
        _uiState.isMicrophoneTesting ||
        _uiState.isSpeakerTesting) {
      return DiagnosticAudioTestResult.busy;
    }
    final run = _DiagnosticAudioRun(owner);
    _audio.diagnosticRun = run;
    unawaited(_startDiagnosticAudioTest(kind, run));
    return run.result.future;
  }

  Future<void> _startDiagnosticAudioTest(
    DiagnosticAudioTestKind kind,
    _DiagnosticAudioRun run,
  ) async {
    try {
      switch (kind) {
        case DiagnosticAudioTestKind.speaker:
          await _startSpeakerTest();
          if (_audio.speakerTestPlayerId == null) _failDiagnosticAudioTest(run);
        case DiagnosticAudioTestKind.microphone:
          if (Platform.isMacOS) {
            final permission = _parseMicrophonePermissionStatus(
              await _readMacOsMicrophoneAuthorizationStatus().timeout(
                const Duration(seconds: 3),
              ),
            );
            if (!identical(_audio.diagnosticRun, run)) return;
            if (permission == PjsipMicrophonePermissionStatus.denied ||
                permission == PjsipMicrophonePermissionStatus.restricted) {
              _failDiagnosticAudioTest(run);
              return;
            }
          }
          await _setMicrophoneTesting(true);
          if (_audio.microphoneTestRecorderId == null) {
            _failDiagnosticAudioTest(run);
          }
      }
    } catch (error) {
      debugPrint('Audio diagnostic could not start: $error');
      _failDiagnosticAudioTest(run);
    }
  }

  void cancelDiagnosticAudioTest(Object owner) {
    if (identical(owner, _audio.diagnosticRun?.owner)) {
      _interruptDiagnosticAudioTest();
    }
  }

  void _interruptDiagnosticAudioTest() {
    if (_audio.diagnosticRun != null) cancelAudioTests();
  }

  void _failDiagnosticAudioTest(_DiagnosticAudioRun run) {
    if (!identical(_audio.diagnosticRun, run)) return;
    _completeDiagnosticAudioTest(run, DiagnosticAudioTestResult.failed);
    cancelAudioTests();
  }

  void _completeDiagnosticAudioTest(
    _DiagnosticAudioRun? run,
    DiagnosticAudioTestResult result,
  ) {
    if (run == null || !identical(_audio.diagnosticRun, run)) return;
    _audio.diagnosticRun = null;
    run.result.complete(result);
    final dir = run.recordingDirectory;
    if (dir != null) scheduleMicrotask(() => _deleteDiagnosticRecording(dir));
  }

  Future<void> _deleteDiagnosticRecording(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on Exception catch (error) {
      debugPrint('Could not remove temporary diagnostic recording: $error');
    }
  }
}
