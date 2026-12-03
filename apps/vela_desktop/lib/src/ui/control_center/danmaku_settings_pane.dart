import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/vela_player_controller.dart';
import '../../danmaku/danmaku_style.dart';
import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

/// Shell-less danmaku settings pane.
///
/// Reuses the same controller getters/setters as the playback OSD; no danmaku
/// pipeline, painter or persistence is re-implemented here. Body rebuilds via
/// [ListenableBuilder] on the controller's danmaku settings signal.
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
      listenable: controller.danmakuSettingsChanges,
      builder: (context, _) {
        final accent = VelaAppearanceScope.of(context).accentColor;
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
              subtitle: '调整弹幕文字、时间轴和显示样式。',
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
            const ControlCenterSectionTitle(title: '文字与时间轴'),
            LayoutBuilder(
              builder: (context, constraints) => SegmentedButton<DanmakuScriptMode>(
                direction: constraints.maxWidth < 330 ? Axis.vertical : Axis.horizontal,
                showSelectedIcon: false,
                style: ButtonStyle(
                  foregroundColor: WidgetStateProperty.resolveWith((states) =>
                      states.contains(WidgetState.selected) ? accent : null),
                  backgroundColor: WidgetStateProperty.resolveWith((states) =>
                      states.contains(WidgetState.selected)
                          ? accent.withAlpha(0x29)
                          : null),
                  textStyle: const WidgetStatePropertyAll(
                    TextStyle(fontSize: VelaTypographyTokens.label),
                  ),
                ),
                segments: const [
                  ButtonSegment(
                    value: DanmakuScriptMode.toSimplified,
                    label: Text('转为简体（默认）'),
                  ),
                  ButtonSegment(
                    value: DanmakuScriptMode.original,
                    label: Text('保持原文'),
                  ),
                  ButtonSegment(
                    value: DanmakuScriptMode.toTraditional,
                    label: Text('转为繁体'),
                  ),
                ],
                selected: {filter.scriptMode},
                onSelectionChanged: (selection) => _toggleFilter(
                  (config) => config.copyWith(scriptMode: selection.single),
                ),
              ),
            ),
            const SizedBox(height: 8),
            ControlCenterSwitchRow(
              label: '自动时间轴对齐',
              switchKey: const ValueKey<String>('danmaku-auto-align-switch'),
              value: filter.autoAlignEnabled,
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(autoAlignEnabled: value),
              ),
            ),
            if (controller.danmakuAlignmentResults.length > 1)
              ControlCenterCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final source in controller.danmakuSources)
                      if (controller.danmakuAlignmentResults[source.sourceId]
                          case final result?)
                        Text(
                          '${source.label} · ${result.appliedOffsetMs} ms'
                          '${result.manualOverride ? '（手动）' : result.autoApplied
                              ? '（自动，置信度 ${(result.confidence * 100).round()}%）' : ''}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: VelaTypographyTokens.label,
                          ),
                        ),
                  ],
                ),
              ),
            ControlCenterSwitchRow(
              label: '复读爆发合并（×N）',
              switchKey: const ValueKey<String>('danmaku-burst-switch'),
              value: filter.burstClusterEnabled,
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(burstClusterEnabled: value),
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '显示与排版'),
            ControlCenterSliderRow(
              label: '显示区域',
              value: controller.danmakuDisplayArea,
              min: 0.15,
              max: 1.0,
              displayValue:
                  '${(controller.danmakuDisplayArea * 100).round()}%',
              sliderKey: const ValueKey<String>('danmaku-display-area-slider'),
              onChanged: controller.setDanmakuDisplayArea,
            ),
            ControlCenterSliderRow(
              label: '不透明度',
              value: controller.danmakuOpacity,
              min: 0.1,
              max: 1.0,
              displayValue: '${(controller.danmakuOpacity * 100).round()}%',
              sliderKey: const ValueKey<String>('danmaku-opacity-slider'),
              onChanged: controller.setDanmakuOpacity,
            ),
            ControlCenterSliderRow(
              label: '持续时间',
              value: filter.durationSeconds.clamp(3.0, 20.0),
              min: 3,
              max: 20,
              displayValue: '${filter.durationSeconds.toStringAsFixed(1)} 秒',
              sliderKey: const ValueKey<String>('danmaku-duration-slider'),
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(durationSeconds: value),
              ),
            ),
            ControlCenterSliderRow(
              label: '行高',
              value: filter.lineHeightScale,
              min: 1,
              max: 2,
              displayValue: '${filter.lineHeightScale.toStringAsFixed(2)}×',
              sliderKey: const ValueKey<String>('danmaku-line-height-slider'),
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(lineHeightScale: value),
              ),
            ),
            ControlCenterSliderRow(
              label: '底部避让边距',
              description: '防止底部固定弹幕遮挡字幕',
              labelWidth: 144,
              value: filter.bottomSafeMarginPx,
              min: 0,
              max: 240,
              displayValue: '${filter.bottomSafeMarginPx.round()} px',
              sliderKey: const ValueKey<String>('danmaku-bottom-safe-margin-slider'),
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(bottomSafeMarginPx: value),
              ),
            ),
            ControlCenterSwitchRow(
              label: '跟随视频倍速',
              switchKey: const ValueKey<String>('danmaku-follow-speed-switch'),
              value: filter.followPlaybackSpeed,
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(followPlaybackSpeed: value),
              ),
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
                        key: const ValueKey<String>('danmaku-filter-top'),
                        label: '顶部',
                        active: filter.showTop,
                        onTap: () => _toggleFilter(
                          (config) => config.copyWith(showTop: !config.showTop),
                        ),
                      ),
                      _FilterChip(
                        key: const ValueKey<String>('danmaku-filter-bottom'),
                        label: '底部',
                        active: filter.showBottom,
                        onTap: () => _toggleFilter(
                          (config) => config.copyWith(showBottom: !config.showBottom),
                        ),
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
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.caption,
                    ),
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
            ControlCenterSwitchRow(
              label: '纯白护眼',
              switchKey: const ValueKey<String>('danmaku-monochrome-switch'),
              value: filter.monochromeWhite,
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(monochromeWhite: value),
              ),
            ),
            ControlCenterSwitchRow(
              label: '描边',
              switchKey: const ValueKey<String>('danmaku-stroke-enabled-switch'),
              value: filter.strokeEnabled,
              onChanged: (value) => _toggleFilter(
                (config) => config.copyWith(strokeEnabled: value),
              ),
            ),
            if (filter.strokeEnabled)
              ControlCenterSliderRow(
                label: '描边粗细',
                value: filter.strokeWidth,
                min: 0.5,
                max: 4,
                displayValue: '${filter.strokeWidth.toStringAsFixed(1)} px',
                sliderKey: const ValueKey<String>('danmaku-stroke-width-slider'),
                onChanged: (value) => _toggleFilter(
                  (config) => config.copyWith(strokeWidth: value),
                ),
              ),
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
                                fontSize: VelaTypographyTokens.label,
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
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final (index, label) in ['常规', '中等', '粗体'].indexed)
                        _FilterChip(
                          key: ValueKey<String>('danmaku-font-weight-$index'),
                          label: label,
                          active: filter.fontWeightIndex == index,
                          onTap: () => _toggleFilter(
                            (config) => config.copyWith(fontWeightIndex: index),
                          ),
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
                        '一键恢复默认',
                        style: TextStyle(fontSize: VelaTypographyTokens.label),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            _BlockRuleEditor(controller: controller),
            const SizedBox(height: 14),
            const ControlCenterCard(
              color: Color(0xFF101822),
              child: Text(
                '搜索或导入弹幕，请打开播放控制栏的弹幕高级设置。',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: VelaTypographyTokens.caption,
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
    final accent = VelaAppearanceScope.of(context).accentColor;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: active
                ? accent.withValues(alpha: 0.18)
                : const Color(0xFF2A2C33),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: active
                  ? accent.withValues(alpha: 0.7)
                  : Colors.transparent,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: active ? Colors.white : Colors.white70,
              fontSize: VelaTypographyTokens.label,
              fontWeight: active ? FontWeight.w600 : FontWeight.w400,
            ),
          ),
        ),
      ),
    );
  }
}

class _BlockRuleEditor extends StatefulWidget {
  const _BlockRuleEditor({required this.controller});

  final VelaPlayerController controller;

  @override
  State<_BlockRuleEditor> createState() => _BlockRuleEditorState();
}

class _BlockRuleEditorState extends State<_BlockRuleEditor> {
  final _input = TextEditingController();
  bool _isRegex = false;
  bool _saving = false;
  String? _saveError;

  String? get _regexError => _isRegex && _input.text.isNotEmpty
      ? validateDanmakuRegex(_input.text).errorMessage
      : null;

  bool get _canAdd =>
      !_saving && _input.text.trim().isNotEmpty && _regexError == null;

  Future<void> _addRule() async {
    if (!_canAdd) return;
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      final result = await widget.controller.danmakuBlockRuleStore.addRule(
        pattern: _input.text,
        isRegex: _isRegex,
      );
      if (!mounted) return;
      setState(() {
        if (result.isValid) {
          _input.clear();
        } else {
          _saveError = result.errorMessage;
        }
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    final store = widget.controller.danmakuBlockRuleStore;
    return ValueListenableBuilder(
      valueListenable: store.configListenable,
      builder: (context, config, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const ControlCenterSectionTitle(title: '屏蔽规则中心'),
          ControlCenterSwitchRow(
            label: '剧透防火墙',
            value: config.spoilerFirewallEnabled,
            switchKey: const ValueKey('danmaku-spoiler-firewall'),
            onChanged: (enabled) => unawaited(store.setSpoilerFirewallEnabled(enabled)),
          ),
          const SizedBox(height: 8),
          ControlCenterCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  key: const ValueKey('danmaku-block-pattern'),
                  controller: _input,
                  readOnly: _saving,
                  cursorColor: accent,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    labelText: _isRegex ? '屏蔽正则' : '屏蔽关键词',
                    errorText: _regexError ?? _saveError,
                    errorMaxLines: 3,
                    focusedBorder: UnderlineInputBorder(
                      borderSide: BorderSide(color: accent),
                    ),
                  ),
                  onChanged: (_) => setState(() => _saveError = null),
                  onSubmitted: (_) => unawaited(_addRule()),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilterChip(
                      label: const Text('正则'),
                      selected: _isRegex,
                      selectedColor: accent.withValues(alpha: 0.24),
                      checkmarkColor: accent,
                      onSelected: _saving ? null : (enabled) => setState(() {
                        _isRegex = enabled;
                        _saveError = null;
                      }),
                    ),
                    TextButton(
                      key: const ValueKey('danmaku-block-add'),
                      style: TextButton.styleFrom(foregroundColor: accent),
                      onPressed: _canAdd ? () => unawaited(_addRule()) : null,
                      child: const Text('添加规则'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          for (final rule in config.rules) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: ControlCenterSwitchRow(
                    key: ValueKey(rule.id),
                    label: rule.pattern,
                    description: rule.isRegex ? '正则' : '关键词',
                    value: rule.enabled,
                    onChanged: (enabled) => unawaited(store.toggleRule(rule.id, enabled)),
                  ),
                ),
                IconButton(
                  tooltip: '删除屏蔽规则',
                  color: accent,
                  icon: const Icon(Icons.delete_outline_rounded),
                  onPressed: () => unawaited(store.removeRule(rule.id)),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
