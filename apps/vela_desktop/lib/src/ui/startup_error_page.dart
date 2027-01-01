import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/playback_orchestrator/index.dart';
import '../config/index.dart'
    show StartupEnvironmentSnapshot, StartupDiagnosticsSummary;

import 'appearance_tokens_ext.dart';
import 'vela_loading_indicator.dart';

/// Opaque `#0D0D0D` pre-flight screen shown while the native startup probe
/// runs. It must cover the whole window on the very first Flutter frame so the
/// DWM-transparent host never reveals the desktop behind it.
///
/// Renders pure `#0D0D0D` with no text or spinner during [revealDelay] (350 ms
/// default) to avoid cold-start flash, then fades in a concise prompt.
class StartupProbeWaitingPage extends StatefulWidget {
  const StartupProbeWaitingPage({
    super.key,
    this.revealDelay = const Duration(milliseconds: 350),
  });

  final Duration revealDelay;

  static const Color background = VelaVisualTokensFlutterX.startupMask;

  @override
  State<StartupProbeWaitingPage> createState() =>
      _StartupProbeWaitingPageState();
}

class _StartupProbeWaitingPageState extends State<StartupProbeWaitingPage> {
  static const Duration _fadeDuration = Duration(milliseconds: 180);

  Timer? _revealTimer;
  late bool _revealed = widget.revealDelay <= Duration.zero;

  @override
  void initState() {
    super.initState();
    _scheduleReveal();
  }

  @override
  void didUpdateWidget(StartupProbeWaitingPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.revealDelay != widget.revealDelay && !_revealed) {
      _revealTimer?.cancel();
      _revealTimer = null;
      if (widget.revealDelay <= Duration.zero) {
        _revealed = true;
      } else {
        _scheduleReveal();
      }
    }
  }

  void _scheduleReveal() {
    if (_revealed) return;
    _revealTimer = Timer(widget.revealDelay, () {
      if (!mounted) return;
      setState(() => _revealed = true);
    });
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    _revealTimer = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Material(
      key: const Key('startup-probe-waiting-page'),
      color: tokens.stageMaskColor,
      child: _revealed
          ? TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 0.0, end: 1.0),
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : VelaAppearanceScope.of(context)
                        .effectiveDuration(_fadeDuration),
              curve: Curves.easeOut,
              builder: (context, opacity, child) =>
                  Opacity(opacity: opacity, child: child),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    VelaLoadingIndicator(size: 20),
                    SizedBox(height: 16),
                    Text(
                      '正在准备播放环境…',
                      style: TextStyle(
                        color: tokens.textSecondaryColor,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : const SizedBox.expand(),
    );
  }
}

/// Opaque, actionable startup failure page.
///
/// Deliberately offers no "continue anyway" escape hatch: Plan B cannot run
/// without Vulkan + libmpv, so entering the shell would only produce a second,
/// more confusing failure (the media_kit `Cannot find libmpv-2.dll` mismatch).
class StartupErrorPage extends StatefulWidget {
  const StartupErrorPage({
    super.key,
    required this.controller,
    required this.snapshot,
    required this.onRetry,
  });

  final VelaPlayerController controller;
  final StartupEnvironmentSnapshot snapshot;
  final Future<void> Function() onRetry;

  static const Color background = VelaVisualTokensFlutterX.startupMask;

  @override
  State<StartupErrorPage> createState() => _StartupErrorPageState();
}

class _StartupErrorPageState extends State<StartupErrorPage> {
  bool _retrying = false;
  bool _copying = false;
  String _copyState = '';
  bool _failed = false;

  @override
  void didUpdateWidget(StartupErrorPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.snapshot != oldWidget.snapshot) {
      _copyState = '';
      _copying = false;
    }
  }

  Future<void> _retry() async {
    if (_retrying || _copying) return;
    setState(() {
      _retrying = true;
      _copyState = '';
    });
    try {
      await widget.onRetry();
    } catch (_) {
      if (mounted) {
        setState(() {
          _failed = true;
          _copyState = '检测失败，请重试或复制诊断摘要';
        });
      }
    } finally {
      if (mounted) {
        setState(() => _retrying = false);
      }
    }
  }

  Future<void> _copySummary() async {
    if (_copying || _retrying) return;
    final snapshot = widget.snapshot;
    bool current() => mounted && widget.snapshot == snapshot;
    setState(() {
      _copyState = '';
      _copying = true;
    });
    try {
      final text = await StartupDiagnosticsSummary.buildFor(snapshot);
      if (!current()) return;
      await Clipboard.setData(ClipboardData(text: text));
      if (!current()) return;
      _failed = false;
      _copyState = '已复制脱敏诊断摘要，可直接粘贴反馈';
    } catch (_) {
      if (!current()) return;
      _failed = true;
      _copyState = '复制失败，请检查剪贴板权限后重试';
    } finally {
      if (current()) setState(() => _copying = false);
    }
  }

  void _exit() {
    unawaited(widget.controller.closeWindow());
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final snapshot = widget.snapshot;
    final copy = snapshot.copy;
    return Material(
      key: const Key('startup-error-page'),
      color: tokens.stageMaskColor,
      child: Column(
        children: <Widget>[
          _StartupDragBar(controller: widget.controller),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(36, 12, 36, 28),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _header(copy.title),
                      const SizedBox(height: 10),
                      Text(
                        StartupDiagnosticsSummary.redact(snapshot.detail),
                        style: TextStyle(
                          color: tokens.textSecondaryColor,
                          fontSize: 13,
                          height: 1.5,
                        ),
                      ),
                      if (copy.hints.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 18),
                        _sectionLabel('可以这样处理'),
                        const SizedBox(height: 8),
                        for (final hint in copy.hints)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Padding(
                                  padding: EdgeInsets.only(top: 4),
                                  child: Icon(
                                    Icons.chevron_right_rounded,
                                    size: 14,
                                    color: tokens.statusFg(tokens.accentColor),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: Text(
                                    hint,
                                    style: TextStyle(
                                      color: tokens.textSecondaryColor,
                                      fontSize: 12.5,
                                      height: 1.45,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                      const SizedBox(height: 18),
                      _sectionLabel('环境信息'),
                      const SizedBox(height: 8),
                      _facts(snapshot),
                      if (_copyState.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 12),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            _copyState,
                            style: TextStyle(
                              color: _failed ? tokens.statusFg(tokens.dangerColor) : tokens.accentTextColor,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 22),
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        children: <Widget>[
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: tokens.textSecondaryColor,
                              side: BorderSide(color: tokens.hairlineBorderColor),
                            ),
                            onPressed: _copying || _retrying ? null : _copySummary,
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            label: Text(_copying ? '正在生成…' : '复制诊断摘要'),
                          ),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              backgroundColor: tokens.actionAccentColor,
                              foregroundColor: tokens.onActionAccentColor,
                            ),
                            onPressed: _retrying || _copying ? null : _retry,
                            icon: _retrying
                                ? SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: tokens.textDisabledColor,
                                    ),
                                  )
                                : const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('重新检测'),
                          ),
                          OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: tokens.textMutedColor,
                              side: BorderSide(
                                color: tokens.hairlineBorderColor,
                              ),
                            ),
                            onPressed: _exit,
                            icon: const Icon(
                              Icons.power_settings_new,
                              size: 16,
                            ),
                            label: const Text('退出'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _header(String title) {
    final tokens = VelaAppearanceScope.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: tokens.statusBg(tokens.dangerColor),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(
            Icons.warning_amber_rounded,
            size: 21,
            color: tokens.statusFg(tokens.dangerColor),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                title,
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Vela 启动预检未通过，已阻止播放内核初始化',
                style: TextStyle(color: tokens.textMutedColor, fontSize: 11.5),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sectionLabel(String text) {
    final tokens = VelaAppearanceScope.of(context);
    return Text(
      text,
      style: TextStyle(
        color: tokens.textMutedColor,
        fontSize: 11,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.4,
      ),
    );
  }

  Widget _facts(StartupEnvironmentSnapshot snapshot) {
    final tokens = VelaAppearanceScope.of(context);
    final adapters = snapshot.gpuAdapters;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: tokens.cardSurfaceColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        children: <Widget>[
          _factRow('操作系统', snapshot.os.label),
          _factRow(
            'GPU',
            adapters.isEmpty
                ? '未枚举到显示适配器'
                : adapters.map((a) => a.label).join(' | '),
          ),
          _factRow(
            'Vulkan loader',
            snapshot.vulkan.loaderFound
                ? (snapshot.vulkan.loaderApiVersion.isEmpty
                      ? '已找到 vulkan-1.dll'
                      : '已找到 vulkan-1.dll · API ${snapshot.vulkan.loaderApiVersion}')
                : '未找到 vulkan-1.dll',
          ),
          _factRow('Vulkan ICD', snapshot.vulkan.icdSummary),
          _factRow(
            'Vulkan 探测',
            '${snapshot.vulkan.resultLabel} · 物理设备 '
                '${snapshot.vulkan.physicalDeviceCount} · '
                '${snapshot.vulkan.elapsedMs} ms',
          ),
          _factRow(
            'libmpv-2.dll',
            snapshot.libmpvPresent
                ? '存在 (${StartupDiagnosticsSummary.formatBytes(snapshot.libmpvBytes)})'
                : '未找到',
          ),
        ],
      ),
    );
  }

  Widget _factRow(String label, String value) {
    final tokens = VelaAppearanceScope.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 108,
            child: Text(
              label,
              style: TextStyle(color: tokens.textMutedColor, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? 'n/a' : value,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: 11,
                fontFamily: 'Consolas',
                fontFamilyFallback: <String>[
                  'Microsoft YaHei UI',
                  'sans-serif',
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Top strip that keeps the frameless window draggable while the shell (and
/// its title bar) does not exist yet.
class _StartupDragBar extends StatelessWidget {
  const _StartupDragBar({required this.controller});

  final VelaPlayerController controller;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return SizedBox(
      key: const Key('startup-drag-strip'),
      height: 40,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => unawaited(controller.beginWindowDrag()),
        onDoubleTap: () => unawaited(controller.toggleMaximizeWindow()),
        child: Row(
          children: <Widget>[
            const SizedBox(width: 14),
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: tokens.dangerColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Vela · 启动预检',
              style: TextStyle(
                color: tokens.textMutedColor,
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
            const Spacer(),
            Text(
              '按住此处可拖动窗口',
              style: TextStyle(color: tokens.textMutedColor, fontSize: 10.5),
            ),
            const SizedBox(width: 14),
          ],
        ),
      ),
    );
  }
}
