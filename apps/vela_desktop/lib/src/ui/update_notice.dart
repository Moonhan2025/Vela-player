import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../config/index.dart' show kAppVersion;
import '../app/playback_orchestrator/index.dart';
import '../update/index.dart' show VelaReleaseInfo, isLaunchableReleaseUrl;
import 'appearance_tokens_ext.dart';
import 'control_center/control_center_widgets.dart';
import 'control_center/download_route_picker.dart';
import 'control_center/update_progress_status.dart';
import 'vela_micro_widgets.dart';
import 'workspace/workspace_transition.dart';

String _versionTag(String tag) => tag.startsWith('v') ? tag : 'v$tag';

/// Opens [url] in the system browser.
///
/// The URL must already be a validated GitHub release page of this repository;
/// it is passed as a single argv element and never concatenated into a shell
/// string. Returns `false` when the URL is rejected or the launch fails.
Future<bool> openTrustedReleaseUrl(String url) async {
  if (!isLaunchableReleaseUrl(url)) return false;
  try {
    if (Platform.isWindows) {
      await Process.start('cmd', <String>[
        '/c',
        'start',
        '',
        url,
      ], runInShell: false);
    } else if (Platform.isMacOS) {
      await Process.start('open', <String>[url], runInShell: false);
    } else if (Platform.isLinux) {
      await Process.start('xdg-open', <String>[url], runInShell: false);
    } else {
      return false;
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Tiny pill shown in the title bar action cluster once a newer release is
/// known. It never animates by itself, so it costs nothing while idle.
class UpdateNoticeBadge extends StatelessWidget {
  const UpdateNoticeBadge({
    super.key,
    required this.release,
    required this.onTap,
  });

  final VelaReleaseInfo release;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).focusRingColor;
    return VelaTooltip(
      message: '发现新版本 ${_versionTag(release.tagName)}',
      preferBelow: true,
      waitDuration: const Duration(milliseconds: 400),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                Icon(
                  Icons.system_update_alt_rounded,
                  size: 15,
                  color: accent,
                ),
                Positioned(
                  top: 9,
                  right: 9,
                  child: Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      color: accent,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the control center or the release page from a new version notice.
Future<void> showUpdateNoticeDialog(
  BuildContext context,
  VelaReleaseInfo release, {
  VoidCallback? onOpenInAppUpdate,
}) {
  if (ModalRoute.of(context)?.isCurrent == false) return Future<void>.value();
  final tokens = VelaAppearanceScope.of(context);
  return showControlCenterDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      return AlertDialog(
        scrollable: true,
        backgroundColor: tokens.surfaceColor,
        shape: RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.dialogRadius,
          side: BorderSide(color: tokens.hairlineBorderColor),
        ),
        title: Text(
          '发现新版本',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: VelaTypographyTokens.title,
            fontWeight: FontWeight.w600,
          ),
        ),
        contentTextStyle: TextStyle(
          fontSize: VelaTypographyTokens.body,
          color: tokens.textSecondaryColor,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('当前版本：${_versionTag(kAppVersion)}'),
            const SizedBox(height: 4),
            Text('最新版本：${_versionTag(release.tagName)}'),
            const SizedBox(height: 12),
            const Text(
              '可在控制中心「更新与诊断」下载并更新，也可前往 GitHub 发布页手动获取安装包。',
            ),
          ],
        ),
        actions: <Widget>[
          ControlCenterActionButton(
            variant: ControlCenterActionVariant.text,
            onPressed: () => Navigator.pop(dialogContext),
            label: '稍后',
          ),
          ControlCenterActionButton(
            variant: onOpenInAppUpdate == null
                ? ControlCenterActionVariant.primary
                : ControlCenterActionVariant.secondary,
            label: '前往发布页',
            onPressed: () async {
              if (ModalRoute.of(dialogContext)?.isCurrent != true) return;
              Navigator.pop(dialogContext);
              final opened = await openTrustedReleaseUrl(release.htmlUrl);
              if (!opened && context.mounted) {
                ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                  const SnackBar(content: Text('无法打开浏览器，请手动访问 Release 页面。')),
                );
              }
            },
          ),
          if (onOpenInAppUpdate != null)
            ControlCenterActionButton(
              variant: ControlCenterActionVariant.primary,
              label: '应用内更新',
              onPressed: () {
                if (ModalRoute.of(dialogContext)?.isCurrent != true) return;
                Navigator.pop(dialogContext);
                onOpenInAppUpdate();
              },
            ),
        ],
      );
    },
  );
}

/// A checkout build may otherwise be mistaken for a portable installation.
final bool isWorkspaceBuild = Platform.resolvedExecutable.replaceAll('\\', '/')
    .toLowerCase().contains('/vela_desktop/build/');

class PreviewUpdateRequest extends Notification {
  const PreviewUpdateRequest();
}

/// Lives above all workspace tabs. Only this instance schedules a check.
class WorkspaceUpdateNotice extends StatefulWidget {
  const WorkspaceUpdateNotice({super.key, required this.controller,
    required this.obscured, required this.preview, this.autoCheck,
    required this.dismissPreview, required this.onSettings});

  final VelaPlayerController controller;
  final bool? autoCheck;
  final bool obscured;
  final bool preview;
  final VoidCallback dismissPreview;
  final VoidCallback onSettings;

  @override
  State<WorkspaceUpdateNotice> createState() => _WorkspaceUpdateNoticeState();
}

class _WorkspaceUpdateNoticeState extends State<WorkspaceUpdateNotice> {
  Timer? _timer;
  bool _offered = false;
  bool _started = false;
  bool _collapsed = false;
  bool _interrupted = false;
  VelaReleaseInfo? _release;

  bool get _occupied => widget.controller.mediaVisible ||
      widget.controller.openingMediaNotifier.value.isOpening ||
      widget.controller.windowState.isFullscreen;

  @override
  void initState() {
    super.initState();
    if (widget.autoCheck ?? (Platform.isWindows &&
        !Platform.environment.containsKey('FLUTTER_TEST') && !isWorkspaceBuild)) {
      _timer = Timer(const Duration(seconds: 6), _check);
    }
  }

  Future<void> _check() async {
    final update = widget.controller.selfUpdate;
    if (update.progress.value.phase != UpdatePhase.idle) return;
    await update.check();
    if (!mounted || update.progress.value.phase != UpdatePhase.available) return;
    setState(() {
      _release = update.release;
      _offered = true;
    });
  }

  Future<void> _start() async {
    if (_occupied || isWorkspaceBuild) return;
    final controller = widget.controller;
    final updater = controller.selfUpdate;
    if (!identical(_release, updater.release)) return;
    _interrupted = false;
    void observe() {
      if (!mounted || _occupied) _interrupted = true;
    }
    controller.addListener(observe);
    controller.openingMediaNotifier.addListener(observe);
    setState(() => _started = true);
    try {
      await updater.updateNow(mayRestart: () => mounted && !_interrupted &&
          !_occupied && !widget.obscured && ModalRoute.of(context)?.isCurrent != false);
    } finally {
      controller.removeListener(observe);
      controller.openingMediaNotifier.removeListener(observe);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.obscured || _occupied) return const SizedBox.shrink();
    if (widget.preview) return UpdatePreview(onDismiss: widget.dismissPreview);
    if (!_offered || _release == null) return const SizedBox.shrink();
    final update = widget.controller.selfUpdate;
    return ValueListenableBuilder<UpdateProgressSnapshot>(
      valueListenable: update.progress,
      builder: (context, state, _) {
        final release = _release!;
        if (!identical(update.release, release) ||
            state.origin != UpdatePackageOrigin.remoteRelease ||
            state.targetVersion != release.tagName ||
            (!_started && state.phase != UpdatePhase.available)) {
          return const SizedBox.shrink();
        }
        final failed = state.phase == UpdatePhase.failed;
        final downloading = state.phase == UpdatePhase.downloading ||
            state.phase == UpdatePhase.verifying || state.phase == UpdatePhase.staging;
        if (_collapsed && downloading) return const SizedBox.shrink();
        // If the download ends during the collapse animation, mount the
        // terminal state with a fresh entrance instead of leaving it hidden.
        return _UpdateCard(
          key: ValueKey(_collapsed),
          state: state, summary: release.summary,
          onDetails: () => unawaited(openTrustedReleaseUrl(release.htmlUrl)),
          onDismiss: () => setState(() {
            if (downloading) {
              _collapsed = true;
            } else {
              _offered = false;
            }
          }),
          onPrimary: failed ? widget.onSettings : () {
            _collapsed = false;
            unawaited(_start());
          },
          onPause: state.downloadStep != null && update.canPause ? update.pause : null,
          onResume: () {
            if (!identical(update.release, release) || _occupied || widget.obscured) return;
            _collapsed = false;
            unawaited(update.resume());
          },
          onCancel: update.cancel,
        );
      },
    );
  }
}

/// The preview has no controller, URL, clock, filesystem or install callback.
class UpdatePreview extends StatefulWidget {
  const UpdatePreview({super.key, required this.onDismiss});
  final VoidCallback onDismiss;

  @override
  State<UpdatePreview> createState() => _UpdatePreviewState();
}

class _UpdatePreviewState extends State<UpdatePreview> {
  int _step = 0;
  bool _details = false;
  @override
  Widget build(BuildContext context) => _UpdateCard(
    preview: true,
    state: UpdateProgressSnapshot(
      phase: const [UpdatePhase.available, UpdatePhase.downloading,
          UpdatePhase.readyToApply][_step],
      targetVersion: 'v1.0.1', receivedBytes: 28560000, totalBytes: 42000000,
    ),
    summary: _details ? '此处仅演示更新流程，无需联网，不会安装或重启。' :
        '影院画面切换更流畅，选集列表更简洁。',
    onDetails: () => setState(() => _details = !_details),
    onDismiss: widget.onDismiss,
    onCancel: () => setState(() => _step = 0),
    onPrimary: () {
      if (_step == 2) {
        widget.onDismiss();
      } else {
        setState(() => _step++);
      }
    },
  );
}

class _UpdateCard extends StatefulWidget {
  const _UpdateCard({super.key, required this.state, required this.summary,
    required this.onDismiss, required this.onPrimary, required this.onCancel,
    this.onDetails, this.onPause, this.onResume, this.preview = false});
  final UpdateProgressSnapshot state;
  final String summary;
  final VoidCallback onDismiss;
  final VoidCallback onPrimary;
  final VoidCallback onCancel;
  final VoidCallback? onDetails;
  final VoidCallback? onPause;
  final VoidCallback? onResume;
  final bool preview;

  @override
  State<_UpdateCard> createState() => _UpdateCardState();
}

class _UpdateCardState extends State<_UpdateCard> {
  VoidCallback? _pendingDismiss;

  void _dismiss() {
    if (_pendingDismiss != null) return;
    // Preserve the requested operation (collapse vs dismiss) even when the
    // download finishes before the last frame of the exit.
    setState(() => _pendingDismiss = widget.onDismiss);
  }

  @override
  Widget build(BuildContext context) {
    final closing = _pendingDismiss != null;
    final tokens = VelaAppearanceScope.of(context);
    final reduced = tokens.reduceMotion || MediaQuery.disableAnimationsOf(context);
    // One task surface. Never cross-fade stale speed or transfer buttons
    // over verification, staging or a newly paused task.
    final surfacePhase = switch (widget.state.phase) {
      UpdatePhase.paused || UpdatePhase.verifying || UpdatePhase.staging =>
        UpdatePhase.downloading,
      final phase => phase,
    };
    final content = WorkspaceTransition(
      identity: surfacePhase,
      index: surfacePhase.index,
      distance: 0,
      durationMs: 160,
      expand: false,
      sizeToIncoming: true,
      child: _buildContent(tokens, reduced),
    );
    final surface = Material(
      color: tokens.surfaceColor.withAlpha(255),
      elevation: 12,
      shadowColor: tokens.shadowTintColor,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      child: AnimatedSize(
        duration: Duration(milliseconds: reduced ? 0 : 200),
        alignment: Alignment.bottomCenter,
        curve: Curves.easeOutCubic,
        child: content,
      ),
    );
    final slide = TweenAnimationBuilder<double>(
      duration: Duration(milliseconds: reduced ? 80 : closing ? 220 : 320),
      curve: closing ? Curves.easeInCubic : Curves.easeOutCubic,
      tween: Tween(begin: 0, end: closing ? 0 : 1),
      onEnd: _pendingDismiss,
      builder: (_, t, child) => FractionalTranslation(
        translation: Offset(reduced ? 0 : 1 - t, 0),
        child: Opacity(opacity: t, child: child),
      ),
      child: Padding(padding: const EdgeInsets.all(24), child: surface),
    );
    return Align(
      alignment: Alignment.bottomRight,
      child: ExcludeFocus(
        excluding: closing,
        child: ExcludeSemantics(
          excluding: closing,
          child: IgnorePointer(ignoring: closing, child: slide),
        ),
      ),
    );
  }

  Widget _buildContent(VelaVisualTokens tokens, bool reduced) {
    final state = widget.state;
    final summary = widget.summary;
    final preview = widget.preview;
    final phase = state.phase;
    final available = phase == UpdatePhase.available;
    final ready = phase == UpdatePhase.readyToApply;
    final failed = phase == UpdatePhase.failed;
    final applying = phase == UpdatePhase.applying;
    final paused = phase == UpdatePhase.paused;
    final busy = !available && !ready && !failed && !paused;
    final transferring = phase == UpdatePhase.downloading &&
        (state.downloadStep == null || state.downloadStep == UpdateDownloadStep.transfer);
    final total = state.totalBytes ?? 0;
    final ratio = total <= 0 ? null : (state.receivedBytes / total).clamp(0.0, 1.0);
    final (heading, icon) = switch (phase) {
      UpdatePhase.available => ('发现新版本', Icons.system_update_alt_rounded),
      UpdatePhase.downloading => (updateDownloadLabel(state.downloadStep), Icons.downloading_rounded),
      UpdatePhase.paused => ('下载已暂停', Icons.pause_circle_outline),
      UpdatePhase.verifying => ('正在校验更新', Icons.verified_outlined),
      UpdatePhase.staging => ('正在准备更新', Icons.inventory_2_outlined),
      UpdatePhase.readyToApply => ('更新已准备就绪', Icons.check_circle_outline),
      UpdatePhase.applying => ('正在重启并安装', Icons.restart_alt_rounded),
      _ => (state.errorCode == 'cancelled' ? '更新已取消' : '更新未完成', Icons.info_outline),
    };
    final accent = tokens.accentColor;
    final small = TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.label, height: 1.5);
    return SizedBox(width: 360, child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(18, 12, 14, 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(icon, color: accent, size: 20), const SizedBox(width: 9),
          Expanded(child: Text(heading, style: TextStyle(
              fontSize: VelaTypographyTokens.title, color: tokens.textPrimaryColor, fontWeight: FontWeight.w700))),
          if (preview) Text('样式预览', style: small.copyWith(color: tokens.focusRingColor)),
          if (!applying) IconButton(onPressed: _dismiss,
              tooltip: busy ? '收起' : '关闭', icon: Icon(Icons.close, size: 17, color: tokens.textSecondaryColor)),
        ]),
        Text('Vela  ${state.targetVersion ?? ''}', style: TextStyle(
            color: tokens.textPrimaryColor, fontSize: VelaTypographyTokens.body, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        if (available && summary.isNotEmpty)
          Text(summary, maxLines: 2, overflow: TextOverflow.ellipsis, style: small),
        if (available || ready)
          Text(ready ? '安装完成后将自动重启 Vela。' : '更新完成后将自动重启 Vela。播放期间会暂缓安装。', style: small),
        if (failed) Text(state.errorMessage ?? '请在更新与诊断中重试。', maxLines: 3, style: small),
        if (paused) Text(formatTransferBytes(state.receivedBytes), style: small),
        if (busy) ...[
          const SizedBox(height: 8),
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: ratio ?? 0),
            duration: Duration(milliseconds: reduced ? 0 : 160),
            curve: Curves.easeOutCubic,
            builder: (_, progress, _) => LinearProgressIndicator(
              value: transferring && ratio != null ? progress : null,
              color: accent, backgroundColor: tokens.controlHoverFillColor, minHeight: 4,
              borderRadius: BorderRadius.circular(2))),
          if (transferring) ...[
            if (state.bytesPerSecond case final rate?)
              Text(formatTransferRate(rate), style: small),
            const SizedBox(height: 6),
            Row(children: [
              Expanded(child: Text(formatDownloadProgress(
                receivedBytes: state.receivedBytes, totalBytes: state.totalBytes,
              ), style: small)),
              if (ratio != null) Text('${(ratio * 100).round()}%', style: small),
            ]),
            if (state.route case final route? when route.index >= 0) ...[
              const SizedBox(height: 6),
              DownloadRoutePicker(notice: route),
            ],
          ],
        ],
        if (!applying) ...[
          const SizedBox(height: 14),
          Align(alignment: Alignment.centerRight, child: Wrap(
            alignment: WrapAlignment.end, spacing: 6, runSpacing: 6, children: [
              if (available && widget.onDetails != null)
                TextButton(onPressed: widget.onDetails, child: Text('查看更新内容', style: small.copyWith(color: tokens.focusRingColor))),
              if (widget.onPause != null)
                TextButton(onPressed: widget.onPause, child: Text('暂停下载', style: small)),
              if (phase != UpdatePhase.staging)
                TextButton(onPressed: busy || paused ? widget.onCancel : _dismiss,
                  child: Text(busy || paused ? '取消下载' : '稍后', style: small)),
              if (!busy || preview)
                FilledButton(style: FilledButton.styleFrom(backgroundColor: tokens.actionAccentColor,
                    foregroundColor: tokens.onActionAccentColor),
                  onPressed: paused ? widget.onResume : widget.onPrimary,
                  child: Text(paused ? '继续下载' : ready ? '重启并安装' :
                      failed ? '更新与诊断' : busy ? '下一步' : '立即更新')),
              if (busy && !preview)
                TextButton(onPressed: _dismiss, child: Text('收起', style: small)),
            ],
          )),
        ],
      ]),
    ));
  }
}
