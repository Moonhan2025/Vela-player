import 'package:meta/meta.dart';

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

@immutable
final class AppearancePreferences {
  const AppearancePreferences({
    this.accent = VelaAccentPalette.sakuraPink,
    this.oledPureBlack = false,
    this.reduceMotion = false,
  });

  static const int currentSchemaVersion = 1;
  static const AppearancePreferences defaults = AppearancePreferences();

  final VelaAccentPalette accent;
  final bool oledPureBlack;
  final bool reduceMotion;

  AppearancePreferences copyWith({
    VelaAccentPalette? accent,
    bool? oledPureBlack,
    bool? reduceMotion,
  }) {
    return AppearancePreferences(
      accent: accent ?? this.accent,
      oledPureBlack: oledPureBlack ?? this.oledPureBlack,
      reduceMotion: reduceMotion ?? this.reduceMotion,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'accent': accent.storageKey,
    'oledPureBlack': oledPureBlack,
    'reduceMotion': reduceMotion,
  };

  factory AppearancePreferences.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return AppearancePreferences(
      accent: VelaAccentPalette.fromStorage(raw['accent']),
      oledPureBlack: jsonBool(raw['oledPureBlack']) ?? defaults.oledPureBlack,
      reduceMotion: jsonBool(raw['reduceMotion']) ?? defaults.reduceMotion,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AppearancePreferences &&
      accent == other.accent &&
      oledPureBlack == other.oledPureBlack &&
      reduceMotion == other.reduceMotion;

  @override
  int get hashCode => Object.hash(accent, oledPureBlack, reduceMotion);
}

abstract final class VelaTypographyTokens {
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
  static const double fontSizeTitle = VelaTypographyTokens.title;
  static const double fontSizeBody = VelaTypographyTokens.body;
  static const double fontSizeLabel = VelaTypographyTokens.label;
  static const double fontSizeCaption = VelaTypographyTokens.caption;
  static const double radiusCard = 12.0;
  static const double radiusControl = 8.0;
  static const double radiusDialog = 16.0;

  final int accentArgb;
  final int accentSoftArgb;
  final int stageMaskArgb;
  final int surfaceArgb;
  final int insetSurfaceArgb;
  final int hairlineBorderArgb;
  final bool oledPureBlack;
  final bool reduceMotion;

  factory VelaVisualTokens.fromPreferences(AppearancePreferences prefs) {
    final oled = prefs.oledPureBlack;
    return VelaVisualTokens(
      accentArgb: prefs.accent.primaryArgb,
      accentSoftArgb: prefs.accent.softArgb,
      stageMaskArgb: 0xFF0D0D0D,
      surfaceArgb: oled ? 0xFF0B0B0C : 0xFF14161D,
      insetSurfaceArgb: oled ? 0xFF050506 : 0xFF0F1117,
      hairlineBorderArgb: oled ? 0x24FFFFFF : 0x1FFFFFFF,
      oledPureBlack: oled,
      reduceMotion: prefs.reduceMotion,
    );
  }
}
