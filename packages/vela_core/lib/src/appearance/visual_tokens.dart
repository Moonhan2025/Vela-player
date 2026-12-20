import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../config/app_runtime_preferences.dart';
import '../json_fields.dart';

enum VelaAccentPalette {
  sakuraPink('sakura_pink', '樱粉（默认）', 0xFFFB7299, 0xFFFF9DB8),
  skyCyan('sky_cyan', '晴空青', 0xFF00AEEC, 0xFF56CCF2),
  indigoViolet('indigo_violet', '星夜紫', 0xFF7C8CFF, 0xFFA5B4FC),
  emeraldMint('emerald_mint', '翡翠青', 0xFF2DD4BF, 0xFF5EEAD4),
  amberGold('amber_gold', '琥珀金', 0xFFF59E0B, 0xFFFBBF24),
  coralOrange('coral_orange', '珊瑚橙', 0xFFFF6B57, 0xFFFF9687);

  const VelaAccentPalette(
    this.storageKey,
    this.displayLabel,
    this.primaryArgb,
    this.softArgb,
  );

  final String storageKey;
  final String displayLabel;
  final int primaryArgb;
  final int softArgb;

  static VelaAccentPalette fromStorage(Object? raw) {
    for (final palette in values) {
      if (palette.storageKey == raw) return palette;
    }
    return sakuraPink;
  }
}

enum HomeBackgroundTexture {
  precisionGrid('precision_grid', '精密微纹'),
  pure('pure', '纯净');

  const HomeBackgroundTexture(this.storageKey, this.displayLabel);

  final String storageKey;
  final String displayLabel;

  static HomeBackgroundTexture fromStorage(Object? raw) {
    for (final texture in values) {
      if (texture.storageKey == raw) return texture;
    }
    return precisionGrid;
  }
}

enum HomeLayoutMode { cinemaFocus, efficiencyGrid }

enum WorkspaceStartTab { home, discovery, library, sources }

enum WorkspaceNavLayout { sidebar, topBar }

@immutable
final class AppearancePreferences {
  const AppearancePreferences({
    this.accent = VelaAccentPalette.sakuraPink,
    this.oledPureBlack = false,
    this.reduceMotion = false,
    this.backgroundTexture = HomeBackgroundTexture.precisionGrid,
    this.homeAmbientTintEnabled = true,
    this.homeLayoutMode = HomeLayoutMode.cinemaFocus,
    this.defaultStartTab = WorkspaceStartTab.home,
    this.minimalHideTopBar = false,
    this.navLayout = WorkspaceNavLayout.sidebar,
  });

  static const int currentSchemaVersion = 1;
  static const AppearancePreferences defaults = AppearancePreferences();

  final VelaAccentPalette accent;
  final bool oledPureBlack;
  final bool reduceMotion;
  final HomeBackgroundTexture backgroundTexture;
  final bool homeAmbientTintEnabled;
  final HomeLayoutMode homeLayoutMode;
  final WorkspaceStartTab defaultStartTab;
  final bool minimalHideTopBar;
  final WorkspaceNavLayout navLayout;

  bool get effectiveHomeAmbientTint => homeAmbientTintEnabled && !oledPureBlack;

  AppearancePreferences copyWith({
    VelaAccentPalette? accent,
    bool? oledPureBlack,
    bool? reduceMotion,
    HomeBackgroundTexture? backgroundTexture,
    bool? homeAmbientTintEnabled,
    HomeLayoutMode? homeLayoutMode,
    WorkspaceStartTab? defaultStartTab,
    bool? minimalHideTopBar,
    WorkspaceNavLayout? navLayout,
  }) {
    return AppearancePreferences(
      accent: accent ?? this.accent,
      oledPureBlack: oledPureBlack ?? this.oledPureBlack,
      reduceMotion: reduceMotion ?? this.reduceMotion,
      backgroundTexture: backgroundTexture ?? this.backgroundTexture,
      homeAmbientTintEnabled: homeAmbientTintEnabled ?? this.homeAmbientTintEnabled,
      homeLayoutMode: homeLayoutMode ?? this.homeLayoutMode,
      defaultStartTab: defaultStartTab ?? this.defaultStartTab,
      minimalHideTopBar: minimalHideTopBar ?? this.minimalHideTopBar,
      navLayout: navLayout ?? this.navLayout,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'accent': accent.storageKey,
    'oledPureBlack': oledPureBlack,
    'reduceMotion': reduceMotion,
    'backgroundTexture': backgroundTexture.storageKey,
    'homeAmbientTintEnabled': homeAmbientTintEnabled,
    'homeLayoutMode': homeLayoutMode.name,
    'defaultStartTab': defaultStartTab.name,
    'minimalHideTopBar': minimalHideTopBar,
    'navLayout': navLayout.name,
  };

  factory AppearancePreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return AppearancePreferences(
      accent: VelaAccentPalette.fromStorage(raw['accent']),
      homeLayoutMode: jsonEnum(raw['homeLayoutMode'], HomeLayoutMode.values) ??
          defaults.homeLayoutMode,
      defaultStartTab: jsonEnum(raw['defaultStartTab'], WorkspaceStartTab.values) ??
          defaults.defaultStartTab,
      minimalHideTopBar: jsonBool(raw['minimalHideTopBar']) ?? defaults.minimalHideTopBar,
      navLayout: jsonEnum(raw['navLayout'], WorkspaceNavLayout.values) ??
          defaults.navLayout,
      oledPureBlack: jsonBool(raw['oledPureBlack']) ?? defaults.oledPureBlack,
      reduceMotion: jsonBool(raw['reduceMotion']) ?? defaults.reduceMotion,
      backgroundTexture: HomeBackgroundTexture.fromStorage(
        raw['backgroundTexture'],
      ),
      homeAmbientTintEnabled:
          jsonBool(raw['homeAmbientTintEnabled']) ?? defaults.homeAmbientTintEnabled,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppearancePreferences &&
      accent == other.accent &&
      oledPureBlack == other.oledPureBlack &&
      reduceMotion == other.reduceMotion &&
      backgroundTexture == other.backgroundTexture &&
      homeLayoutMode == other.homeLayoutMode &&
      defaultStartTab == other.defaultStartTab &&
      minimalHideTopBar == other.minimalHideTopBar &&
      navLayout == other.navLayout &&
      homeAmbientTintEnabled == other.homeAmbientTintEnabled;

  @override
  int get hashCode => Object.hash(
    accent,
    oledPureBlack,
    reduceMotion,
    backgroundTexture,
    homeLayoutMode,
    defaultStartTab,
    minimalHideTopBar,
    navLayout,
    homeAmbientTintEnabled,
  );
}

abstract final class VelaTypographyTokens {
  static const double heroDisplay = 24.0;
  static const double display = 18.0;
  static const double title = 14.0;
  static const double body = 13.0;
  static const double label = 12.0;
  static const double caption = 11.0;
}

@immutable
final class VelaVisualTokens {
  const VelaVisualTokens({
    required this.accentArgb,
    required this.accentSoftArgb,
    required int stageMaskArgb,
    required this.surfaceArgb,
    required this.insetSurfaceArgb,
    required this.hairlineBorderArgb,
    required this.oledPureBlack,
    required this.reduceMotion,
  }) : stageMaskArgb = oledPureBlack
           ? 0xFF000000
           : 0xFF000000 | (stageMaskArgb & 0x00FFFFFF);

  static const double fontSizeDisplay = VelaTypographyTokens.display;
  static const double fontSizeHeroDisplay = VelaTypographyTokens.heroDisplay;
  static const double fontSizeTitle = VelaTypographyTokens.title;
  static const double fontSizeBody = VelaTypographyTokens.body;
  static const double fontSizeLabel = VelaTypographyTokens.label;
  static const double fontSizeCaption = VelaTypographyTokens.caption;
  static const double radiusCard = 14.0;
  static const double radiusPoster = 16.0;
  static const double radiusBadge = 8.0;
  static const double radiusControl = 10.0;
  static const double radiusDialog = 18.0;
  static const double radiusStage = 18.0;

  final int accentArgb;
  int get onAccentArgb => computeAccessibleOnAccentArgb(accentArgb);
  final int accentSoftArgb;
  final int stageMaskArgb;
  final int surfaceArgb;
  final int insetSurfaceArgb;
  final int hairlineBorderArgb;
  final bool oledPureBlack;
  final bool reduceMotion;

  factory VelaVisualTokens.fromPreferences(
    AppearancePreferences prefs, {
    AppRuntimePreferences? runtimePreferences,
    bool? effectiveReduceMotion,
  }) {
    final oled = prefs.oledPureBlack;
    return VelaVisualTokens(
      accentArgb: prefs.accent.primaryArgb,
      accentSoftArgb: prefs.accent.softArgb,
      stageMaskArgb: 0xFF0D0D0D,
      surfaceArgb: oled ? 0xFF0B0B0C : 0xFF14161D,
      insetSurfaceArgb: oled ? 0xFF050506 : 0xFF0F1117,
      hairlineBorderArgb: oled ? 0x24FFFFFF : 0x1FFFFFFF,
      oledPureBlack: oled,
      reduceMotion: effectiveReduceMotion ??
          runtimePreferences?.effectiveReduceMotion ??
          prefs.reduceMotion,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is VelaVisualTokens &&
      accentArgb == other.accentArgb &&
      accentSoftArgb == other.accentSoftArgb &&
      stageMaskArgb == other.stageMaskArgb &&
      surfaceArgb == other.surfaceArgb &&
      insetSurfaceArgb == other.insetSurfaceArgb &&
      hairlineBorderArgb == other.hairlineBorderArgb &&
      oledPureBlack == other.oledPureBlack &&
      reduceMotion == other.reduceMotion;

  @override
  int get hashCode => Object.hash(
    accentArgb,
    accentSoftArgb,
    stageMaskArgb,
    surfaceArgb,
    insetSurfaceArgb,
    hairlineBorderArgb,
    oledPureBlack,
    reduceMotion,
  );
}

/// WCAG relative luminance of opaque sRGB. Composite translucent inputs first.
double wcagRelativeLuminance(int argb) {
  double linear(int shift) {
    final channel = ((argb >> shift) & 255) / 255;
    return channel <= 0.04045
        ? channel / 12.92
        : math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
  }
  return 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0);
}

double wcagContrastRatio(int a, int b) {
  final x = wcagRelativeLuminance(a);
  final y = wcagRelativeLuminance(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

int computeAccessibleOnAccentArgb(int accentArgb) {
  final luminance = wcagRelativeLuminance(accentArgb) + 0.05;
  return luminance / 0.05 >= 1.05 / luminance ? 0xFF000000 : 0xFFFFFFFF;
}
