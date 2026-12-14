import 'dart:math' as math;
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

/// Outline treatment for Flutter-rendered danmaku, mirroring Bilibili's
/// 「重墨 / 描边 / 45°投影」 presets plus an explicit no-outline option.
enum DanmakuStrokeStyle { heavy, outline, shadow45, none }

/// Desktop-only choices shared by the legacy OSD and Flutter painter.
typedef DanmakuPresentationStyle = ({
  double scrollSpeed,
  bool scaleWithScreen,
  bool avoidSubtitles,
  String fontFamily,
  DanmakuStrokeStyle strokeStyle,
});

const defaultDanmakuPresentationStyle = (
  scrollSpeed: 1.0,
  scaleWithScreen: true,
  avoidSubtitles: false,
  fontFamily: 'Microsoft YaHei',
  strokeStyle: DanmakuStrokeStyle.outline,
);

/// Default user preferences for M3 inline interaction & HDR adaptive dimming.
const bool defaultDanmakuInlineInteractionEnabled = true;
const bool defaultDanmakuHdrAdaptiveEnabled = false;
const double defaultDanmakuHdrAdaptiveStrength = 0.5;

/// Immutable user presentation preferences for inline danmaku interaction and
/// HDR optical brightness adaptation.
///
/// Never persists runtime display hardware state ([DisplayHdrState]).
@immutable
final class DanmakuPresentationExtension {
  const DanmakuPresentationExtension({
    this.inlineInteractionEnabled = defaultDanmakuInlineInteractionEnabled,
    this.hdrAdaptiveEnabled = defaultDanmakuHdrAdaptiveEnabled,
    double hdrAdaptiveStrength = defaultDanmakuHdrAdaptiveStrength,
  }) : hdrAdaptiveStrength =
           hdrAdaptiveStrength != hdrAdaptiveStrength
               ? defaultDanmakuHdrAdaptiveStrength
               : hdrAdaptiveStrength < 0.0
               ? 0.0
               : hdrAdaptiveStrength > 1.0
               ? 1.0
               : hdrAdaptiveStrength;

  static const DanmakuPresentationExtension defaults =
      DanmakuPresentationExtension();

  final bool inlineInteractionEnabled;
  final bool hdrAdaptiveEnabled;
  final double hdrAdaptiveStrength;

  DanmakuPresentationExtension copyWith({
    bool? inlineInteractionEnabled,
    bool? hdrAdaptiveEnabled,
    double? hdrAdaptiveStrength,
  }) {
    return DanmakuPresentationExtension(
      inlineInteractionEnabled:
          inlineInteractionEnabled ?? this.inlineInteractionEnabled,
      hdrAdaptiveEnabled: hdrAdaptiveEnabled ?? this.hdrAdaptiveEnabled,
      hdrAdaptiveStrength: hdrAdaptiveStrength ?? this.hdrAdaptiveStrength,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'inlineInteractionEnabled': inlineInteractionEnabled,
    'hdrAdaptiveEnabled': hdrAdaptiveEnabled,
    'hdrAdaptiveStrength': hdrAdaptiveStrength,
  };

  factory DanmakuPresentationExtension.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    final rawInline = raw['inlineInteractionEnabled'];
    final rawHdrEnabled = raw['hdrAdaptiveEnabled'];
    final rawStrength = raw['hdrAdaptiveStrength'];
    final strength = rawStrength is num && rawStrength.isFinite
        ? rawStrength.toDouble().clamp(0.0, 1.0)
        : defaultDanmakuHdrAdaptiveStrength;
    return DanmakuPresentationExtension(
      inlineInteractionEnabled:
          rawInline is bool ? rawInline : defaultDanmakuInlineInteractionEnabled,
      hdrAdaptiveEnabled:
          rawHdrEnabled is bool
              ? rawHdrEnabled
              : defaultDanmakuHdrAdaptiveEnabled,
      hdrAdaptiveStrength: strength,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is DanmakuPresentationExtension &&
      inlineInteractionEnabled == other.inlineInteractionEnabled &&
      hdrAdaptiveEnabled == other.hdrAdaptiveEnabled &&
      hdrAdaptiveStrength == other.hdrAdaptiveStrength;

  @override
  int get hashCode => Object.hash(
    inlineInteractionEnabled,
    hdrAdaptiveEnabled,
    hdrAdaptiveStrength,
  );
}

/// Pure linear-RGB color adaptation for danmaku on HDR displays (§4.6).
///
/// Guarantees bit-exact identity (`maxAbsDiff == 0`) whenever adaptive mode is
/// inactive (`displayHdrState != DisplayHdrState.hdr`, disabled, or strength <= 0).
abstract final class DanmakuHdrColorAdapter {
  static const double _maxLinearAttenuation = 0.62;

  /// Clamps [strength] safely into `[0.0, 1.0]`, returning `0.0` for non-finite
  /// inputs.
  static double clampStrength(double strength) {
    if (!strength.isFinite || strength <= 0.0) return 0.0;
    if (strength >= 1.0) return 1.0;
    return strength;
  }

  /// Returns `true` strictly when the display is in HDR mode, adaptation is
  /// enabled, and [hdrAdaptiveStrength] is finite and positive.
  static bool isAdaptiveActive({
    required DisplayHdrState displayHdrState,
    required bool hdrAdaptiveEnabled,
    required double hdrAdaptiveStrength,
  }) {
    return displayHdrState == DisplayHdrState.hdr &&
        hdrAdaptiveEnabled &&
        hdrAdaptiveStrength.isFinite &&
        hdrAdaptiveStrength > 0.0;
  }

  /// Quantized strength key (`0` when inactive, `1..100` when active) used to
  /// key sprite caches cleanly across `SDR <-> HDR` transitions.
  static int quantizeStrength({
    required DisplayHdrState displayHdrState,
    required bool hdrAdaptiveEnabled,
    required double hdrAdaptiveStrength,
  }) {
    if (!isAdaptiveActive(
      displayHdrState: displayHdrState,
      hdrAdaptiveEnabled: hdrAdaptiveEnabled,
      hdrAdaptiveStrength: hdrAdaptiveStrength,
    )) {
      return 0;
    }
    final clamped = clampStrength(hdrAdaptiveStrength);
    return (clamped * 100.0).round().clamp(1, 100);
  }

  /// IEC 61966-2-1 sRGB EOTF (`[0.0, 1.0]` -> linear `[0.0, 1.0]`).
  static double srgbChannelToLinear(double c) {
    if (c <= 0.0) return 0.0;
    if (c >= 1.0) return 1.0;
    return c <= 0.04045
        ? c / 12.92
        : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
  }

  /// IEC 61966-2-1 sRGB OETF (linear `[0.0, 1.0]` -> sRGB `[0.0, 1.0]`).
  static double linearToSrgbChannel(double l) {
    if (l <= 0.0) return 0.0;
    if (l >= 1.0) return 1.0;
    return l <= 0.0031308
        ? 12.92 * l
        : (1.055 * math.pow(l, 1.0 / 2.4).toDouble() - 0.055);
  }

  /// Rec.709 relative luminance in linear RGB space.
  static double relativeLuminanceLinear(double r, double g, double b) =>
      0.2126 * r + 0.7152 * g + 0.0722 * b;

  /// Adapts a packed 32-bit ARGB color for HDR comfort without altering alpha
  /// or hue ratios.
  ///
  /// When adaptive mode is inactive, returns `argb & 0xFFFFFFFF` untouched with
  /// zero floating-point operations. Pure black (`R == 0 && G == 0 && B == 0`)
  /// always stays `0`.
  static int adaptArgb(
    int argb, {
    required DisplayHdrState displayHdrState,
    required bool hdrAdaptiveEnabled,
    required double hdrAdaptiveStrength,
  }) {
    final raw = argb & 0xFFFFFFFF;
    if (!isAdaptiveActive(
      displayHdrState: displayHdrState,
      hdrAdaptiveEnabled: hdrAdaptiveEnabled,
      hdrAdaptiveStrength: hdrAdaptiveStrength,
    )) {
      return raw;
    }

    final a = (raw >>> 24) & 0xFF;
    final r8 = (raw >>> 16) & 0xFF;
    final g8 = (raw >>> 8) & 0xFF;
    final b8 = raw & 0xFF;
    if (r8 == 0 && g8 == 0 && b8 == 0) {
      return raw;
    }

    final strength = clampStrength(hdrAdaptiveStrength);
    final lr = srgbChannelToLinear(r8 / 255.0);
    final lg = srgbChannelToLinear(g8 / 255.0);
    final lb = srgbChannelToLinear(b8 / 255.0);

    final lum = relativeLuminanceLinear(lr, lg, lb);
    final peak = math.max(lr, math.max(lg, lb));
    final drive = (0.45 * lum + 0.55 * peak).clamp(0.0, 1.0);
    final protectionWeight = 0.25 + 0.75 * math.sqrt(drive);
    final scale = (1.0 - strength * _maxLinearAttenuation * protectionWeight)
        .clamp(0.0, 1.0);

    final outR = (linearToSrgbChannel(lr * scale) * 255.0).round().clamp(0, 255);
    final outG = (linearToSrgbChannel(lg * scale) * 255.0).round().clamp(0, 255);
    final outB = (linearToSrgbChannel(lb * scale) * 255.0).round().clamp(0, 255);

    return (a << 24) | (outR << 16) | (outG << 8) | outB;
  }

  /// Adapts a Flutter [Color]. Returns the exact [color] instance untouched when
  /// adaptive mode is inactive.
  static Color adaptColor(
    Color color, {
    required DisplayHdrState displayHdrState,
    required bool hdrAdaptiveEnabled,
    required double hdrAdaptiveStrength,
  }) {
    if (!isAdaptiveActive(
      displayHdrState: displayHdrState,
      hdrAdaptiveEnabled: hdrAdaptiveEnabled,
      hdrAdaptiveStrength: hdrAdaptiveStrength,
    )) {
      return color;
    }
    final origArgb = color.toARGB32();
    final adaptedArgb = adaptArgb(
      origArgb,
      displayHdrState: displayHdrState,
      hdrAdaptiveEnabled: hdrAdaptiveEnabled,
      hdrAdaptiveStrength: hdrAdaptiveStrength,
    );
    return adaptedArgb == origArgb ? color : Color(adaptedArgb);
  }
}
