import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../config/app_runtime_preferences.dart';
import '../json_fields.dart';
import 'oklch_color.dart';

enum VelaSurfaceTheme { chromaticDark, chromaticLight, oledBlack }

/// Rendering policy for consumers. Only cinema animates the ambient palette.
enum VisualQualityTier { balanced, cinema, lite }

enum VelaAccentPalette {
  sakuraPink(
    'sakura_pink',
    '樱粉（默认）',
    0xFFFB7299,
    0xFFFF9DB8,
    lightActionArgb: 0xFFD63168,
    lightTextArgb: 0xFFB52355,
    lightSelectedBgArgb: 0xFFFDE8EF,
    lightHoverBgArgb: 0xFFFFF1F5,
    lightSubtleBorderArgb: 0xFFF5BED0,
  ),
  skyCyan(
    'sky_cyan',
    '晴空青',
    0xFF00AEEC,
    0xFF56CCF2,
    lightActionArgb: 0xFF0076B6,
    lightTextArgb: 0xFF005D91,
    lightSelectedBgArgb: 0xFFE8F5FD,
    lightHoverBgArgb: 0xFFF2FAFE,
    lightSubtleBorderArgb: 0xFFB6E0F7,
  ),
  indigoViolet(
    'indigo_violet',
    '星夜紫',
    0xFF7C8CFF,
    0xFFA5B4FC,
    lightActionArgb: 0xFF4F56D9,
    lightTextArgb: 0xFF3E44B8,
    lightSelectedBgArgb: 0xFFEEF0FF,
    lightHoverBgArgb: 0xFFF6F7FF,
    lightSubtleBorderArgb: 0xFFC9CFFA,
  ),
  emeraldMint(
    'emerald_mint',
    '翡翠青',
    0xFF2DD4BF,
    0xFF5EEAD4,
    lightActionArgb: 0xFF0D7A6E,
    lightTextArgb: 0xFF096157,
    lightSelectedBgArgb: 0xFFE6F7F4,
    lightHoverBgArgb: 0xFFF2FBF9,
    lightSubtleBorderArgb: 0xFFB0E4DC,
  ),
  amberGold(
    'amber_gold',
    '琥珀金',
    0xFFF59E0B,
    0xFFFBBF24,
    lightActionArgb: 0xFFB45309,
    lightTextArgb: 0xFF92400E,
    lightSelectedBgArgb: 0xFFFEF3E2,
    lightHoverBgArgb: 0xFFFFF9F0,
    lightSubtleBorderArgb: 0xFFF6D5A3,
  ),
  coralOrange(
    'coral_orange',
    '珊瑚橙',
    0xFFFF6B57,
    0xFFFF9687,
    lightActionArgb: 0xFFC93B2B,
    lightTextArgb: 0xFFA82D1F,
    lightSelectedBgArgb: 0xFFFDECE9,
    lightHoverBgArgb: 0xFFFFF5F3,
    lightSubtleBorderArgb: 0xFFF5C2BA,
  );

  const VelaAccentPalette(
    this.storageKey,
    this.displayLabel,
    this.primaryArgb,
    this.softArgb, {
    required this.lightActionArgb,
    required this.lightTextArgb,
    required this.lightSelectedBgArgb,
    required this.lightHoverBgArgb,
    required this.lightSubtleBorderArgb,
  });

  final String storageKey;
  final String displayLabel;
  final int primaryArgb;
  final int softArgb;
  final int lightActionArgb;
  final int lightTextArgb;
  final int lightSelectedBgArgb;
  final int lightHoverBgArgb;
  final int lightSubtleBorderArgb;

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
    bool oledPureBlack = false,
    VelaSurfaceTheme? surfaceTheme,
    this.followSystemBrightness = false,
    this.qualityTier = VisualQualityTier.balanced,
    this.reduceMotion = false,
    this.backgroundTexture = HomeBackgroundTexture.precisionGrid,
    this.homeAmbientTintEnabled = true,
    this.homeLayoutMode = HomeLayoutMode.cinemaFocus,
    this.defaultStartTab = WorkspaceStartTab.home,
    this.minimalHideTopBar = false,
    this.navLayout = WorkspaceNavLayout.sidebar,
  }) : surfaceTheme =
           surfaceTheme ??
           (oledPureBlack
               ? VelaSurfaceTheme.oledBlack
               : VelaSurfaceTheme.chromaticDark);

  static const int currentSchemaVersion = 1;
  static const AppearancePreferences defaults = AppearancePreferences();

  final VelaAccentPalette accent;
  final VelaSurfaceTheme surfaceTheme;
  final bool followSystemBrightness;
  final VisualQualityTier qualityTier;
  final bool reduceMotion;
  final HomeBackgroundTexture backgroundTexture;
  final bool homeAmbientTintEnabled;
  final HomeLayoutMode homeLayoutMode;
  final WorkspaceStartTab defaultStartTab;
  final bool minimalHideTopBar;
  final WorkspaceNavLayout navLayout;

  bool get oledPureBlack => surfaceTheme == VelaSurfaceTheme.oledBlack;
  bool get effectiveHomeAmbientTint => homeAmbientTintEnabled && !oledPureBlack;

  /// System brightness is transient. Persist only the user's explicit choice.
  VelaSurfaceTheme resolveSurfaceTheme({bool? systemIsDark}) {
    if (oledPureBlack || !followSystemBrightness || systemIsDark == null) {
      return surfaceTheme;
    }
    return systemIsDark
        ? VelaSurfaceTheme.chromaticDark
        : VelaSurfaceTheme.chromaticLight;
  }

  AppearancePreferences copyWith({
    VelaAccentPalette? accent,
    bool? oledPureBlack,
    VelaSurfaceTheme? surfaceTheme,
    bool? followSystemBrightness,
    VisualQualityTier? qualityTier,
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
      surfaceTheme:
          surfaceTheme ??
          switch (oledPureBlack) {
            true => VelaSurfaceTheme.oledBlack,
            false when this.oledPureBlack => VelaSurfaceTheme.chromaticDark,
            _ => this.surfaceTheme,
          },
      followSystemBrightness:
          followSystemBrightness ?? this.followSystemBrightness,
      qualityTier: qualityTier ?? this.qualityTier,
      reduceMotion: reduceMotion ?? this.reduceMotion,
      backgroundTexture: backgroundTexture ?? this.backgroundTexture,
      homeAmbientTintEnabled:
          homeAmbientTintEnabled ?? this.homeAmbientTintEnabled,
      homeLayoutMode: homeLayoutMode ?? this.homeLayoutMode,
      defaultStartTab: defaultStartTab ?? this.defaultStartTab,
      minimalHideTopBar: minimalHideTopBar ?? this.minimalHideTopBar,
      navLayout: navLayout ?? this.navLayout,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'accent': accent.storageKey,
    'oledPureBlack': oledPureBlack,
    'surfaceTheme': surfaceTheme.name,
    'followSystemBrightness': followSystemBrightness,
    'qualityTier': qualityTier.name,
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
      surfaceTheme: jsonEnum(raw['surfaceTheme'], VelaSurfaceTheme.values),
      followSystemBrightness:
          jsonBool(raw['followSystemBrightness']) ??
          defaults.followSystemBrightness,
      qualityTier:
          jsonEnum(raw['qualityTier'], VisualQualityTier.values) ??
          defaults.qualityTier,
      homeLayoutMode:
          jsonEnum(raw['homeLayoutMode'], HomeLayoutMode.values) ??
          defaults.homeLayoutMode,
      defaultStartTab:
          jsonEnum(raw['defaultStartTab'], WorkspaceStartTab.values) ??
          defaults.defaultStartTab,
      minimalHideTopBar:
          jsonBool(raw['minimalHideTopBar']) ?? defaults.minimalHideTopBar,
      navLayout:
          jsonEnum(raw['navLayout'], WorkspaceNavLayout.values) ??
          defaults.navLayout,
      oledPureBlack: jsonBool(raw['oledPureBlack']) ?? defaults.oledPureBlack,
      reduceMotion: jsonBool(raw['reduceMotion']) ?? defaults.reduceMotion,
      backgroundTexture: HomeBackgroundTexture.fromStorage(
        raw['backgroundTexture'],
      ),
      homeAmbientTintEnabled:
          jsonBool(raw['homeAmbientTintEnabled']) ??
          defaults.homeAmbientTintEnabled,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppearancePreferences &&
      accent == other.accent &&
      surfaceTheme == other.surfaceTheme &&
      followSystemBrightness == other.followSystemBrightness &&
      qualityTier == other.qualityTier &&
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
    surfaceTheme,
    followSystemBrightness,
    qualityTier,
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
    bool isLight = false,
    this.qualityTier = VisualQualityTier.balanced,
  }) : isLight = !oledPureBlack && isLight,
       stageMaskArgb = oledPureBlack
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
  final bool isLight;
  final VisualQualityTier qualityTier;

  int get canvasArgb => oledPureBlack
      ? 0xFF000000
      : isLight
      ? 0xFFF7F8FA
      : 0xFF0D0D0D;
  int get sidebarSurfaceArgb => isLight ? 0xFFFCFCFD : insetSurfaceArgb;
  int get elevatedSurfaceArgb => isLight
      ? 0xFFFFFFFF
      : oledPureBlack
      ? 0xFF151517
      : 0xFF20232C;
  int get textPrimaryArgb => isLight ? 0xFF191B26 : 0xFFF8F8FC;
  int get textSecondaryArgb => isLight ? 0xFF525866 : 0xFFCED2DE;
  // Slightly darker than #697080 (4.47:1 on #F2F3F6) to keep WCAG AA >= 4.5:1
  // across insetSurfaceArgb and all light ambient blobs.
  int get textMutedArgb => isLight ? 0xFF666D7D : 0xFFA2A9BC;
  int get specularHighlightArgb => isLight ? 0x80FFFFFF : 0x40FFFFFF;
  int get cardInnerBorderArgb => isLight ? 0x12191B26 : 0x26FFFFFF;
  int get shadowTintArgb => isLight ? 0x0F000000 : 0x66000000;

  VelaAccentPalette? get _matchedAccentPalette {
    final opaque = 0xFF000000 | (accentArgb & 0x00FFFFFF);
    for (final palette in VelaAccentPalette.values) {
      if (palette.primaryArgb == opaque) return palette;
    }
    return null;
  }

  /// Primary CTA fill: accessible saturated ramp in light mode (white text
  /// WCAG AA >= 4.5:1), raw [accentArgb] in dark/OLED modes.
  int get actionAccentArgb {
    if (!isLight) return accentArgb;
    final palette = _matchedAccentPalette;
    if (palette != null) return palette.lightActionArgb;
    return _deriveLightActionArgb(accentArgb);
  }

  /// Foreground ink on [actionAccentArgb]. Always `0xFFFFFFFF` for all 6 light
  /// palettes; matches [onAccentArgb] in dark/OLED modes.
  int get onActionAccentArgb =>
      isLight ? computeAccessibleOnAccentArgb(actionAccentArgb) : onAccentArgb;

  /// Readable accent ink on light surfaces, inset fills, and [accentSelectedBgArgb].
  int get accentTextArgb {
    if (!isLight) return accentArgb;
    final palette = _matchedAccentPalette;
    if (palette != null) return palette.lightTextArgb;
    return _deriveLightTextArgb(
      accentArgb,
      selectedBgArgb: accentSelectedBgArgb,
      insetBgArgb: insetSurfaceArgb,
    );
  }

  /// Selected / active pastel wash in light mode; ~16% accent tint in dark/OLED.
  int get accentSelectedBgArgb {
    if (!isLight) return (0x29 << 24) | (accentArgb & 0x00FFFFFF);
    final palette = _matchedAccentPalette;
    if (palette != null) return palette.lightSelectedBgArgb;
    final o = OklchColor.fromArgb(accentArgb);
    return OklchColor(0.950, math.min(o.c * 0.25, 0.028), o.h).toArgb();
  }

  /// Ultra-light hover tint in light mode; ~10% accent tint in dark/OLED.
  int get accentHoverBgArgb {
    if (!isLight) return (0x1A << 24) | (accentArgb & 0x00FFFFFF);
    final palette = _matchedAccentPalette;
    if (palette != null) return palette.lightHoverBgArgb;
    final o = OklchColor.fromArgb(accentArgb);
    return OklchColor(0.974, math.min(o.c * 0.16, 0.018), o.h).toArgb();
  }

  /// Delicate pastel border in light mode; ~32% accent border in dark/OLED.
  int get accentSubtleBorderArgb {
    if (!isLight) return (0x52 << 24) | (accentArgb & 0x00FFFFFF);
    final palette = _matchedAccentPalette;
    if (palette != null) return palette.lightSubtleBorderArgb;
    final o = OklchColor.fromArgb(accentArgb);
    return OklchColor(0.845, math.min(o.c * 0.45, 0.062), o.h).toArgb();
  }

  static int _deriveLightActionArgb(int argb) {
    final o = OklchColor.fromArgb(argb);
    final maxChroma = math.min(o.c, 0.18);
    for (var l = math.min(o.l, 0.54); l >= 0.20; l -= 0.02) {
      final candidate = OklchColor(l, math.min(maxChroma, l * 0.45), o.h)
          .toArgb();
      if (wcagContrastRatio(candidate, 0xFFFFFFFF) >= 4.7 &&
          computeAccessibleOnAccentArgb(candidate) == 0xFFFFFFFF) {
        return candidate;
      }
    }
    return 0xFF191B26;
  }

  static int _deriveLightTextArgb(
    int argb, {
    required int selectedBgArgb,
    required int insetBgArgb,
  }) {
    final o = OklchColor.fromArgb(argb);
    final maxChroma = math.min(o.c, 0.18);
    for (var l = math.min(o.l, 0.46); l >= 0.18; l -= 0.02) {
      final candidate = OklchColor(l, math.min(maxChroma, l * 0.42), o.h)
          .toArgb();
      if (wcagContrastRatio(candidate, 0xFFFFFFFF) >= 5.5 &&
          wcagContrastRatio(candidate, selectedBgArgb) >= 4.8 &&
          wcagContrastRatio(candidate, insetBgArgb) >= 4.8) {
        return candidate;
      }
    }
    return 0xFF191B26;
  }

  /// Three opaque stops in paint order. Light stops stay airy (L 0.95–0.97,
  /// C 0.015–0.022 after 8-bit sRGB rounding) to whisper rather than dye.
  List<int> get ambientBlobColors {
    if (oledPureBlack) return const [];
    final h = OklchColor.fromArgb(accentArgb).h;
    return List.unmodifiable(
      isLight
          ? [
              OklchColor(0.964, 0.019, h).toArgb(),
              OklchColor(0.960, 0.018, h - 55).toArgb(),
              OklchColor(0.962, 0.017, h - 115).toArgb(),
            ]
          : [
              OklchColor(0.300, 0.078, h - 12).toArgb(),
              OklchColor(0.252, 0.080, h - 82).toArgb(),
              OklchColor(0.280, 0.044, h - 168).toArgb(),
            ],
    );
  }

  factory VelaVisualTokens.fromPreferences(
    AppearancePreferences prefs, {
    AppRuntimePreferences? runtimePreferences,
    bool? effectiveReduceMotion,
    bool? systemIsDark,
  }) {
    final oled = prefs.oledPureBlack;
    final light =
        prefs.resolveSurfaceTheme(systemIsDark: systemIsDark) ==
        VelaSurfaceTheme.chromaticLight;
    return VelaVisualTokens(
      isLight: light,
      qualityTier: prefs.qualityTier,
      accentArgb: prefs.accent.primaryArgb,
      accentSoftArgb: prefs.accent.softArgb,
      stageMaskArgb: light ? 0xFFF7F8FA : 0xFF0D0D0D,
      surfaceArgb: light
          ? 0xFFFFFFFF
          : oled
          ? 0xFF0B0B0C
          : 0xFF14161D,
      insetSurfaceArgb: light
          ? 0xFFF2F3F6
          : oled
          ? 0xFF050506
          : 0xFF0F1117,
      hairlineBorderArgb: light
          ? 0x14191B26
          : oled
          ? 0x24FFFFFF
          : 0x1FFFFFFF,
      oledPureBlack: oled,
      reduceMotion:
          effectiveReduceMotion ??
          runtimePreferences?.effectiveReduceMotion ??
          prefs.reduceMotion,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is VelaVisualTokens &&
      isLight == other.isLight &&
      qualityTier == other.qualityTier &&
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
    isLight,
    qualityTier,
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
  double linear(int shift) => OklchColor.linearChannel((argb >> shift) & 255);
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
