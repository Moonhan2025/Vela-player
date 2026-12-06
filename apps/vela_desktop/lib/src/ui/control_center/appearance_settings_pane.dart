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
    this.onHomeAmbientTintChanged,
  });

  final ValueListenable<AppearancePreferences> preferencesListenable;
  final ValueChanged<VelaAccentPalette> onAccentChanged;
  final ValueChanged<bool> onOledPureBlackChanged;
  final ValueChanged<bool> onReduceMotionChanged;
  final ValueChanged<HomeBackgroundTexture> onBackgroundTextureChanged;
  final ValueChanged<bool>? onHomeAmbientTintChanged;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: preferencesListenable,
      builder: (context, prefs, _) {
        final tokens = VelaVisualTokens.fromPreferences(prefs);
        final cardColor = tokens.insetSurfaceColor;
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
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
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
              description: '空态和控制中心使用纯黑底色',
              value: prefs.oledPureBlack,
              onChanged: onOledPureBlackChanged,
            ),
            const SizedBox(height: 10),
            _switchCard(
              tokens: tokens,
              color: cardColor,
              label: '减弱动画（Reduce Motion）',
              description: '关闭位移和缩放，缩短淡入淡出',
              value: prefs.reduceMotion,
              onChanged: onReduceMotionChanged,
            ),
            const SizedBox(height: 10),
            ControlCenterCard(
              color: cardColor,
              borderColor: tokens.hairlineBorderColor,
              child: VelaSettingRow(
                label: '主页背景纹理',
                description: '开启 OLED 纯黑模式时隐藏纹理',
                control: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final texture in HomeBackgroundTexture.values)
                      ChoiceChip(
                        label: Text(texture.displayLabel),
                        selected: prefs.backgroundTexture == texture,
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
                        selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => onBackgroundTextureChanged(texture),
                      ),
                  ],
                ),
              ),
            ),
            if (onHomeAmbientTintChanged case final onChanged?) ...[
              const SizedBox(height: 10),
              _switchCard(
                tokens: tokens,
                color: cardColor,
                label: '主页封面环境光微渗色',
                description: '开启 OLED 纯黑模式时自动禁用',
                value: prefs.homeAmbientTintEnabled,
                onChanged: prefs.oledPureBlack ? null : onChanged,
              ),
            ],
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
    required ValueChanged<bool>? onChanged,
  }) => ControlCenterCard(
    color: color,
    borderColor: tokens.hairlineBorderColor,
    padding: EdgeInsets.zero,
    child: Material(
      type: MaterialType.transparency,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: VelaAppearanceScope(
          tokens: tokens,
          child: ControlCenterToggle(
            title: Text(label, style: controlCenterSettingLabel),
            subtitle: Text(description, style: controlCenterSecondaryText),
            value: value,
            onChanged: onChanged,
          ),
        ),
      ),
    ),
  );
}
