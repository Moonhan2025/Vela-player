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
    this.onReduceMotionChanged,
    required this.onBackgroundTextureChanged,
    this.onHomeAmbientTintChanged,
    this.onHomeLayoutModeChanged,
    this.onDefaultStartTabChanged,
    this.onMinimalHideTopBarChanged,
  });

  final ValueListenable<AppearancePreferences> preferencesListenable;
  final ValueChanged<VelaAccentPalette> onAccentChanged;
  final ValueChanged<bool> onOledPureBlackChanged;
  final ValueChanged<bool>? onReduceMotionChanged;
  final ValueChanged<HomeBackgroundTexture> onBackgroundTextureChanged;
  final ValueChanged<bool>? onHomeAmbientTintChanged;
  final ValueChanged<HomeLayoutMode>? onHomeLayoutModeChanged;
  final ValueChanged<WorkspaceStartTab>? onDefaultStartTabChanged;
  final ValueChanged<bool>? onMinimalHideTopBarChanged;

  @override
  Widget build(BuildContext context) {
    final inheritedScope =
        context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    return ValueListenableBuilder(
      valueListenable: preferencesListenable,
      builder: (context, prefs, _) {
        final tokens = VelaVisualTokens.fromPreferences(
          prefs,
          effectiveReduceMotion: inheritedScope?.tokens.reduceMotion,
        );
        final cardColor = tokens.insetSurfaceColor;
        return VelaAppearanceScope(
          tokens: tokens,
          child: ControlCenterPanelBody(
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
                                ? Icon(
                                    Icons.check,
                                    color: Color(
                                      computeAccessibleOnAccentArgb(
                                        palette.primaryArgb,
                                      ),
                                    ),
                                    size: 16,
                                  )
                                : null,
                          ),
                          selected: prefs.accent == palette,
                          color: WidgetStatePropertyAll(
                            Color(palette.primaryArgb),
                          ),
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
              const ControlCenterSectionTitle(title: '显示与纹理'),
              ControlCenterSwitchRow(
                label: 'OLED 纯黑模式',
                description: '空态和控制中心使用纯黑底色',
                value: prefs.oledPureBlack,
                color: cardColor,
                borderColor: tokens.hairlineBorderColor,
                onChanged: onOledPureBlackChanged,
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
                          selectedColor: tokens.accentColor.withValues(
                            alpha: 0.24,
                          ),
                          checkmarkColor: tokens.accentColor,
                          onSelected: (_) => onBackgroundTextureChanged(texture),
                        ),
                    ],
                  ),
                ),
              ),
              if (onHomeAmbientTintChanged case final onChanged?) ...[
                const SizedBox(height: 10),
                ControlCenterSwitchRow(
                  label: '主页封面环境光微渗色',
                  description: '开启 OLED 纯黑模式时自动禁用',
                  value: prefs.homeAmbientTintEnabled,
                  enabled: !prefs.oledPureBlack,
                  color: cardColor,
                  borderColor: tokens.hairlineBorderColor,
                  onChanged: onChanged,
                ),
              ],
              if (onHomeLayoutModeChanged != null ||
                  onDefaultStartTabChanged != null ||
                  onMinimalHideTopBarChanged != null) ...[
                const SizedBox(height: 14),
                const ControlCenterSectionTitle(title: '工作台'),
                if (onHomeLayoutModeChanged case final onLayoutChanged?) ...[
                  ControlCenterCard(
                    color: cardColor,
                    borderColor: tokens.hairlineBorderColor,
                    child: VelaSettingRow(
                      label: '首页布局',
                      description: '在影院焦点与效率平铺之间切换',
                      control: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          ChoiceChip(
                            label: const Text('影院焦点'),
                            selected:
                                prefs.homeLayoutMode ==
                                HomeLayoutMode.cinemaFocus,
                            chipAnimationStyle:
                                controlCenterChipAnimation(tokens),
                            selectedColor: tokens.accentColor.withValues(
                              alpha: 0.24,
                            ),
                            checkmarkColor: tokens.accentColor,
                            onSelected: (_) =>
                                onLayoutChanged(HomeLayoutMode.cinemaFocus),
                          ),
                          ChoiceChip(
                            label: const Text('效率平铺'),
                            selected:
                                prefs.homeLayoutMode ==
                                HomeLayoutMode.efficiencyGrid,
                            chipAnimationStyle:
                                controlCenterChipAnimation(tokens),
                            selectedColor: tokens.accentColor.withValues(
                              alpha: 0.24,
                            ),
                            checkmarkColor: tokens.accentColor,
                            onSelected: (_) =>
                                onLayoutChanged(HomeLayoutMode.efficiencyGrid),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                if (onDefaultStartTabChanged case final onStartTabChanged?) ...[
                  ControlCenterCard(
                    color: cardColor,
                    borderColor: tokens.hairlineBorderColor,
                    child: VelaSettingRow(
                      label: '默认启动页',
                      description: '启动后默认进入的工作台页面',
                      control: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final tab in WorkspaceStartTab.values)
                            ChoiceChip(
                              label: Text(switch (tab) {
                                WorkspaceStartTab.home => '首页',
                                WorkspaceStartTab.library => '番剧库',
                                WorkspaceStartTab.sources => '片源',
                              }),
                              selected: prefs.defaultStartTab == tab,
                              chipAnimationStyle:
                                  controlCenterChipAnimation(tokens),
                              selectedColor: tokens.accentColor.withValues(
                                alpha: 0.24,
                              ),
                              checkmarkColor: tokens.accentColor,
                              onSelected: (_) => onStartTabChanged(tab),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                if (onMinimalHideTopBarChanged
                    case final onHideTopBarChanged?)
                  ControlCenterSwitchRow(
                    label: '极简模式隐藏顶栏',
                    description: '默认隐藏工作台顶栏，悬停顶部边缘时显示',
                    value: prefs.minimalHideTopBar,
                    color: cardColor,
                    borderColor: tokens.hairlineBorderColor,
                    onChanged: onHideTopBarChanged,
                  ),
              ],
            ],
          ),
        );
      },
    );
  }
}
