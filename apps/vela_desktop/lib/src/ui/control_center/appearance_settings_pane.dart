import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

class AppearanceSettingsPane extends StatelessWidget {
  final Widget? fontSettings;
  const AppearanceSettingsPane({
    this.fontSettings,
    super.key,
    required this.preferencesListenable,
    required this.onAccentChanged,
    required this.onOledPureBlackChanged,
    this.onSurfaceThemeChanged,
    this.onFollowSystemBrightnessChanged,
    this.onQualityTierChanged,
    this.onReduceMotionChanged,
    required this.onBackgroundTextureChanged,
    this.onHomeAmbientTintChanged,
    this.onHomeLayoutModeChanged,
    this.onDefaultStartTabChanged,
    this.onMinimalHideTopBarChanged,
    this.onNavLayoutChanged,
  });

  final ValueListenable<AppearancePreferences> preferencesListenable;
  final ValueChanged<VelaAccentPalette> onAccentChanged;
  final ValueChanged<bool> onOledPureBlackChanged;
  final ValueChanged<VelaSurfaceTheme>? onSurfaceThemeChanged;
  final ValueChanged<bool>? onFollowSystemBrightnessChanged;
  final ValueChanged<VisualQualityTier>? onQualityTierChanged;
  final ValueChanged<bool>? onReduceMotionChanged;
  final ValueChanged<HomeBackgroundTexture> onBackgroundTextureChanged;
  final ValueChanged<bool>? onHomeAmbientTintChanged;
  final ValueChanged<HomeLayoutMode>? onHomeLayoutModeChanged;
  final ValueChanged<WorkspaceStartTab>? onDefaultStartTabChanged;
  final ValueChanged<bool>? onMinimalHideTopBarChanged;
  final ValueChanged<WorkspaceNavLayout>? onNavLayoutChanged;

  @override
  Widget build(BuildContext context) {
    final inheritedScope = context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    return ValueListenableBuilder(
      valueListenable: preferencesListenable,
      builder: (context, prefs, _) {
        final tokens = resolveLiveVelaVisualTokens(
          context,
          prefs,
          // Preview the preference locally without overriding runtime motion elsewhere.
          effectiveReduceMotion: inheritedScope?.tokens.reduceMotion,
        );
        final cardColor = tokens.isLight
            ? tokens.surfaceColor
            : tokens.insetSurfaceColor;
        const rowPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 10);
        const switchPadding = EdgeInsets.symmetric(horizontal: 16, vertical: 2);
        return VelaAppearanceScope(
          tokens: tokens,
          child: ControlCenterPanelBody(
            children: [
              ?fontSettings,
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
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            boxShadow: prefs.accent == palette && tokens.isLight
                                ? [
                                    BoxShadow(
                                      color: Color(palette.lightActionArgb)
                                          .withValues(alpha: 0.28),
                                      blurRadius: 6,
                                      offset: const Offset(0, 1),
                                    ),
                                  ]
                                : null,
                          ),
                          child: ChoiceChip(
                            label: SizedBox(
                              width: 16,
                              height: 16,
                              child: prefs.accent == palette
                                  ? Icon(
                                      Icons.check,
                                      color: Color(
                                        computeAccessibleOnAccentArgb(palette.primaryArgb),
                                      ),
                                      size: 16,
                                    )
                                  : null,
                            ),
                            selected: prefs.accent == palette,
                            shape: const RoundedRectangleBorder(
                              borderRadius: VelaVisualTokensFlutterX.controlRadius,
                            ),
                            color: WidgetStatePropertyAll(Color(palette.primaryArgb)),
                            showCheckmark: false,
                            side: tokens.isLight
                                ? BorderSide(
                                    color: prefs.accent == palette
                                        ? Color(palette.lightSubtleBorderArgb)
                                        : tokens.hairlineBorderColor,
                                    width: prefs.accent == palette ? 1.5 : 1,
                                  )
                                : BorderSide(
                                    color: prefs.accent == palette
                                        ? tokens.textPrimaryColor
                                        : tokens.hairlineBorderColor,
                                    width: prefs.accent == palette ? 2 : 1,
                                  ),
                            chipAnimationStyle: controlCenterChipAnimation(tokens),
                            onSelected: (_) => onAccentChanged(palette),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 28),
              const ControlCenterSectionTitle(title: '显示与纹理'),
              ControlCenterGroupedCard(
                color: cardColor,
                borderColor: tokens.hairlineBorderColor,
                children: [
                  if (onSurfaceThemeChanged case final change?)
                    Padding(
                      padding: rowPadding,
                      child: VelaSettingRow(
                        label: '表面主题',
                        control: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final theme in VelaSurfaceTheme.values)
                              _appearanceChip(
                                label: switch (theme) {
                                  VelaSurfaceTheme.chromaticDark => '深色',
                                  VelaSurfaceTheme.chromaticLight => '浅色',
                                  VelaSurfaceTheme.oledBlack => '纯黑',
                                },
                                selected: prefs.surfaceTheme == theme,
                                tokens: tokens,
                                onSelected: () => change(theme),
                              ),
                          ],
                        ),
                      ),
                    )
                  else
                    ControlCenterSwitchRow(
                      label: '纯黑模式',
                      description: '空态和控制中心使用纯黑底色',
                      value: prefs.oledPureBlack,
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: onOledPureBlackChanged,
                    ),
                  if (onFollowSystemBrightnessChanged case final change?)
                    ControlCenterSwitchRow(
                      label: '跟随系统',
                      description: '随系统切换明暗，纯黑主题始终优先',
                      value: prefs.followSystemBrightness,
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: change,
                    ),
                  if (onQualityTierChanged case final change?)
                    Padding(
                      padding: rowPadding,
                      child: VelaSettingRow(
                        label: '视觉画质档位',
                        control: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            for (final tier in VisualQualityTier.values)
                              _appearanceChip(
                                label: switch (tier) {
                                  VisualQualityTier.balanced => '均衡',
                                  VisualQualityTier.cinema => '影院',
                                  VisualQualityTier.lite => '轻快',
                                },
                                selected: prefs.qualityTier == tier,
                                tokens: tokens,
                                onSelected: () => change(tier),
                              ),
                          ],
                        ),
                      ),
                    ),
                  Padding(
                    padding: rowPadding,
                    child: VelaSettingRow(
                      label: '主页背景纹理',
                      description: '开启纯黑主题时隐藏纹理',
                      control: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          for (final texture in HomeBackgroundTexture.values)
                            _appearanceChip(
                              label: texture.displayLabel,
                              selected: prefs.backgroundTexture == texture,
                              tokens: tokens,
                              onSelected: () => onBackgroundTextureChanged(texture),
                            ),
                        ],
                      ),
                    ),
                  ),
                  if (onHomeAmbientTintChanged case final onChanged?)
                    ControlCenterSwitchRow(
                      label: '主页封面环境光微渗色',
                      description: '开启纯黑主题时自动禁用',
                      value: prefs.homeAmbientTintEnabled,
                      enabled: !prefs.oledPureBlack,
                      card: false,
                      contentPadding: switchPadding,
                      onChanged: onChanged,
                    ),
                ],
              ),
              if (onNavLayoutChanged != null ||
                  onHomeLayoutModeChanged != null ||
                  onDefaultStartTabChanged != null ||
                  onMinimalHideTopBarChanged != null) ...[
                const SizedBox(height: 28),
                const ControlCenterSectionTitle(title: '工作台'),
                ControlCenterGroupedCard(
                  color: cardColor,
                  borderColor: tokens.hairlineBorderColor,
                  children: [
                    if (onNavLayoutChanged case final onNavChanged?)
                      Padding(
                        padding: rowPadding,
                        child: VelaSettingRow(
                          label: '导航布局',
                          description: '在左侧窄侧边栏与经典顶部栏之间切换',
                          control: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              _appearanceChip(
                                label: '侧边栏（默认）',
                                selected: prefs.navLayout == WorkspaceNavLayout.sidebar,
                                tokens: tokens,
                                onSelected: () => onNavChanged(WorkspaceNavLayout.sidebar),
                              ),
                              _appearanceChip(
                                label: '顶部栏',
                                selected: prefs.navLayout == WorkspaceNavLayout.topBar,
                                tokens: tokens,
                                onSelected: () => onNavChanged(WorkspaceNavLayout.topBar),
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (onHomeLayoutModeChanged case final onLayoutChanged?)
                      Padding(
                        padding: rowPadding,
                        child: VelaSettingRow(
                          label: '首页布局',
                          description: '在影院焦点与效率平铺之间切换',
                          control: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              _appearanceChip(
                                label: '影院焦点',
                                selected: prefs.homeLayoutMode == HomeLayoutMode.cinemaFocus,
                                tokens: tokens,
                                onSelected: () => onLayoutChanged(HomeLayoutMode.cinemaFocus),
                              ),
                              _appearanceChip(
                                label: '效率平铺',
                                selected:
                                    prefs.homeLayoutMode == HomeLayoutMode.efficiencyGrid,
                                tokens: tokens,
                                onSelected: () =>
                                    onLayoutChanged(HomeLayoutMode.efficiencyGrid),
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (onDefaultStartTabChanged case final onStartTabChanged?)
                      Padding(
                        padding: rowPadding,
                        child: VelaSettingRow(
                          label: '默认启动页',
                          description: '启动后默认进入的工作台页面',
                          control: Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              for (final tab in WorkspaceStartTab.values)
                                _appearanceChip(
                                  label: switch (tab) {
                                    WorkspaceStartTab.home => '首页',
                                    WorkspaceStartTab.discovery => '发现',
                                    WorkspaceStartTab.library => '番剧库',
                                    WorkspaceStartTab.sources => '片源',
                                  },
                                  selected: prefs.defaultStartTab == tab,
                                  tokens: tokens,
                                  onSelected: () => onStartTabChanged(tab),
                                ),
                            ],
                          ),
                        ),
                      ),
                    if (onMinimalHideTopBarChanged case final onHideTopBarChanged?)
                      ControlCenterSwitchRow(
                        label: '极简模式隐藏顶栏',
                        description: '默认隐藏工作台顶栏，悬停顶部边缘时显示',
                        value: prefs.minimalHideTopBar,
                        card: false,
                        contentPadding: switchPadding,
                        onChanged: onHideTopBarChanged,
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _appearanceChip({
    required String label,
    required bool selected,
    required VelaVisualTokens tokens,
    required VoidCallback onSelected,
  }) {
    final badge = tokens.statusColors(tokens.accentColor);
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          color: selected
              ? (tokens.isLight ? tokens.accentTextColor : badge.fg)
              : tokens.textSecondaryColor,
          fontSize: VelaTypographyTokens.body,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
      selected: selected,
      showCheckmark: false,
      shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
      side: tokens.isLight
          ? BorderSide.none
          : BorderSide(
              color: selected ? badge.border : tokens.hairlineBorderColor,
            ),
      chipAnimationStyle: controlCenterChipAnimation(tokens),
      // InkHighlight retains its initial alpha until the pointer leaves.
      // Resolve hover with the current theme even during a stationary click.
      color: WidgetStateProperty.resolveWith((states) {
        if (states.contains(WidgetState.disabled)) return tokens.insetSurfaceColor;
        final fill = states.contains(WidgetState.selected)
            ? (tokens.isLight ? tokens.accentSelectedBgColor : badge.bg)
            : (tokens.isLight ? tokens.insetSurfaceColor : tokens.controlFillColor);
        return states.contains(WidgetState.hovered)
            ? Color.alphaBlend(tokens.accentHoverBgColor, fill)
            : fill;
      }),
      checkmarkColor: badge.fg,
      onSelected: (_) => onSelected(),
    );
  }
}
