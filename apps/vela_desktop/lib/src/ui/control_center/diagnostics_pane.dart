import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/app_version.dart';
import '../../app/vela_player_controller.dart';
import '../../quality/windows_proxy_resolver.dart';
import '../../startup/startup_env_probe.dart';
import '../enhancement_status_capsule.dart';
import '../vela_brand_mark.dart';
import 'control_center_widgets.dart';

/// Shell-less diagnostics & about pane.
///
/// Anti-rebuild contract: live telemetry reads through a local
/// [ListenableBuilder] on the controller; the enhancement block listens only to
/// the injected `ValueListenable<EnhancementStatus>`; UI FPS listens only to its
/// own notifier. Nothing here lives inside the Plan B stage or danmaku painter.
///
/// Copy contract: the clipboard always goes through
/// [StartupDiagnosticsSummary.buildFor] (single source) and any additional
/// enhancement lines are passed through [StartupDiagnosticsSummary.redact], so
/// BYOR absolute paths, drive letters and user names never leave the app.
class DiagnosticsPane extends StatefulWidget {
  const DiagnosticsPane({
    super.key,
    required this.controller,
    required this.enhancementStatus,
    this.uiFps,
    this.snapshotLoader,
  });

  final VelaPlayerController controller;
  final ValueListenable<EnhancementStatus> enhancementStatus;
  final ValueListenable<double>? uiFps;

  /// Test seam; production uses [StartupEnvironmentProbe] with the controller's
  /// runtime config.
  final Future<StartupEnvironmentSnapshot> Function()? snapshotLoader;

  @override
  State<DiagnosticsPane> createState() => _DiagnosticsPaneState();
}

class _DiagnosticsPaneState extends State<DiagnosticsPane> {
  bool _copying = false;
  String? _copyMessage;
  late final Future<StartupEnvironmentSnapshot> _snapshot = _loadSnapshot();
  late final Future<String> _libmpvHash =
      _snapshot.then(StartupDiagnosticsSummary.libmpvHashFor);

  Future<StartupEnvironmentSnapshot> _loadSnapshot() {
    final loader = widget.snapshotLoader;
    if (loader != null) return loader();
    return const StartupEnvironmentProbe().probe(
      runtimeConfig: widget.controller.runtimeConfig,
    );
  }

  Future<String> _buildSummaryText(EnhancementStatus status) async {
    final snapshot = await _snapshot;
    final base = await StartupDiagnosticsSummary.buildFor(
      snapshot,
      // Redacted kind only: never a proxy host/port. A controller without a
      // managed installer still reports the effective `direct` baseline.
      enhancementProxyMode:
          widget.controller.enhancementProxyMode ?? DiagnosticProxyMode.direct,
      managedRuntimeDisplay:
          widget.controller.managedRuntimeState.value.managedRootDisplay,
    );
    final extra = StringBuffer()
      ..writeln()
      ..writeln('--- 增强状态（NVIDIA AI 增强 · AJI 原生加速）---')
      ..writeln('激活: ${status.activation.name}')
      ..writeln('状态: ${status.headline}')
      ..writeln('详情: ${status.detail}')
      ..writeln(
        '请求档位: ${status.requestedPreset.displayName} · '
        '生效档位: ${status.effectivePreset.displayName} · '
        '槽位: S${status.isActive ? (status.resolvedSlot ?? '—') : 0}',
      )
      ..writeln('GPU: ${status.gpuLabel} · tier=${status.gpuTier.name}')
      ..writeln('运行时来源: ${_runtimeSourceLabel(status.runtimeSource)}')
      ..writeln(
        '运行时: ${status.runtimeRootDisplay.isEmpty ? '未绑定' : status.runtimeRootDisplay}',
      )
      ..writeln('预检: ${status.preflight.summary}');
    for (final item in status.preflight.items) {
      extra.writeln(
        ' - [${item.blocking ? '阻断' : '提示'}] ${item.label}: ${item.hint}',
      );
    }
    extra
      ..writeln('底层: AJI Native CUDA + TensorRT Runtime')
      ..writeln(
        '原生优先: backend=${EnhancementNativeFirst.backend} · '
        'native=${EnhancementNativeFirst.native} · '
        'backend_auto_fallback=${EnhancementNativeFirst.backendAutoFallback}',
      )
      ..writeln(
        '官方清单: AnimeJaNai ${EnhancementManifest.upstreamVersion} · '
        '${EnhancementManifest.official.components.length} 组件 · '
        '摘要 ${EnhancementManifest.official.components.where((c) => c.isVerified).length}'
        '/${EnhancementManifest.official.components.length} verified',
      );
    // Additional lines are redacted even though the base summary already is.
    return '$base\n${StartupDiagnosticsSummary.redact(extra.toString())}';
  }

  Future<void> _copySummary() async {
    if (_copying) return;
    setState(() {
      _copying = true;
      _copyMessage = null;
    });
    try {
      final text = await _buildSummaryText(widget.enhancementStatus.value);
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      setState(() {
        _copying = false;
        _copyMessage = '已复制脱敏诊断摘要（盘符路径 / 用户名 / BYOR 绝对路径已剥离）';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _copying = false;
        _copyMessage = '复制失败：$error';
      });
    }
  }

  String _redactedRuntimeRoot(EnhancementStatus status) {
    final raw = status.runtimeRootDisplay.trim();
    if (raw.isEmpty) return '未绑定';
    return StartupDiagnosticsSummary.redact(raw);
  }

  String _runtimeSourceLabel(EnhancementRuntimeSource source) {
    return switch (source) {
      EnhancementRuntimeSource.managed => '受管运行时',
      EnhancementRuntimeSource.byor => 'BYOR',
      EnhancementRuntimeSource.none => '未配置',
    };
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final manifest = EnhancementManifest.official;
    return ControlCenterPanelBody(
      key: const ValueKey<String>('control-center-diagnostics-pane'),
      children: <Widget>[
        const ControlCenterPaneHeader(
          icon: Icons.analytics_outlined,
          title: '诊断与关于',
          subtitle: 'Plan B Vulkan 遥测、增强运行时状态与脱敏启动摘要；'
              '复制内容始终经过 StartupDiagnosticsSummary 单源脱敏。',
          iconColor: kControlCenterBlue,
        ),
        const SizedBox(height: 12),
        const ControlCenterCard(
          child: Row(
            children: <Widget>[
              VelaBrandMark(size: 40, showAmbientGlow: true),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Vela · 片源无关 × 弹幕永存 × 画质越级',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    SizedBox(height: 3),
                    Text(
                      '版本 $kAppVersion · 渠道 $kAppReleaseChannel · MIT License',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        ListenableBuilder(
          listenable: ctrl,
          builder: (context, _) {
            final telemetry = ctrl.telemetry;
            final logs = ctrl.recentLogs;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const ControlCenterSectionTitle(title: '实时遥测'),
                ControlCenterCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      if (widget.uiFps != null)
                        ValueListenableBuilder<double>(
                          valueListenable: widget.uiFps!,
                          builder: (context, fps, _) => ControlCenterKeyValue(
                            label: 'UI 叠加层 FPS',
                            value: '${fps.toStringAsFixed(1)} Hz',
                            monospace: true,
                          ),
                        )
                      else
                        const ControlCenterKeyValue(
                          label: 'UI 叠加层 FPS',
                          value: 'n/a',
                          monospace: true,
                        ),
                      ControlCenterKeyValue(
                        label: 'Plan B wid',
                        value: '${ctrl.nativeWid ?? 'n/a'}',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '活动槽位',
                        value: 'S${ctrl.activeSlot} · ${ctrl.activeSlotSpec.name}',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '热切耗时',
                        value: ctrl.lastSwitchMs == null
                            ? 'n/a'
                            : '${ctrl.lastSwitchMs} ms',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '滤镜状态',
                        value: ctrl.qualityEngine.isFilterFailed
                            ? 'FAILED（待重建）'
                            : (ctrl.qualityEngine.isFilterAttached
                                ? 'Attached'
                                : 'Detached'),
                        highlight: ctrl.qualityEngine.isFilterFailed,
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: 'libmpv-2.dll',
                        value: ctrl.runtimeConfig.resolveLibmpvPath() == null
                            ? '未找到（请执行 inject_runtime.ps1）'
                            : '存在',
                        highlight: ctrl.runtimeConfig.resolveLibmpvPath() == null,
                      ),
                      ControlCenterKeyValue(
                        label: '数据目录',
                        value: ctrl.dataDirDisplay,
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                ControlCenterCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      ControlCenterKeyValue(
                        label: 'vo / current',
                        value: '${telemetry.vo} / ${telemetry.currentVo}',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: 'gpu-api',
                        value: telemetry.gpuApi,
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: 'hwdec',
                        value: '${telemetry.hwdec} / ${telemetry.hwdecCurrent}',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: 'video-sync',
                        value:
                            '${telemetry.videoSync} / interp ${telemetry.interpolation}',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: 'estimated-vf-fps',
                        value: telemetry.estimatedVfFps?.toStringAsFixed(3) ??
                            'n/a',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '掉帧 render/dec',
                        value:
                            '${telemetry.frameDropCount} / ${telemetry.decoderFrameDropCount}',
                        highlight: telemetry.frameDropCount > 5,
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '输出分辨率',
                        value: telemetry.outputWidth > 0
                            ? '${telemetry.outputWidth}x${telemetry.outputHeight}'
                            : 'n/a',
                        monospace: true,
                      ),
                      ControlCenterKeyValue(
                        label: '弹幕渲染',
                        value: ctrl.usesMpvDanmaku
                            ? 'mpv OSD · uosc_danmaku'
                            : 'Flutter 叠加层',
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                const ControlCenterSectionTitle(title: '日志尾部'),
                ControlCenterCard(
                  color: const Color(0xFF0A0B0F),
                  child: logs.isEmpty
                      ? const Text(
                          '(暂无 warn/error 日志)',
                          style:
                              TextStyle(color: Colors.white24, fontSize: 10.5),
                        )
                      : Column(
                          key: const ValueKey<String>('diagnostics-log-tail'),
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            for (final entry in logs.length > 8
                                ? logs.sublist(logs.length - 8)
                                : logs)
                              Text(
                                '[${entry.level.name}] ${entry.prefix}: ${entry.message}',
                                style: const TextStyle(
                                  color: Colors.amberAccent,
                                  fontSize: 10,
                                  fontFamily: 'Consolas',
                                  fontFamilyFallback: <String>[
                                    'Microsoft YaHei UI',
                                    'sans-serif',
                                  ],
                                  height: 1.35,
                                ),
                              ),
                          ],
                        ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        ValueListenableBuilder<EnhancementStatus>(
          valueListenable: widget.enhancementStatus,
          builder: (context, status, _) {
            final accent = enhancementActivationColor(status.activation);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const ControlCenterSectionTitle(
                  title: 'NVIDIA AI 增强（AJI 原生加速）',
                ),
                ControlCenterCard(
                  child: Column(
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
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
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
                            style: const TextStyle(
                              color: kControlCenterWarning,
                              fontSize: 11,
                              height: 1.45,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                ControlCenterCard(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      ControlCenterKeyValue(
                        label: '官方清单',
                        value: 'AnimeJaNai ${manifest.upstreamVersion}',
                      ),
                      ControlCenterKeyValue(
                        label: '组件摘要',
                        value:
                            '${manifest.components.where((c) => c.isVerified).length}'
                            '/${manifest.components.length} verified · '
                            'license: overlay GPL-2.0 · '
                            '${manifest.components.where((c) => c.license == 'unresolved').length} 项 unresolved',
                      ),
                      const ControlCenterKeyValue(
                        label: '原生优先',
                        value:
                            'backend=TensorRT · native=on · backend_auto_fallback=no',
                        monospace: true,
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: 14),
        ControlCenterCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text(
                '一键复制走 StartupDiagnosticsSummary 单源：OS / GPU / Vulkan / libmpv / '
                '脱敏数据目录 / 日志尾部，附加增强状态行同样经 redact。',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: 11,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 10),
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
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.icon(
                  key: const ValueKey<String>('diagnostics-copy-summary'),
                  style: FilledButton.styleFrom(
                    backgroundColor: kControlCenterBlue,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: _copying ? null : () => unawaited(_copySummary()),
                  icon: const Icon(Icons.content_copy_rounded, size: 16),
                  label: Text(_copying ? '正在生成…' : '一键复制脱敏摘要'),
                ),
              ),
              if (_copyMessage != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    _copyMessage!,
                    key: const ValueKey<String>('diagnostics-copy-status'),
                    style: const TextStyle(
                      color: Color(0xFF00C9A7),
                      fontSize: 10.5,
                      height: 1.45,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
