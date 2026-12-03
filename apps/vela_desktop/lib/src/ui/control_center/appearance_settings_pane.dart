import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class AppearanceSettingsPane extends StatelessWidget {
  const AppearanceSettingsPane({
    super.key,
    required this.preferencesListenable,
    required this.onAccentChanged,
    required this.onOledPureBlackChanged,
    required this.onReduceMotionChanged,
    required this.onBackgroundTextureChanged,
  });

  final ValueListenable<AppearancePreferences> preferencesListenable;
  final ValueChanged<VelaAccentPalette> onAccentChanged;
  final ValueChanged<bool> onOledPureBlackChanged;
  final ValueChanged<bool> onReduceMotionChanged;
  final ValueChanged<HomeBackgroundTexture> onBackgroundTextureChanged;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: preferencesListenable,
      builder: (context, prefs, _) {
        final tokens = VelaVisualTokens.fromPreferences(prefs);
        final cardColor = prefs.oledPureBlack
            ? tokens.stageMaskColor
            : tokens.insetSurfaceColor;
        return ControlCenterPanelBody(
          children: [
            const ControlCenterSectionTitle(title: '强调色'),
            ControlCenterCard(
              color: cardColor,
              borderColor: tokens.hairlineBorderColor,
              child: Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  for (final palette in VelaAccentPalette.values)
                    Tooltip(
                      message: palette.displayLabel,
                      child: ChoiceChip(
                        label: SizedBox(
                          width: 16,
                          height: 16,
                          child: prefs.accent == palette
                              ? const Icon(Icons.check, color: Colors.black, size: 16)
                              : null,
                        ),
                        selected: prefs.accent == palette,
                        color: WidgetStatePropertyAll(Color(palette.primaryArgb)),
                        showCheckmark: false,
                        side: BorderSide(
                          color: prefs.accent == palette
                              ? Colors.white
                              : tokens.hairlineBorderColor,
                          width: prefs.accent == palette ? 2 : 1,
                        ),
                        chipAnimationStyle: ChipAnimationStyle(
                          selectAnimation: AnimationStyle(
                            duration: tokens.effectiveDuration(
                              const Duration(milliseconds: 150),
                            ),
                          ),
                        ),
                        onSelected: (_) => onAccentChanged(palette),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            const ControlCenterSectionTitle(title: '显示与动效'),
            _switchCard(
              tokens: tokens,
              color: cardColor,
              label: 'OLED 纯黑模式',
              description: '空态与面板使用纯黑底色与 1px 极细描边，不影响视频渲染管线。',
              value: prefs.oledPureBlack,
              onChanged: onOledPureBlackChanged,
            ),
            const SizedBox(height: 10),
            _switchCard(
              tokens: tokens,
              color: cardColor,
              label: '减弱动画（Reduce Motion）',
              description: '关闭或缩短界面过渡与启动扫光动效，不影响弹幕滚动与视频帧率。',
              value: prefs.reduceMotion,
              onChanged: onReduceMotionChanged,
            ),
            const SizedBox(height: 10),
            ControlCenterCard(
              color: cardColor,
              borderColor: tokens.hairlineBorderColor,
              child: VelaSettingRow(
                label: '主页背景纹理',
                description: 'OLED 纯黑模式下，主页始终保持纯黑。',
                control: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final texture in HomeBackgroundTexture.values)
                      ChoiceChip(
                        label: Text(texture.displayLabel),
                        selected: prefs.backgroundTexture == texture,
                        selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => onBackgroundTextureChanged(texture),
                      ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _switchCard({
    required VelaVisualTokens tokens,
    required Color color,
    required String label,
    required String description,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) => ControlCenterCard(
    color: color,
    borderColor: tokens.hairlineBorderColor,
    padding: EdgeInsets.zero,
    child: Material(
      type: MaterialType.transparency,
      child: SwitchListTile(
        contentPadding: const EdgeInsets.fromLTRB(12, 2, 8, 2),
        title: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          description,
          style: const TextStyle(color: Colors.white38, fontSize: 10.5, height: 1.4),
        ),
        value: value,
        activeThumbColor: tokens.accentColor,
        activeTrackColor: tokens.accentColor.withValues(alpha: 0.4),
        onChanged: onChanged,
      ),
    ),
  );
}
