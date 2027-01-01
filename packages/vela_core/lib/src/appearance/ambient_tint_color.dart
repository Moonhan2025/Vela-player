import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

/// Clamped HSL ambient tint bounds so dark or muted covers still produce a
/// perceptible yet refined ambient glow on `#0D0D0D`.
@immutable
final class HomeAmbientGlowPalette {
  const HomeAmbientGlowPalette({
    required this.hasCoverTint,
    required this.primaryGlowArgb,
    required this.secondaryGlowArgb,
    required this.bottomEdgeGlowArgb,
    required this.matrixAccentTintArgb,
  });

  /// True only when the switch is ON and a valid cover tint is provided.
  final bool hasCoverTint;

  /// Top-left radial glow (with alpha embedded in ARGB).
  final int primaryGlowArgb;

  /// Bottom-right radial glow (with alpha embedded in ARGB).
  final int secondaryGlowArgb;

  /// Bottom-center / soft-fog blend glow (with alpha embedded in ARGB).
  final int bottomEdgeGlowArgb;

  /// Subtle tint blended into bottom-zone matrix glyphs (opaque RGB).
  final int matrixAccentTintArgb;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) {
      return true;
    }
    return other is HomeAmbientGlowPalette &&
        other.hasCoverTint == hasCoverTint &&
        other.primaryGlowArgb == primaryGlowArgb &&
        other.secondaryGlowArgb == secondaryGlowArgb &&
        other.bottomEdgeGlowArgb == bottomEdgeGlowArgb &&
        other.matrixAccentTintArgb == matrixAccentTintArgb;
  }

  @override
  int get hashCode => Object.hash(
        hasCoverTint,
        primaryGlowArgb,
        secondaryGlowArgb,
        bottomEdgeGlowArgb,
        matrixAccentTintArgb,
      );
}

abstract final class AmbientTintColor {
  static const double minSaturation = 0.42;
  static const double maxSaturation = 0.78;
  static const double minLightness = 0.40;
  static const double maxLightness = 0.62;

  /// Neutral dark-slate tint used when cover ambient tint is OFF (zero colored bleed).
  static const int neutralOffGlowRgb = 0xFF2A2F3A;

  /// Extracts a vibrant-but-refined opaque ARGB (`0xFFRRGGBB`) dominant tint
  /// from straight (unpremultiplied) RGBA pixels, applying [clampAmbientTintArgb].
  /// Returns `null` for invalid buffers or near-achromatic / fully dark images.
  static int? extractFromRgba(Uint8List rgba, int width, int height) {
    final len = rgba.length;
    if (width <= 0 ||
        height <= 0 ||
        width > len ~/ 4 ~/ height ||
        width * height * 4 != len) {
      return null;
    }

    var redSum = 0.0;
    var greenSum = 0.0;
    var blueSum = 0.0;
    var weightSum = 0.0;
    var chromaEnergySum = 0;

    for (var i = 0; i < len; i += 4) {
      final alpha = rgba[i + 3];
      if (alpha < 32) {
        continue;
      }
      final r = rgba[i];
      final g = rgba[i + 1];
      final b = rgba[i + 2];
      final high = r >= g ? (r >= b ? r : b) : (g >= b ? g : b);
      if (high < 36) {
        continue;
      }
      final low = r <= g ? (r <= b ? r : b) : (g <= b ? g : b);
      final chroma = high - low;
      if (chroma < 16) {
        continue;
      }
      final ah = alpha * high;
      final weight = chroma * ah;
      redSum += r * weight;
      greenSum += g * weight;
      blueSum += b * weight;
      weightSum += weight;
      chromaEnergySum += weight;
    }

    if (chromaEnergySum < width * height * 130050 || weightSum <= 0.0) {
      return null;
    }

    final mr = (redSum / weightSum).round().clamp(0, 255);
    final mg = (greenSum / weightSum).round().clamp(0, 255);
    final mb = (blueSum / weightSum).round().clamp(0, 255);
    return clampAmbientTintArgb(0xFF000000 | (mr << 16) | (mg << 8) | mb);
  }

  /// Clamps an opaque RGB color's HSL saturation into `[minSaturation, maxSaturation]`
  /// and lightness into `[minLightness, maxLightness]`, preserving hue.
  /// Returns opaque `0xFFRRGGBB`.
  static int clampAmbientTintArgb(int argb) {
    final r = ((argb >> 16) & 0xFF) / 255.0;
    final g = ((argb >> 8) & 0xFF) / 255.0;
    final b = (argb & 0xFF) / 255.0;

    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final delta = maxC - minC;

    var lightness = (maxC + minC) * 0.5;
    var hue = 0.0;
    if (delta > 0.0) {
      if (maxC == r) {
        hue = ((g - b) / delta) % 6.0;
      } else if (maxC == g) {
        hue = ((b - r) / delta) + 2.0;
      } else {
        hue = ((r - g) / delta) + 4.0;
      }
      hue *= 60.0;
      if (hue < 0.0) {
        hue += 360.0;
      }
    }

    final rawSat = delta == 0.0
        ? 0.0
        : delta / (1.0 - (2.0 * lightness - 1.0).abs());
    const eps = 0.004;
    final saturation = rawSat < minSaturation
        ? minSaturation + eps
        : (rawSat > maxSaturation ? maxSaturation - eps : rawSat);
    lightness = lightness < minLightness
        ? minLightness + eps
        : (lightness > maxLightness ? maxLightness - eps : lightness);

    return _hslToOpaqueArgb(hue, saturation, lightness);
  }

  /// Resolves the home ambient backdrop + bottom fog glow palette:
  /// - When `ambientTintArgb == null` (switch OFF or no cover):
  ///   `hasCoverTint = false`, returns subtle neutral low-alpha slate glow
  ///   (alpha `0x0C` / `0x0A` / `0x08` on [neutralOffGlowRgb]) with
  ///   **ZERO saturated theme-accent bleed**.
  /// - When `ambientTintArgb != null` (switch ON with extracted cover tint):
  ///   `hasCoverTint = true`, clamps `ambientTintArgb` via [clampAmbientTintArgb]
  ///   and derives clearly perceptible yet refined radial glows (alpha
  ///   `0x34` / `0x28` / `0x22`) directly from the cover hue.
  static HomeAmbientGlowPalette resolveHomeGlowPalette({
    required int? ambientTintArgb,
  }) {
    if (ambientTintArgb == null) {
      const baseRgb = neutralOffGlowRgb & 0x00FFFFFF;
      return const HomeAmbientGlowPalette(
        hasCoverTint: false,
        primaryGlowArgb: (0x0C << 24) | baseRgb,
        secondaryGlowArgb: (0x0A << 24) | baseRgb,
        bottomEdgeGlowArgb: (0x08 << 24) | baseRgb,
        matrixAccentTintArgb: neutralOffGlowRgb,
      );
    }

    final clamped = clampAmbientTintArgb(ambientTintArgb);
    final rgb = clamped & 0x00FFFFFF;
    return HomeAmbientGlowPalette(
      hasCoverTint: true,
      primaryGlowArgb: (0x34 << 24) | rgb,
      secondaryGlowArgb: (0x28 << 24) | rgb,
      bottomEdgeGlowArgb: (0x22 << 24) | rgb,
      matrixAccentTintArgb: 0xFF000000 | rgb,
    );
  }

  static int _hslToOpaqueArgb(double hue, double saturation, double lightness) {
    final c = (1.0 - (2.0 * lightness - 1.0).abs()) * saturation;
    final hPrime = (hue % 360.0) / 60.0;
    final x = c * (1.0 - ((hPrime % 2.0) - 1.0).abs());
    final m = lightness - c * 0.5;

    final (double r1, double g1, double b1) = switch (hPrime.floor()) {
      0 => (c, x, 0.0),
      1 => (x, c, 0.0),
      2 => (0.0, c, x),
      3 => (0.0, x, c),
      4 => (x, 0.0, c),
      _ => (c, 0.0, x),
    };

    final r = ((r1 + m) * 255.0).round().clamp(0, 255);
    final g = ((g1 + m) * 255.0).round().clamp(0, 255);
    final b = ((b1 + m) * 255.0).round().clamp(0, 255);
    return 0xFF000000 | (r << 16) | (g << 8) | b;
  }
}
