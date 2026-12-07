part of '../../../services/pjsip_service.dart';

abstract final class PhoneDiagnosticLocalizer {
  static String logSummary(PhoneDiagnosticProgress report) {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final details = report.items.where(
      (item) =>
          item.kind != PhoneDiagnosticKind.line ||
          item.status == PhoneDiagnosticStatus.failed ||
          item.status == PhoneDiagnosticStatus.warning,
    );
    final findings = details.map((item) {
      final name = switch (item.kind) {
        PhoneDiagnosticKind.network => '网络',
        PhoneDiagnosticKind.engine => '电话服务',
        PhoneDiagnosticKind.line => item.account?.displayName ?? '线路',
        PhoneDiagnosticKind.speaker => '扬声器',
        PhoneDiagnosticKind.microphone => '麦克风',
      };
      return '$name：${detail(zh, item)}';
    });
    return '[一键诊断] ${summary(zh, report)}。${findings.join('；')}';
  }

  static String summary(AppLocalizations text, PhoneDiagnosticProgress report) {
    final lines = report.enabledLines.length;
    final issues = report.items.where(
      (item) =>
          item.status == PhoneDiagnosticStatus.failed ||
          item.status == PhoneDiagnosticStatus.warning,
    );
    return [
      if (lines > 0)
        text.diagResultSummary(lines, report.confirmedLines)
      else if (report.items.any((item) => item.account != null))
        text.diagResultAllDisabled
      else
        text.dialNoLinesAdded,
      if (issues.isNotEmpty) text.diagResultIssues(issues.length),
      for (final item in issues.where((item) => item.isDefaultLine))
        text.diagResultDefaultLineIssue(item.account!.displayName),
    ].join(' · ');
  }

  static String detail(AppLocalizations text, PhoneDiagnosticItem item) {
    if (!item.isFinished) return '';
    switch (item.kind) {
      case PhoneDiagnosticKind.network:
        final types = item.networkTypes;
        if (types == null) return text.diagResultUnknown;
        if (types.isEmpty) return text.diagResultNoNetwork;
        final names = types
            .map(
              (type) => switch (type) {
                ConnectivityResult.ethernet => text.diagResultEthernet,
                ConnectivityResult.mobile => text.diagResultMobile,
                ConnectivityResult.wifi => 'Wi-Fi',
                ConnectivityResult.bluetooth => 'Bluetooth',
                ConnectivityResult.vpn => 'VPN',
                _ => text.diagResultOtherNetwork,
              },
            )
            .toSet();
        return text.diagResultNetwork(names.join(' / '));
      case PhoneDiagnosticKind.engine:
        if (item.status == PhoneDiagnosticStatus.warning) {
          return text.accountStatusRestarting;
        }
        return item.status == PhoneDiagnosticStatus.passed
            ? text.phoneServiceStarted
            : text.phoneServiceStopped;
      case PhoneDiagnosticKind.line:
        if (item.account == null) return text.dialNoLinesAdded;
        final line = item.line;
        return line == null ? text.diagResultUnknown : _line(text, line);
      case PhoneDiagnosticKind.speaker:
      case PhoneDiagnosticKind.microphone:
        final audio = item.audio;
        if (audio == null) return text.diagResultNoAudioInfo;
        final speaker = item.kind == PhoneDiagnosticKind.speaker;
        final name = speaker ? audio.outputName : audio.inputName;
        final present = speaker ? audio.hasPlayback : audio.hasCapture;
        return [
          ?name,
          if (present == false)
            speaker ? text.audioIssueNoSpeaker : text.audioIssueNoMicrophone
          else if (name == null)
            present == true
                ? text.diagResultAudioIdentified
                : text.diagResultNoAudioInfo,
          text.diagResultVolume(
            speaker ? audio.speakerVolume : audio.microphoneVolume,
          ),
          if (speaker ? audio.speakerMuted : audio.microphoneMuted)
            text.diagResultMuted,
          if (speaker && !audio.ringtoneEnabled) text.diagResultRingerOff,
          if (!speaker)
            switch (audio.permission) {
              PjsipMicrophonePermissionStatus.authorized =>
                text.audioPermissionEnabled,
              PjsipMicrophonePermissionStatus.denied =>
                text.audioPermissionDisabled,
              PjsipMicrophonePermissionStatus.restricted =>
                text.audioPermissionRestricted,
              PjsipMicrophonePermissionStatus.notDetermined =>
                text.audioPermissionPending,
              PjsipMicrophonePermissionStatus.unsupported =>
                text.audioPermissionSystemManaged,
              PjsipMicrophonePermissionStatus.unknown =>
                text.audioPermissionUnknown,
            },
        ].join(' · ');
    }
  }

  static String _line(AppLocalizations text, SipLineDiagnosticResult line) {
    final reason = switch (line.reason) {
      SipLineDiagnosticReason.none => null,
      SipLineDiagnosticReason.disabled => text.accountStatusDisabled,
      SipLineDiagnosticReason.restoring => text.accountStatusRestoring,
      SipLineDiagnosticReason.busy => text.diagResultLineBusy,
      SipLineDiagnosticReason.offline => text.diagResultNoNetwork,
      SipLineDiagnosticReason.networkChanging => text.diagResultNetworkChanging,
      SipLineDiagnosticReason.engineUnavailable => text.phoneServiceStopped,
      SipLineDiagnosticReason.unavailableAccount ||
      SipLineDiagnosticReason.cancelled => text.diagResultLineChanged,
      SipLineDiagnosticReason.unsupportedRoute =>
        text.diagResultUnsupportedRoute,
      SipLineDiagnosticReason.dns => text.diagResultDns,
      SipLineDiagnosticReason.tls => text.diagResultTls,
      SipLineDiagnosticReason.socket => text.diagResultSocket,
      SipLineDiagnosticReason.timeout => text.diagResultTimeout,
    };
    if (line.registration == SipLineRegistration.disabled) {
      return text.accountStatusDisabled;
    }
    if (line.signaling == SipLineSignaling.skipped &&
        reason != null &&
        line.reason != SipLineDiagnosticReason.busy) {
      return reason;
    }
    final registration = switch (line.registration) {
      SipLineRegistration.registered => text.diagResultRegistered,
      SipLineRegistration.registering => text.diagResultRegistering,
      SipLineRegistration.unregistered => text.diagResultUnregistered,
      SipLineRegistration.rejected => text.diagResultRejected,
      SipLineRegistration.unavailable => text.diagResultRegUnknown,
      SipLineRegistration.disabled => text.accountStatusDisabled,
    };
    final signal = switch (line.signaling) {
      SipLineSignaling.responded => text.diagResultResponded,
      SipLineSignaling.noResponse => text.diagResultTimeout,
      _ => text.diagResultUnconfirmed,
    };
    final registerTime =
        line.registrationObservedAt ??
        (line.evidence == SipLineEvidence.registration
            ? line.observedAt
            : null);
    final registerStamp = registerTime == null
        ? ''
        : ', ${_timestamp(registerTime)}';
    return [
      if (line.signaling == SipLineSignaling.noResponse)
        'OPTIONS · ${reason ?? signal}'
      else
        reason ?? signal,
      if (line.evidence == SipLineEvidence.options && line.sipCode != null) ...[
        'OPTIONS ${line.sipCode}',
        if (line.observedAt case final DateTime time) _timestamp(time),
      ],
      if (line.registrationCode case final int code when code > 0)
        '$registration (REGISTER $code$registerStamp)'
      else
        registration,
    ].join(' · ');
  }

  static String _timestamp(DateTime time) =>
      time.toLocal().toIso8601String().split('.').first.replaceFirst('T', ' ');
}
