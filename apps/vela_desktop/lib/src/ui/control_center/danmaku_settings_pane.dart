import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart'
    show DanmakuDedupStrength, DanmakuFilterConfig;

import '../../app/vela_player_controller.dart';
import '../../danmaku/danmaku_style.dart';
import 'control_center_widgets.dart';

/// Shell-less danmaku settings pane.
///
/// Reuses the same controller getters/setters as the playback OSD; no danmaku
/// pipeline, painter or persistence is re-implemented here. Body rebuilds via
/// [ListenableBuilder] on the controller only (a standalone subtree, never the
/// stage / painter).
class DanmakuSettingsPane extends StatelessWidget {
  const DanmakuSettingsPane({super.key, required this.controller});

  static const Map<String, String> _fontOptions = <String, String>{
    '黑体': 'Microsoft YaHei',
    '宋体': 'SimSun',
    '楷体': 'KaiTi',
    '仿宋': 'FangSong',
  };

  final VelaPlayerController controller;

  static String _speedLabel(double speed) {
    if (speed < 0.85) return '慢';
    if (speed > 1.2) return '快';
    return '适中';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final filter = controller.danmakuFilterConfig;
        final fontValue = _fontOptions.containsValue(controller.danmakuFontFamily)
            ? controller.danmakuFontFamily
            : _fontOptions.values.first;
        return ControlCenterPanelBody(
          key: const ValueKey<String>('control-center-danmaku-pane'),
          children: <Widget>[
            const ControlCenterPaneHeader(
              icon: Icons.subtitles_rounded,
              title: '弹幕设置',
              subtitle: '与播放 OSD 共用同一套控制器状态；本页不重复实现弹幕管线与绘制。',
              iconColor: kControlCenterAccent,
            ),
            const SizedBox(height: 14),
            ControlCenterSwitchRow(
              label: '显示弹幕',
              description: '关闭后仅隐藏弹幕显示，不卸载已载入的弹幕源。',
              value: controller.danmakuVisible,
              switchKey: const ValueKey<String>('danmaku-visible-switch'),
              onChanged: (_) => controller.toggleDanmakuVisible(),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '显示与排版'),
            ControlCenterSliderRow(
              label: '显示区域',
              value: controller.danmakuDisplayArea,
              min: 0.25,
              max: 0.85,
              displayValue:
                  '${(controller.danmakuDisplayArea * 100).round()}%',
              sliderKey: const ValueKey<String>('danmaku-display-area-slider'),
              activeColor: kControlCenterAccent,
              onChanged: controller.setDanmakuDisplayArea,
            ),
            ControlCenterSliderRow(
              label: '不透明度',
              value: controller.danmakuOpacity,
              min: 0.15,
              max: 1.0,
              displayValue: '${(controller.danmakuOpacity * 100).round()}%',
              sliderKey: const ValueKey<String>('danmaku-opacity-slider'),
              onChanged: controller.setDanmakuOpacity,
            ),
            ControlCenterSliderRow(
              label: '弹幕字号',
              value: controller.danmakuFontScale,
              min: 0.3,
              max: 2.0,
              displayValue:
                  '${(controller.danmakuFontScale * 100).round()}%',
              sliderKey: const ValueKey<String>('danmaku-font-scale-slider'),
              onChanged: controller.setDanmakuFontScale,
            ),
            ControlCenterSliderRow(
              label: '弹幕速度',
              value: controller.danmakuScrollSpeed,
              min: 0.5,
              max: 2.0,
              displayValue: _speedLabel(controller.danmakuScrollSpeed),
              sliderKey: const ValueKey<String>('danmaku-scroll-speed-slider'),
              activeColor: kControlCenterAccent,
              onChanged: controller.setDanmakuScrollSpeed,
            ),
            const SizedBox(height: 4),
            ControlCenterSwitchRow(
              label: '弹幕随屏幕缩放',
              value: controller.danmakuScaleWithScreen,
              switchKey: const ValueKey<String>('danmaku-scale-screen-switch'),
              onChanged: controller.setDanmakuScaleWithScreen,
            ),
            const SizedBox(height: 8),
            ControlCenterSwitchRow(
              label: '防挡字幕',
              value: controller.danmakuAvoidSubtitles,
              switchKey: const ValueKey<String>('danmaku-avoid-subs-switch'),
              onChanged: controller.setDanmakuAvoidSubtitles,
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '过滤与去重'),
            ControlCenterCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      _FilterChip(
                        key: const ValueKey<String>('danmaku-filter-scroll'),
                        label: '滚动',
                        active: filter.showScroll,
                        onTap: () => _toggleFilter(
                          (config) =>
                              config.copyWith(showScroll: !config.showScroll),
                        ),
                      ),
                      _FilterChip(
                        key: const ValueKey<String>('danmaku-filter-pinned'),
                        label: '固定',
                        active: filter.showTop || filter.showBottom,
                        onTap: () {
                          final next = !(filter.showTop || filter.showBottom);
                          _toggleFilter(
                            (config) => config.copyWith(
                              showTop: next,
                              showBottom: next,
                            ),
                          );
                        },
                      ),
                      _FilterChip(
                        key: const ValueKey<String>('danmaku-filter-colored'),
                        label: '彩色',
                        active: filter.showColored,
                        onTap: () => _toggleFilter(
                          (config) =>
                              config.copyWith(showColored: !config.showColored),
                        ),
                      ),
                      _FilterChip(
                        key: const ValueKey<String>('danmaku-filter-advanced'),
                        label: '高级',
                        active: filter.showAdvanced,
                        onTap: () => _toggleFilter(
                          (config) => config.copyWith(
                            showAdvanced: !config.showAdvanced,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    '去重强度',
                    style: TextStyle(color: Colors.white70, fontSize: 11.5),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      for (final strength in DanmakuDedupStrength.values)
                        _FilterChip(
                          key: ValueKey<String>(
                            'danmaku-dedup-${strength.name}',
                          ),
                          label: switch (strength) {
                            DanmakuDedupStrength.off => '关闭',
                            DanmakuDedupStrength.standard => '标准',
                            DanmakuDedupStrength.aggressive => '积极',
                          },
                          active: controller.danmakuDedupStrength == strength,
                          onTap: () => unawaited(
                            controller.setDanmakuDedupStrength(strength),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '字体与描边'),
            ControlCenterCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Container(
                          height: 34,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0D0F14),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: const Color(0x22FFFFFF)),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<String>(
                              key: const ValueKey<String>('danmaku-font-dropdown'),
                              isExpanded: true,
                              value: fontValue,
                              dropdownColor: kControlCenterSurface,
                              borderRadius: BorderRadius.circular(8),
                              icon: const Icon(
                                Icons.arrow_drop_down_rounded,
                                color: Colors.white54,
                                size: 18,
                              ),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontFamily: 'Microsoft YaHei',
                              ),
                              items: _fontOptions.entries
                                  .map(
                                    (entry) => DropdownMenuItem<String>(
                                      value: entry.value,
                                      child: Text(entry.key),
                                    ),
                                  )
                                  .toList(growable: false),
                              onChanged: (value) {
                                if (value == null) return;
                                controller.setDanmakuFontFamily(value);
                              },
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Checkbox(
                        key: const ValueKey<String>('danmaku-bold-checkbox'),
                        value: controller.danmakuBold,
                        activeColor: kControlCenterAccent,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize:
                            MaterialTapTargetSize.shrinkWrap,
                        onChanged: (value) =>
                            controller.setDanmakuBold(value ?? true),
                      ),
                      const Text(
                        '粗体',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      for (final entry in <(String, DanmakuStrokeStyle)>[
                        ('重墨', DanmakuStrokeStyle.heavy),
                        ('描边', DanmakuStrokeStyle.outline),
                        ('45°投影', DanmakuStrokeStyle.shadow45),
                        ('无', DanmakuStrokeStyle.none),
                      ])
                        _FilterChip(
                          key: ValueKey<String>(
                            'danmaku-stroke-${entry.$2.name}',
                          ),
                          label: entry.$1,
                          active: controller.danmakuStrokeStyle == entry.$2,
                          onTap: () =>
                              controller.setDanmakuStrokeStyle(entry.$2),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey<String>('danmaku-reset-defaults'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white70,
                        side: const BorderSide(color: Color(0x33FFFFFF)),
                        minimumSize: const Size.fromHeight(34),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                      onPressed: controller.resetDanmakuStyleDefaults,
                      icon: const Icon(Icons.restart_alt_rounded, size: 16),
                      label: const Text(
                        '恢复默认设置',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterCard(
              color: Color(0xFF101822),
              child: Text(
                '弹幕源搜索绑定、导入 XML/JSON 与屏蔽词仍保留在播放 OSD → 弹幕设置 → 高级设置中；'
                '控制中心只做状态读写入口，不新建第二套弹幕管线。',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: 11,
                  height: 1.5,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _toggleFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) {
    return controller.updateDanmakuFilter(mutate);
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: active
                ? kControlCenterAccent.withValues(alpha: 0.18)
                : const Color(0xFF2A2C33),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active
                  ? kControlCenterAccent.withValues(alpha: 0.7)
                  : Colors.transparent,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: 11.5,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}