import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show kAppVersion, DiagnosticProxyMode, IssueFeedbackHelper, StartupEnvironmentSnapshot, StartupDiagnosticsSummary, StartupEnvironmentProbe, SessionEvents;
import '../../app/playback_orchestrator/index.dart';
import '../../app/danmaku_session/search_index.dart' show danmakuStatusChanges, danmakuDiagnostics;
import '../../app/stream_play/management_index.dart' show WebViewPrewarmScheduler;
import '../../media/bangumi/index.dart';
import '../enhancement_status_capsule.dart';
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

/// Shell-less runtime diagnostics pane.
///
/// The local [ListenableBuilder] reads the controller and its log revision.
/// The enhancement block and UI FPS each listen to their own notifier.
///
/// Copy contract: the clipboard always goes through
/// [StartupDiagnosticsSummary.buildFor] (single source) and any additional
/// enhancement lines are passed through [StartupDiagnosticsSummary.redact], so
/// BYOR absolute paths, drive letters and user names never leave the app.
class DiagnosticsPane extends StatefulWidget {
  const DiagnosticsPane({
    super.key, required this.controller, required this.enhancementStatus,
    this.uiFps, this.snapshotLoader, this.webViewRuntimeProbe,
    this.onInstallWebViewRuntime, this.onOpenLink, this.embedded = false,
  });

  final VelaPlayerController controller;
  final ValueListenable<EnhancementStatus> enhancementStatus;
  final ValueListenable<double>? uiFps;
  final bool embedded;
  /// Only true confirms opening. A launcher without a receipt returns null.
  final FutureOr<bool?> Function(Uri)? onOpenLink;
  /// Test seam; production uses [StartupEnvironmentProbe].
  final Future<StartupEnvironmentSnapshot> Function()? snapshotLoader;
  final Future<({bool installed, String? version, String label, String diagnosticsLine})> Function()? webViewRuntimeProbe;
  final Future<bool> Function()? onInstallWebViewRuntime;

  @override
  State<DiagnosticsPane> createState() => _DiagnosticsPaneState();
}

class _DiagnosticsPaneState extends State<DiagnosticsPane> {
  @override
  void initState() {
    super.initState();
    _refreshSnapshot();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.setDiagnosticsVisible(true);
    });
  }

  @override
  void didUpdateWidget(DiagnosticsPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _copying = false;
      _copyMessage = null;
      _refreshSnapshot();
      scheduleMicrotask(() {
        oldWidget.controller.setDiagnosticsVisible(false);
        if (mounted) widget.controller.setDiagnosticsVisible(true);
      });
    }
  }

  @override
  void dispose() {
    final controller = widget.controller;
    scheduleMicrotask(() => controller.setDiagnosticsVisible(false));
    super.dispose();
  }

  bool _copying = false;
  bool _failed = false;
  String? _copyMessage;
  ({bool installed, String? version, String label, String diagnosticsLine})? _webViewCache;
  late Future<StartupEnvironmentSnapshot> _snapshot;
  late Future<String> _libmpvHash;
  bool _probeFailed = false;

  void _refreshSnapshot() {
    _probeFailed = false;
    final request = _snapshot = Future.sync(_loadSnapshot);
    _libmpvHash = request.then(
      StartupDiagnosticsSummary.libmpvHashFor,
      onError: (Object error) {
        if (mounted && request == _snapshot) _probeFailed = true;
        return '';
      },
    );
  }
  late final Future<({bool installed, String? version, String label, String diagnosticsLine})>
      _webViewRuntime = _loadWebViewRuntime();

  Future<({bool installed, String? version, String label, String diagnosticsLine})>
      _loadWebViewRuntime() async {
    try {
      final info = await (widget.webViewRuntimeProbe ?? WebViewPrewarmScheduler.probeRuntime)();
      if (mounted) _webViewCache = info;
      return info;
    } catch (_) {
      const fallback = (
        installed: false, version: null, label: '未安装（点击安装官方运行组件）',
        diagnosticsLine: 'WebView2 Runtime = missing [error]',
      );
      if (mounted) _webViewCache = fallback;
      return fallback;
    }
  }

  Future<void> _installWebViewRuntime() async {
    final request = _snapshot;
    bool ok;
    try {
      ok = await (widget.onInstallWebViewRuntime ?? WebViewPrewarmScheduler.openOfficialInstaller)();
    } catch (_) {
      ok = false;
    }
    if (!mounted || request != _snapshot) return;
    setState(() {
      _failed = !ok;
      _copyMessage = ok
          ? '已打开 Microsoft 官方 WebView2 下载页，安装完成后请重启应用'
          : '无法打开下载页，请访问 go.microsoft.com 获取官方运行组件';
    });
  }

  Future<StartupEnvironmentSnapshot> _loadSnapshot() {
    final loader = widget.snapshotLoader;
    if (loader != null) return loader();
    return StartupEnvironmentProbe(
      playbackCompatibility: widget.controller.settingsStore.isolateOverwolf,
    ).probe(
      runtimeConfig: widget.controller.runtimeConfig,
    );
  }

  Future<String> _buildSummaryText(
    EnhancementStatus status, {bool report = false}
  ) async {
    final request = _snapshot;
    final snapshot = await request;
    if (!mounted || request != _snapshot) return '';
    if (report) return IssueFeedbackHelper.buildRedactedIssueSummary(snapshot);
    final base = await StartupDiagnosticsSummary.buildFor(
      snapshot,
      // Redacted kind only: never a proxy host/port. A controller without a
      // managed installer still reports the effective `direct` baseline.
      enhancementProxyMode:
          widget.controller.enhancementProxyMode ?? DiagnosticProxyMode.direct,
      managedRuntimeDisplay:
          widget.controller.managedRuntimeState.value.managedRootDisplay,
    );
    if (!mounted || request != _snapshot) return '';
    final webView = _webViewCache ?? await _webViewRuntime.timeout(
      const Duration(milliseconds: 100),
      onTimeout: () => (installed: false, version: null, label: '检测中', diagnosticsLine: 'WebView2 Runtime = pending'),
    );
    if (!mounted || request != _snapshot) return '';
    final extra = StringBuffer()
      ..writeln('installer = ${widget.controller.selfUpdate.installerFailure?.summary ?? 'none'}')
      ..writeln(webView.diagnosticsLine)
      ..writeln('WebView sniff = ${WebViewPrewarmScheduler.recentDiagnostics}')
      ..writeln('display = ${widget.controller.displayDiagnostics}')
      ..writeln('thumbnail = ${widget.controller.readThumbnailDiagnostics?.call() ?? 'inactive'}')
      ..writeln('弹幕服务: ${_sidecarLabel(danmakuDiagnostics(widget.controller.sidecarLifecycle).state)}')
      ..writeln()
      ..writeln('Bangumi API = ${HttpBangumiSearchClient.requestDiagnostics}')
      ..writeln('Bangumi poster = ${RecentThumbCache.posterDiagnostics}')
      ..writeln('--- 本次运行的近期事件（相对时间）---')
      ..writeln(SessionEvents.summary)
      ..writeln('--- 增强状态（NVIDIA AI 增强 · AJI 原生加速）---')
      ..writeln('AJI = ${widget.controller.enhancementCoordinator.filterDiagnostics}')
      ..writeln('激活: ${status.activation.name}')
      ..writeln('状态: ${status.headline}')
      ..writeln('详情: ${status.detail}')
      ..writeln('请求档位: ${status.requestedPreset.displayName} · 生效档位: ${status.effectivePreset.displayName} · 槽位: S${status.isActive ? (status.resolvedSlot ?? '—') : 0}')
      ..writeln('GPU: ${status.gpuLabel} · tier=${status.gpuTier.name}')
      ..writeln('运行时来源: ${_runtimeSourceLabel(status.runtimeSource)}')
      ..writeln('运行时: ${status.runtimeRootDisplay.isEmpty ? '未绑定' : status.runtimeRootDisplay}')
      ..writeln('预检: ${status.preflight.summary}');
    for (final item in status.preflight.items) {
      extra.writeln(' - [${item.blocking ? '阻断' : '提示'}] ${item.label}: ${item.hint}');
    }
    extra
      ..writeln('底层: AJI Native CUDA + TensorRT Runtime')
      ..writeln('原生优先: backend=${EnhancementNativeFirst.backend} · native=${EnhancementNativeFirst.native} · backend_auto_fallback=${EnhancementNativeFirst.backendAutoFallback}');
    // Additional lines are redacted even though the base summary already is.
    return '$base\n${StartupDiagnosticsSummary.redact(extra.toString())}';
  }

  Future<void> _copySummary({bool report = false}) async {
    if (_copying) return;
    setState(() {
      _copying = true;
      if (_probeFailed) _refreshSnapshot();
      _copyMessage = null;
    });
    final request = _snapshot;
    var copied = false;
    bool? opened;
    try {
      final text = await _buildSummaryText(widget.enhancementStatus.value, report: report);
      if (!mounted || request != _snapshot) return;
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted || request != _snapshot) return;
      copied = true;
      if (report) {
        final uri = IssueFeedbackHelper.buildGitHubIssueUri(
          appVersion: kAppVersion, environmentSummary: text,
        );
        final open = widget.onOpenLink;
        if (open != null) {
          opened = await open(uri);
        } else {
          await widget.controller.openProjectLink(uri);
        }
      }
      if (!mounted || request != _snapshot) return;
      setState(() {
        _failed = opened == false;
        _copying = false;
        _copyMessage = !report ? '已复制诊断摘要（本机路径与用户名已隐藏）' : switch (opened) {
          true => '已复制脱敏诊断摘要，已打开反馈页',
          null => '已复制脱敏诊断摘要，已尝试打开反馈页',
          false => '已复制脱敏诊断摘要，反馈页打开失败，请重试',
        };
      });
    } catch (_) {
      if (!mounted || request != _snapshot) return;
      setState(() {
        _failed = true;
        _copying = false;
        _copyMessage = !report ? '复制失败，请重试' : copied
            ? '已复制脱敏诊断摘要，反馈页打开失败，请重试'
            : '复制诊断摘要失败，未打开反馈页，请重试';
      });
    }
  }

  String _redactedRuntimeRoot(EnhancementStatus status) {
    final raw = status.runtimeRootDisplay.trim();
    if (raw.isEmpty) return '未绑定';
    return StartupDiagnosticsSummary.redact(raw);
  }

  String _sidecarLabel(SidecarLifecycleState? state) => switch (state) {
    SidecarLifecycleState.idle => '未启动',
    SidecarLifecycleState.starting => '启动中',
    SidecarLifecycleState.running => '运行中',
    SidecarLifecycleState.stopped => '已停止',
    SidecarLifecycleState.external => '外部服务',
    null => '未配置',
  };

  String _runtimeSourceLabel(EnhancementRuntimeSource source) {
    return switch (source) {
      EnhancementRuntimeSource.managed => '官方内置组件',
      EnhancementRuntimeSource.byor => '本地自备目录',
      EnhancementRuntimeSource.none => '未配置',
    };
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final manifest = EnhancementManifest.official;
    return ControlCenterPanelBody(
      key: const ValueKey<String>('control-center-diagnostics-pane'),
      embedded: widget.embedded,
      children: <Widget>[
        const ControlCenterSectionTitle(title: '运行诊断摘要'),
        _buildSummaryCard(context),
        const SizedBox(height: 28),
        ListenableBuilder(
          listenable: Listenable.merge([
            ctrl,
            ctrl.logsRevisionListenable,
          ]),
          builder: (context, _) {
            final telemetry = ctrl.telemetry;
            final logs = ctrl.recentLogs;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const ControlCenterSectionTitle(title: '实时遥测'),
                ControlCenterGroupedCard(
                  rowPadding: const EdgeInsets.all(16),
                  children: <Widget>[
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (widget.uiFps != null)
                          ValueListenableBuilder<double>(
                            valueListenable: widget.uiFps!,
                            builder: (context, fps, _) => ControlCenterKeyValue(
                              label: 'UI 叠加层 FPS', value: '${fps.toStringAsFixed(1)} Hz', monospace: true,
                            ),
                          )
                        else
                          const ControlCenterKeyValue(label: 'UI 叠加层 FPS', value: 'n/a', monospace: true),
                        ControlCenterKeyValue(label: '渲染窗口句柄', value: '${ctrl.nativeWid ?? 'n/a'}', monospace: true),
                        ControlCenterKeyValue(label: '活动槽位', value: 'S${ctrl.activeSlot} · ${ctrl.activeSlotSpec.name}', monospace: true),
                        ControlCenterKeyValue(label: '热切耗时', value: ctrl.lastSwitchMs == null ? 'n/a' : '${ctrl.lastSwitchMs} ms', monospace: true),
                        ControlCenterKeyValue(
                          label: '滤镜状态',
                          value: ctrl.qualityEngine.isFilterFailed ? 'FAILED（待重建）' : (ctrl.qualityEngine.isFilterAttached ? 'Attached' : 'Detached'),
                          highlight: ctrl.qualityEngine.isFilterFailed, monospace: true,
                        ),
                        ControlCenterKeyValue(
                          label: 'libmpv-2.dll',
                          value: ctrl.runtimeConfig.resolveLibmpvPath() == null ? '未找到（请执行 inject_runtime.ps1）' : '存在',
                          highlight: ctrl.runtimeConfig.resolveLibmpvPath() == null,
                        ),
                        ControlCenterKeyValue(label: '进度条缩略图', value: ctrl.readThumbnailDiagnostics?.call() ?? '未启用'),
                        ValueListenableBuilder(
                          valueListenable: ctrl.selfUpdate.installerFailureListenable,
                          builder: (_, failure, _) => failure == null
                              ? const SizedBox.shrink()
                              : ControlCenterKeyValue(label: '安装异常', value: StartupDiagnosticsSummary.redact(failure.summary), highlight: true),
                        ),
                        ControlCenterKeyValue(label: '数据目录', value: ctrl.dataDirDisplay),
                      ],
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        ControlCenterKeyValue(label: 'vo / current', value: '${telemetry.vo} / ${telemetry.currentVo}', monospace: true),
                        ControlCenterKeyValue(label: 'gpu-api', value: telemetry.gpuApi, monospace: true),
                        ControlCenterKeyValue(label: 'hwdec', value: '${telemetry.hwdec} / ${telemetry.hwdecCurrent}', monospace: true),
                        ControlCenterKeyValue(label: 'video-sync', value: '${telemetry.videoSync} / interp ${telemetry.interpolation}', monospace: true),
                        ControlCenterKeyValue(label: 'estimated-vf-fps', value: telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a', monospace: true),
                        ControlCenterKeyValue(
                          label: '掉帧 render/dec', value: '${telemetry.frameDropCount} / ${telemetry.decoderFrameDropCount}',
                          highlight: telemetry.frameDropCount > 5, monospace: true,
                        ),
                        ControlCenterKeyValue(
                          label: '输出分辨率', value: telemetry.outputWidth > 0 ? '${telemetry.outputWidth}x${telemetry.outputHeight}' : 'n/a', monospace: true,
                        ),
                        const ControlCenterKeyValue(label: '弹幕渲染', value: 'Flutter 叠加层'),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 28),
                const ControlCenterSectionTitle(title: '日志尾部'),
                ControlCenterCard(
                  child: logs.isEmpty
                      ? Text(
                          '(暂无 warn/error 日志)',
                          style: controlCenterTextTheme(context).bodySmall,
                        )
                      : Column(
                          key: const ValueKey<String>('diagnostics-log-tail'),
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            for (final entry in logs.length > 8
                                ? logs.sublist(logs.length - 8)
                                : logs)
                              Text(
                                StartupDiagnosticsSummary.redact(
                                  '[${entry.level.name}] ${entry.prefix}: ${entry.message}',
                                ),
                                style: TextStyle(
                                  color: VelaAppearanceScope.of(context).statusFg(kControlCenterWarning),
                                  fontSize: 12,
                                  height: 1.5,
                                ),
                              ),
                          ],
                        ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 28),
        ValueListenableBuilder<EnhancementStatus>(
          valueListenable: widget.enhancementStatus,
          builder: (context, status, _) {
            final accent = VelaAppearanceScope.of(context).statusFg(enhancementActivationColor(status.activation));
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const ControlCenterSectionTitle(
                  title: 'NVIDIA AI 增强',
                ),
                ControlCenterGroupedCard(
                  rowPadding: const EdgeInsets.all(16),
                  children: <Widget>[
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Icon(
                              enhancementActivationIcon(status.activation),
                              size: 14,
                              color: accent,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                status.headline,
                                key: const ValueKey<String>(
                                  'diagnostics-enhancement-headline',
                                ),
                                style: TextStyle(
                                  color: accent,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ControlCenterKeyValue(
                          label: '底层字段',
                          value: 'AJI Native CUDA + TensorRT Runtime',
                        ),
                        ControlCenterKeyValue(
                          label: '请求 / 生效',
                          value:
                              '${status.requestedPreset.displayName} → ${status.effectivePreset.displayName}',
                        ),
                        ControlCenterKeyValue(
                          label: 'GPU 分级',
                          value: '${status.gpuLabel} · ${status.gpuTier.name}',
                        ),
                        ControlCenterKeyValue(
                          label: '运行时来源',
                          value: _runtimeSourceLabel(status.runtimeSource),
                        ),
                        ControlCenterKeyValue(
                          label: '运行时',
                          value: _redactedRuntimeRoot(status),
                          monospace: true,
                        ),
                        ControlCenterKeyValue(
                          label: '预检',
                          value: status.preflight.summary,
                          highlight: !status.preflight.ready,
                        ),
                        if (status.isBypassed)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              EnhancementStatus.sourceOutOfRangeMessage,
                              key: const ValueKey<String>(
                                'diagnostics-bypass-message',
                              ),
                              style: TextStyle(
                                color: VelaAppearanceScope.of(context).statusFg(kControlCenterWarning),
                                fontSize: 12,
                                height: 1.5,
                              ),
                            ),
                          ),
                      ],
                    ),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        ControlCenterKeyValue(
                          label: '官方清单',
                          value: 'AnimeJaNai ${manifest.upstreamVersion}',
                        ),
                        ControlCenterKeyValue(
                          label: '组件摘要',
                          value: StartupDiagnosticsSummary.formatManifestSummary(
                            manifest,
                          ),
                        ),
                        const ControlCenterKeyValue(
                          label: '加速引擎',
                          value: 'TensorRT 原生加速（禁用自动回退）',
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  Stream<SidecarLifecycleState>? get _sidecarChanges =>
      danmakuStatusChanges(widget.controller.danmakuPipeline);

  Widget _buildSummaryCard(BuildContext context) => ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              FutureBuilder<String>(
                future: _libmpvHash,
                builder: (context, snapshot) {
                  final hash = snapshot.data ?? '';
                  return ControlCenterKeyValue(
                    label: 'libmpv SHA-256',
                    value: snapshot.connectionState != ConnectionState.done
                        ? '正在计算…'
                        : hash.isEmpty ? '不可用' : hash,
                    monospace: true,
                  );
                },
              ),
              StreamBuilder<SidecarLifecycleState>(
                stream: _sidecarChanges,
                builder: (context, _) {
                  final service = danmakuDiagnostics(widget.controller.sidecarLifecycle);
                  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ControlCenterKeyValue(
                      key: const ValueKey('diagnostics-sidecar-state'),
                      label: '弹幕服务',
                      value: _sidecarLabel(service.state),
                    ),
                    if (service.usingFallbackPort)
                      Text('弹幕服务已自动切换备用端口${service.activePort == null ? '' : '（${service.activePort}）'}'),
                    if (service.unhardenedSidecarDetected)
                      const Text('当前外部弹幕服务未应用安全加固，建议更新内置服务'),
                  ]);
                },
              ),
              FutureBuilder<({bool installed, String? version, String label, String diagnosticsLine})>(
                future: _webViewRuntime,
                builder: (context, snapshot) {
                  final info = snapshot.data;
                  final missing = info != null && !info.installed;
                  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ControlCenterKeyValue(
                      key: const ValueKey('diagnostics-webview2-status'),
                      label: 'WebView2 运行时',
                      value: info == null ? '正在检测…' : info.label,
                      highlight: missing,
                    ),
                    if (missing)
                      Padding(
                        padding: const EdgeInsets.only(top: 6, bottom: 2),
                        child: ControlCenterActionButton(
                          buttonKey: const ValueKey('diagnostics-install-webview2'),
                          variant: ControlCenterActionVariant.secondary,
                          icon: Icons.download_rounded,
                          label: '安装官方 WebView2 组件',
                          onPressed: () => unawaited(_installWebViewRuntime()),
                        ),
                      ),
                  ]);
                },
              ),
              const SizedBox(height: 10),
              Wrap(spacing: 8, runSpacing: 8, children: [
                ControlCenterActionButton(
                  buttonKey: const ValueKey<String>('diagnostics-copy-summary'),
                  variant: ControlCenterActionVariant.primary,
                  icon: Icons.content_copy_rounded,
                  label: _copying ? '正在生成…' : '一键复制脱敏摘要',
                  onPressed: _copying ? null : () => unawaited(_copySummary()),
                ),
                ControlCenterActionButton(
                  buttonKey: const ValueKey('diagnostics-report-issue'),
                  variant: ControlCenterActionVariant.secondary,
                  label: '反馈问题',
                  onPressed: _copying ? null : () => unawaited(_copySummary(report: true)),
                ),
              ]),
              if (_copyMessage != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _copyMessage!,
                      key: const ValueKey<String>('diagnostics-copy-status'),
                      style: controlCenterTextTheme(context).bodySmall!.copyWith(
                        color: _failed
                            ? VelaAppearanceScope.of(context).statusFg(kControlCenterDanger)
                            : VelaAppearanceScope.of(context).accentTextColor,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
}
