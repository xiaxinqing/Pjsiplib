import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lucide_icons_flutter/lucide_icons.dart';

import '../../../../l10n/app_localizations.dart';
import '../../../localization/build_context_l10n.dart';
import '../../../services/pjsip_service.dart';
import '../../core/app_colors.dart';

Future<void> showPhoneDiagnosticsDialog(
  BuildContext context, {
  required bool Function(PjsipUIState, SipAccountInfo) canEditLine,
  required Future<void> Function(PjsipUIState, SipAccountInfo) onEditLine,
}) {
  return showDialog<void>(
    context: context,
    builder: (_) => _PhoneDiagnosticsDialog(
      canEditLine: canEditLine,
      onEditLine: onEditLine,
    ),
  );
}

class _PhoneDiagnosticsDialog extends ConsumerStatefulWidget {
  const _PhoneDiagnosticsDialog({
    required this.canEditLine,
    required this.onEditLine,
  });

  final bool Function(PjsipUIState, SipAccountInfo) canEditLine;
  final Future<void> Function(PjsipUIState, SipAccountInfo) onEditLine;

  @override
  ConsumerState<_PhoneDiagnosticsDialog> createState() =>
      _PhoneDiagnosticsDialogState();
}

class _PhoneDiagnosticsDialogState
    extends ConsumerState<_PhoneDiagnosticsDialog> {
  late final PjsipService _service;
  StreamSubscription<PhoneDiagnosticProgress>? _subscription;
  PhoneDiagnosticProgress? _report;
  bool _runFailed = false;
  final _audioOwner = Object();
  final _audioResults = <DiagnosticAudioTestKind, DiagnosticAudioTestResult>{};
  final _heard = <DiagnosticAudioTestKind, bool>{};
  DiagnosticAudioTestKind? _testing;

  @override
  void initState() {
    super.initState();
    _service = ref.read(pjsipServiceProvider.notifier);
    _startChecks();
  }

  void _startChecks() {
    _subscription = _service.runPhoneDiagnostics().listen(
      (report) => setState(() => _report = report),
      onError: (Object error, StackTrace stack) {
        setState(() => _runFailed = true);
      },
    );
  }

  void _stopChecks() {
    final subscription = _subscription;
    if (subscription == null) return;
    _subscription = null;
    unawaited(subscription.cancel());
    // 弹窗可能在界面构建期间关闭。等当前同步操作结束后，再释放本次试听占用的音频资源。
    scheduleMicrotask(() => _service.cancelDiagnosticAudioTest(_audioOwner));
  }

  @override
  void dispose() {
    _stopChecks();
    super.dispose();
  }

  void _rerun() {
    unawaited(_subscription?.cancel());
    setState(() {
      _report = null;
      _runFailed = false;
      _heard.clear();
      _audioResults.clear();
    });
    _startChecks();
  }

  Future<void> _testAudio(DiagnosticAudioTestKind kind) async {
    if (_testing != null) return;
    setState(() {
      _testing = kind;
      _audioResults.remove(kind);
      _heard.remove(kind);
    });
    var result = DiagnosticAudioTestResult.failed;
    try {
      result = await _service.runDiagnosticAudioTest(kind, _audioOwner);
    } catch (error, stack) {
      debugPrint('Audio diagnostic failed: $error\n$stack');
    } finally {
      if (mounted && _subscription != null) {
        setState(() {
          _testing = null;
          _audioResults[kind] = result;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final uiState = ref.watch(pjsipServiceProvider);
    final report = _report;
    final complete = report?.isComplete ?? false;
    final items = report?.items ?? const <PhoneDiagnosticItem>[];
    final done = report?.completedCount ?? 0;
    final theme = Theme.of(context).textTheme;
    final checking = items.where(
      (item) => item.status == PhoneDiagnosticStatus.checking,
    );
    final activeItem =
        checking.where((item) => item.account != null).firstOrNull ??
        checking.firstOrNull;
    final summary = switch (report) {
      _ when _runFailed => l10n.diagnosticsRunFailed,
      null => l10n.diagnosticsChecking,
      _ when complete => PhoneDiagnosticLocalizer.summary(l10n, report),
      _ when activeItem != null => l10n.diagnosticsCheckingItem(
        _itemHeading(l10n, activeItem).$2,
      ),
      _ => l10n.diagnosticsChecking,
    };
    return PopScope<void>(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _stopChecks();
      },
      child: Dialog(
        key: const Key('phoneDiagnosticsDialog'),
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 550, maxHeight: 590),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(l10n.diagnosticsPhoneTitle, style: theme.titleLarge),
                    const SizedBox(height: 8),
                    if (complete || _runFailed)
                      Text(summary, style: theme.bodyMedium)
                    else
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              summary,
                              style: theme.bodyMedium,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (items.isNotEmpty) ...[
                            const SizedBox(width: 12),
                            Text(
                              '$done/${items.length}',
                              style: theme.labelMedium,
                            ),
                          ],
                        ],
                      ),
                    const SizedBox(height: 10),
                    LinearProgressIndicator(
                      key: const Key('phoneDiagnosticsProgress'),
                      value: items.isEmpty ? 0 : done / items.length,
                      minHeight: 4,
                      borderRadius: BorderRadius.circular(6),
                      semanticsLabel: l10n.diagnosticsProgress(
                        done,
                        items.length,
                      ),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  itemCount: items.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, index) =>
                      _buildItem(items[index], uiState, complete),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 24, 14),
                child: OverflowBar(
                  spacing: 8,
                  alignment: MainAxisAlignment.end,
                  children: [
                    if (complete || _runFailed)
                      OutlinedButton.icon(
                        key: const Key('phoneDiagnosticsRerun'),
                        onPressed: _testing == null ? _rerun : null,
                        icon: const Icon(LucideIcons.refreshCw300),
                        label: Text(l10n.diagnosticsRerun),
                      ),
                    FilledButton(
                      key: const Key('phoneDiagnosticsClose'),
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(
                        complete ? l10n.diagnosticsDone : l10n.commonClose,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  (IconData, String) _itemHeading(
    AppLocalizations l10n,
    PhoneDiagnosticItem item,
  ) {
    final account = item.account;
    return switch (item.kind) {
      PhoneDiagnosticKind.network => (LucideIcons.network300, l10n.dialNetwork),
      PhoneDiagnosticKind.engine => (
        LucideIcons.serverCog300,
        l10n.aboutPhoneService,
      ),
      PhoneDiagnosticKind.line => (
        LucideIcons.route300,
        account == null
            ? l10n.diagnosticsSipLines
            : account.displayName == account.username
            ? account.username
            : '${account.displayName} · ${account.username}',
      ),
      PhoneDiagnosticKind.speaker => (
        LucideIcons.volume2300,
        l10n.audioOutputDevice,
      ),
      PhoneDiagnosticKind.microphone => (
        LucideIcons.mic300,
        l10n.audioMicrophone,
      ),
    };
  }

  Widget _buildItem(
    PhoneDiagnosticItem item,
    PjsipUIState uiState,
    bool complete,
  ) {
    final l10n = context.l10n;
    final account = item.account;
    final (icon, title) = _itemHeading(l10n, item);
    final (statusText, statusColor) = switch (item.status) {
      PhoneDiagnosticStatus.pending => (
        l10n.diagnosticsPending,
        AppColors.textSecondary,
      ),
      PhoneDiagnosticStatus.checking => (
        l10n.diagnosticsChecking,
        AppColors.textPrimary,
      ),
      PhoneDiagnosticStatus.passed => (
        l10n.diagnosticsPassed,
        AppColors.brandGreen,
      ),
      PhoneDiagnosticStatus.warning => (
        l10n.diagnosticsWarning,
        Colors.orange.shade900,
      ),
      PhoneDiagnosticStatus.failed => (
        l10n.diagnosticsFailed,
        AppColors.dangerRed,
      ),
      PhoneDiagnosticStatus.skipped => (
        l10n.diagnosticsSkipped,
        AppColors.textSecondary,
      ),
    };
    final detail = PhoneDiagnosticLocalizer.detail(l10n, item);
    final theme = Theme.of(context).textTheme;
    final currentLine = account == null
        ? null
        : uiState.accounts[account.accId];
    final showLineAction =
        account != null &&
        (item.status == PhoneDiagnosticStatus.warning ||
            item.status == PhoneDiagnosticStatus.failed);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(icon, size: 18),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        item.isDefaultLine
                            ? l10n.diagnosticsDefaultLine(title)
                            : title,
                        style: theme.titleSmall,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      statusText,
                      style: theme.labelMedium?.copyWith(color: statusColor),
                    ),
                  ],
                ),
                if (detail.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(detail, style: theme.bodySmall),
                ],
                if (showLineAction)
                  TextButton.icon(
                    onPressed:
                        complete &&
                            _testing == null &&
                            currentLine != null &&
                            currentLine.host == account.host &&
                            currentLine.username == account.username &&
                            widget.canEditLine(uiState, currentLine)
                        ? () => widget.onEditLine(uiState, currentLine)
                        : null,
                    icon: const Icon(LucideIcons.squarePen300, size: 15),
                    label: Text(l10n.diagnosticsCheckLine),
                  ),
                if (complete &&
                    (item.kind == PhoneDiagnosticKind.speaker ||
                        item.kind == PhoneDiagnosticKind.microphone))
                  _buildAudioAction(
                    item.kind == PhoneDiagnosticKind.speaker
                        ? DiagnosticAudioTestKind.speaker
                        : DiagnosticAudioTestKind.microphone,
                    uiState,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildAudioAction(DiagnosticAudioTestKind kind, PjsipUIState uiState) {
    final l10n = context.l10n;
    final speaker = kind == DiagnosticAudioTestKind.speaker;
    final result = _audioResults[kind];
    final heard = _heard[kind];
    final feedback = switch (result) {
      DiagnosticAudioTestResult.completed => switch (heard) {
        true => l10n.diagnosticsHeard,
        false => l10n.diagnosticsNoAudioAdvice,
        null =>
          speaker
              ? l10n.diagnosticsSpeakerQuestion
              : l10n.diagnosticsMicQuestion,
      },
      DiagnosticAudioTestResult.busy => l10n.diagnosticsAudioBusy,
      DiagnosticAudioTestResult.unavailable => l10n.diagnosticsAudioUnavailable,
      DiagnosticAudioTestResult.interrupted => l10n.diagnosticsAudioInterrupted,
      DiagnosticAudioTestResult.failed => l10n.diagnosticsAudioFailed,
      null => null,
    };
    final inCall = uiState.calls.isNotEmpty || uiState.pendingDial != null;
    final available =
        uiState.isInitialized &&
        !uiState.isPhoneServiceRestarting &&
        !inCall &&
        uiState.playingRecordingId == null &&
        !uiState.isMicrophoneTesting &&
        !uiState.isSpeakerTesting &&
        _testing == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            TextButton.icon(
              onPressed: available ? () => _testAudio(kind) : null,
              icon: Icon(
                speaker ? LucideIcons.volume2300 : LucideIcons.mic300,
                size: 15,
              ),
              label: Text(
                _testing == kind
                    ? l10n.audioTesting
                    : speaker
                    ? l10n.audioTestOutput
                    : l10n.diagnosticsRecordAndPlay,
              ),
            ),
            if (inCall)
              Text(
                l10n.diagnosticsAfterCall,
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
        ),
        if (feedback != null)
          Text(
            feedback,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: heard == false ? AppColors.dangerRed : null,
            ),
          ),
        if (result == DiagnosticAudioTestResult.completed && heard == null)
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: () => setState(() => _heard[kind] = true),
                child: Text(l10n.diagnosticsHeard),
              ),
              TextButton(
                onPressed: () => setState(() => _heard[kind] = false),
                child: Text(l10n.diagnosticsNotHeard),
              ),
            ],
          ),
      ],
    );
  }
}
