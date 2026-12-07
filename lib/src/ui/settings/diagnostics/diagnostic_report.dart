part of '../../../services/pjsip_service.dart';

enum PhoneDiagnosticKind { network, engine, line, speaker, microphone }

enum PhoneDiagnosticStatus {
  pending,
  checking,
  passed,
  warning,
  failed,
  skipped,
}

class PhoneDiagnosticItem {
  const PhoneDiagnosticItem(
    this.kind, {
    this.status = PhoneDiagnosticStatus.pending,
    this.account,
    this.isDefaultLine = false,
    this.networkTypes,
    this.line,
    this.audio,
  });

  final PhoneDiagnosticKind kind;
  final PhoneDiagnosticStatus status;
  final SipAccountInfo? account;
  final bool isDefaultLine;
  final List<ConnectivityResult>? networkTypes;
  final SipLineDiagnosticResult? line;
  final DiagnosticAudioSnapshot? audio;

  PhoneDiagnosticItem result(
    PhoneDiagnosticStatus status, {
    List<ConnectivityResult>? networkTypes,
    SipLineDiagnosticResult? line,
    DiagnosticAudioSnapshot? audio,
  }) => PhoneDiagnosticItem(
    kind,
    status: status,
    account: account,
    isDefaultLine: isDefaultLine,
    networkTypes: networkTypes,
    line: line,
    audio: audio,
  );

  bool get isFinished =>
      status != PhoneDiagnosticStatus.pending &&
      status != PhoneDiagnosticStatus.checking;
}

class PhoneDiagnosticProgress {
  PhoneDiagnosticProgress(List<PhoneDiagnosticItem> items)
    : items = List.unmodifiable(items);

  final List<PhoneDiagnosticItem> items;
  bool get isComplete => items.every((item) => item.isFinished);
  int get completedCount => items.where((item) => item.isFinished).length;
  Iterable<PhoneDiagnosticItem> get enabledLines =>
      items.where((item) => item.account?.registrationEnabled == true);
  int get confirmedLines => enabledLines
      .where(
        (item) => item.line?.registration == SipLineRegistration.registered,
      )
      .length;
}

PhoneDiagnosticStatus _audioDiagnosticStatus(
  DiagnosticAudioSnapshot? audio, {
  required bool speaker,
}) {
  if (audio == null) return PhoneDiagnosticStatus.warning;
  final present = speaker ? audio.hasPlayback : audio.hasCapture;
  final name = speaker ? audio.outputName : audio.inputName;
  final permission = audio.permission;
  if (present == false ||
      (!speaker &&
          (permission == PjsipMicrophonePermissionStatus.denied ||
              permission == PjsipMicrophonePermissionStatus.restricted))) {
    return PhoneDiagnosticStatus.failed;
  }
  if ((present == null && name == null) ||
      (speaker
          ? audio.speakerMuted || audio.speakerVolume == 0
          : audio.microphoneMuted ||
                audio.microphoneVolume == 0 ||
                permission == PjsipMicrophonePermissionStatus.notDetermined)) {
    return PhoneDiagnosticStatus.warning;
  }
  return PhoneDiagnosticStatus.passed;
}

PhoneDiagnosticStatus _lineDiagnosticStatus(SipLineDiagnosticResult line) {
  if (line.registration == SipLineRegistration.disabled ||
      line.reason == SipLineDiagnosticReason.offline ||
      line.reason == SipLineDiagnosticReason.engineUnavailable ||
      line.reason == SipLineDiagnosticReason.restoring ||
      line.reason == SipLineDiagnosticReason.networkChanging ||
      line.reason == SipLineDiagnosticReason.cancelled) {
    return PhoneDiagnosticStatus.skipped;
  }
  if (line.registration == SipLineRegistration.rejected ||
      line.registration == SipLineRegistration.unregistered) {
    return PhoneDiagnosticStatus.failed;
  }
  if (line.reason == SipLineDiagnosticReason.busy) {
    return PhoneDiagnosticStatus.skipped;
  }
  if (line.registration == SipLineRegistration.registered &&
      line.signaling == SipLineSignaling.responded) {
    return PhoneDiagnosticStatus.passed;
  }
  return PhoneDiagnosticStatus.warning;
}
