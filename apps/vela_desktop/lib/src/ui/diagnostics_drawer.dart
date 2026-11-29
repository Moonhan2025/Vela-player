import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/vela_player_controller.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../startup/startup_env_probe.dart';
import 'vela_toast.dart';

/// Collapsible right-hand Plan B Vulkan & AnimeJaNai diagnostics drawer.
class DiagnosticsDrawer extends StatelessWidget {
  const DiagnosticsDrawer({
    super.key,
    required this.controller,
    required this.uiFpsListenable,
  });

  final VelaPlayerController controller;
  final ValueNotifier<double> uiFpsListenable;

  @override
  Widget build(BuildContext context) {
    final telemetry = controller.telemetry;
    final libmpvPath = controller.runtimeConfig.resolveLibmpvPath();
    final logs = controller.recentLogs;

    return Container(
      width: 380,
      decoration: const BoxDecoration(
        color: Color(0xFF14161D),
        border: Border(left: BorderSide(color: Color(0x22FFFFFF))),
      ),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                Icons.analytics_outlined,
                size: 17,
                color: Color(0xFF00AEEC),
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  '设置与实时诊断',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                tooltip: '收起',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: controller.toggleDiagnosticsDrawer,
                icon: const Icon(Icons.close, size: 16, color: Colors.white60),
              ),
            ],
          ),
          const Divider(color: Colors.white12, height: 16),
          Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
            decoration: BoxDecoration(
              color: const Color(0xFF0F1117),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0x1FFFFFFF)),
            ),
            child: Row(
              children: <Widget>[
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '自动连播下一集',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      SizedBox(height: 3),
                      Text(
                        '片尾无提示直接切换，默认开启',
                        style: TextStyle(color: Colors.white38, fontSize: 10.5),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: controller.autoNextEnabled,
                  activeThumbColor: const Color(0xFFFB7299),
                  activeTrackColor: const Color(0x66FB7299),
                  onChanged: (value) =>
                      unawaited(controller.setAutoNextEnabled(value)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            flex: 3,
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  ValueListenableBuilder<double>(
                    valueListenable: uiFpsListenable,
                    builder: (context, fps, _) {
                      return _kv('UI 叠加层 FPS', '${fps.toStringAsFixed(1)} Hz');
                    },
                  ),
                  _kv('Plan B wid', '${controller.nativeWid ?? 'n/a'}'),
                  _kv(
                    '活动槽位',
                    'S${controller.activeSlot} · ${controller.activeSlotSpec.name}',
                  ),
                  _kv(
                    '热切耗时',
                    controller.lastSwitchMs == null
                        ? 'n/a'
                        : '${controller.lastSwitchMs} ms',
                  ),
                  _kv(
                    '滤镜状态',
                    controller.qualityEngine.isFilterFailed
                        ? 'FAILED (待重建)'
                        : (controller.qualityEngine.isFilterAttached
                            ? 'Attached'
                            : 'Detached'),
                    highlight: controller.qualityEngine.isFilterFailed,
                  ),
                  _kv(
                    'libmpv-2.dll',
                    libmpvPath ?? '未找到（请执行 inject_runtime.ps1）',
                    highlight: libmpvPath == null,
                    maxLines: 2,
                  ),
                  const Divider(color: Colors.white12, height: 14),
                  _kv('vo / current-vo', '${telemetry.vo} / ${telemetry.currentVo}'),
                  _kv('gpu-api', telemetry.gpuApi),
                  _kv(
                    'hwdec / current',
                    '${telemetry.hwdec} / ${telemetry.hwdecCurrent}',
                  ),
                  _kv(
                    'video-sync / interp',
                    '${telemetry.videoSync} / ${telemetry.interpolation}',
                  ),
                  _kv(
                    'estimated-vf-fps',
                    telemetry.estimatedVfFps?.toStringAsFixed(3) ?? 'n/a',
                  ),
                  _kv(
                    '掉帧 (render/dec)',
                    '${telemetry.frameDropCount} / ${telemetry.decoderFrameDropCount}',
                    highlight: telemetry.frameDropCount > 5,
                  ),
                  _kv(
                    '输出分辨率',
                    telemetry.outputWidth > 0
                        ? '${telemetry.outputWidth}x${telemetry.outputHeight}'
                        : 'n/a',
                  ),
                  if (controller.playerBackend is LibmpvPlanBPlayerBackend)
                    _kv(
                      'ASS 显存防线',
                      (controller.playerBackend as LibmpvPlanBPlayerBackend)
                          .appliedSubtitleGuardOptions
                          .entries
                          .map((e) => '${e.key}=${e.value}')
                          .join(', '),
                      maxLines: 6,
                    ),
                  _kv(
                    '弹幕渲染',
                    controller.usesMpvDanmaku
                        ? 'mpv OSD · uosc_danmaku'
                        : 'Flutter 叠加层',
                  ),
                  if (controller.usesMpvDanmaku)
                    _kv(
                      'mpv 弹幕数',
                      controller.mpvDanmakuScriptReady
                          ? '${controller.mpvDanmakuCount} 条'
                          : '脚本未就绪',
                      highlight: !controller.mpvDanmakuScriptReady,
                    ),
                  _kv('vf', telemetry.vf.isEmpty ? '(empty)' : telemetry.vf, maxLines: 3),
                ],
              ),
            ),
          ),
          const Divider(color: Colors.white12, height: 14),
          Text(
            'mpv warn/error 日志（${logs.length} 条）',
            style: const TextStyle(color: Colors.white70, fontSize: 11.5),
          ),
          const SizedBox(height: 6),
          Expanded(
            flex: 2,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFF0A0B0F),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.white12),
              ),
              child: logs.isEmpty
                  ? const Text(
                      '(暂无 warn/error 日志)',
                      style: TextStyle(color: Colors.white24, fontSize: 11),
                    )
                  : ListView.builder(
                      reverse: true,
                      itemCount: logs.length,
                      itemBuilder: (context, idx) {
                        final entry = logs[logs.length - 1 - idx];
                        return Text(
                          '[${entry.level.name}] ${entry.prefix}: ${entry.message}',
                          style: const TextStyle(
                            color: Colors.amberAccent,
                            fontSize: 10.5,
                            fontFamily: 'Consolas',
                          ),
                        );
                      },
                    ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    foregroundColor: const Color(0xFF00AEEC),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: () => _copyStartupSummary(context),
                  icon: const Icon(Icons.content_copy_rounded, size: 15),
                  label: const Text('复制摘要', style: TextStyle(fontSize: 12)),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.white70,
                    side: const BorderSide(color: Colors.white24),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: () => _exportStartupSummary(context),
                  icon: const Icon(Icons.save_alt_rounded, size: 15),
                  label: const Text('导出摘要', style: TextStyle(fontSize: 12)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF00AEEC),
                foregroundColor: Colors.white,
              ),
              onPressed: () async {
                final text = controller.formatDiagnosticsReport(
                  uiFpsListenable.value,
                );
                await Clipboard.setData(ClipboardData(text: text));
                if (!context.mounted) return;
                controller.pushToast(
                  '已复制 Plan B 诊断与遥测报告',
                  subtitle: '可直接粘贴排查日志',
                  kind: VelaToastKind.success,
                );
              },
              icon: const Icon(Icons.copy_rounded, size: 15),
              label: const Text('复制诊断报告'),
            ),
          ),
        ],
      ),
    );
  }

  /// Re-runs the read-only native pre-flight and builds the redacted summary
  /// (OS/build, GPU, Vulkan loader/ICD/probe, libmpv, `%TEMP%` log tails).
  Future<String> _buildSummaryText() async {
    final snapshot = await const StartupEnvironmentProbe().probe(
      runtimeConfig: controller.runtimeConfig,
    );
    return StartupDiagnosticsSummary.buildFor(snapshot);
  }

  Future<void> _copyStartupSummary(BuildContext context) async {
    try {
      final text = await _buildSummaryText();
      await Clipboard.setData(ClipboardData(text: text));
      if (!context.mounted) return;
      controller.pushToast(
        '已复制脱敏启动诊断摘要',
        subtitle: '盘符路径 / 用户名 / 代理地址 / token 已自动剥离',
        kind: VelaToastKind.success,
      );
    } catch (error) {
      if (!context.mounted) return;
      controller.pushToast(
        '复制摘要失败',
        subtitle: '$error',
        kind: VelaToastKind.warning,
      );
    }
  }

  Future<void> _exportStartupSummary(BuildContext context) async {
    try {
      final text = await _buildSummaryText();
      final location = await getSaveLocation(
        suggestedName: 'vela-diagnostics.txt',
        acceptedTypeGroups: const <XTypeGroup>[
          XTypeGroup(label: '文本文件', extensions: <String>['txt']),
        ],
      );
      if (location == null) {
        return;
      }
      await XFile.fromData(
        utf8.encode(text),
        mimeType: 'text/plain',
        name: 'vela-diagnostics.txt',
      ).saveTo(location.path);
      if (!context.mounted) return;
      controller.pushToast(
        '诊断摘要已导出',
        subtitle: '已保存为脱敏文本文件',
        kind: VelaToastKind.success,
      );
    } catch (error) {
      if (!context.mounted) return;
      controller.pushToast(
        '导出摘要失败',
        subtitle: '$error',
        kind: VelaToastKind.warning,
      );
    }
  }

  Widget _kv(
    String label,
    String value, {
    bool highlight = false,
    int? maxLines,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 118,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
          ),
          Expanded(
            child: Text(
              value.isEmpty ? 'n/a' : value,
              maxLines: maxLines,
              overflow: maxLines == null ? null : TextOverflow.ellipsis,
              style: TextStyle(
                color: highlight ? Colors.redAccent : Colors.white,
                fontSize: 11,
                fontFamily: 'Consolas',
              ),
            ),
          ),
        ],
      ),
    );
  }
}
