import 'dart:math' as math;

import 'package:meta/meta.dart';

/// D65 OKLCH with unit lightness, hue in degrees and straight 8-bit alpha.
@immutable
final class OklchColor {
  const OklchColor(this.l, this.c, this.h, {this.alpha = 255});

  final double l;
  final double c;
  final double h;
  final int alpha;

  static double linearChannel(int channel) {
    final x = channel / 255;
    return x <= 0.04045
        ? x / 12.92
        : math.pow((x + 0.055) / 1.055, 2.4).toDouble();
  }

  factory OklchColor.fromArgb(int argb) {
    final r = linearChannel((argb >> 16) & 255);
    final g = linearChannel((argb >> 8) & 255);
    final b = linearChannel(argb & 255);
    final alpha = (argb >> 24) & 255;
    double root(double x) => math.pow(x, 1 / 3).toDouble();
    // Exact neutrals have no hue. Avoid matrix rounding noise near zero.
    if (r == g && g == b) return OklchColor(root(r), 0, 0, alpha: alpha);
    final x = root(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    final y = root(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    final z = root(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    final lightness = 0.2104542553 * x + 0.7936177850 * y - 0.0040720468 * z;
    final u = 1.9779984951 * x - 2.4285922050 * y + 0.4505937099 * z;
    final v = 0.0259040371 * x + 0.7827717662 * y - 0.8086757660 * z;
    return OklchColor(
      lightness,
      math.sqrt(u * u + v * v),
      (math.atan2(v, u) * 180 / math.pi) % 360,
      alpha: alpha,
    );
  }

  /// Clip only at the final sRGB gamut boundary.
  int toArgb() {
    final radians = h * math.pi / 180;
    final u = c * math.cos(radians);
    final v = c * math.sin(radians);
    double cube(double x) => x * x * x;
    final x = cube(l + 0.3963377774 * u + 0.2158037573 * v);
    final y = cube(l - 0.1055613458 * u - 0.0638541728 * v);
    final z = cube(l - 0.0894841775 * u - 1.2914855480 * v);
    int encode(double linear) {
      final channel = linear <= 0.0031308
          ? 12.92 * linear
          : 1.055 * math.pow(linear, 1 / 2.4) - 0.055;
      return (channel.clamp(0.0, 1.0) * 255).round();
    }

    final r = encode(4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z);
    final g = encode(-1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z);
    final b = encode(-0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z);
    return (alpha.clamp(0, 255) << 24) | (r << 16) | (g << 8) | b;
  }

  @override
  bool operator ==(Object other) =>
      other is OklchColor &&
      other.l == l &&
      other.c == c &&
      other.h == h &&
      other.alpha == alpha;

  @override
  int get hashCode => Object.hash(l, c, h, alpha);
}

/// Interpolate along the shorter hue arc. Clamp [t] to 0–1, treating NaN as 0.
/// Missing blobs (including OLED) fade through transparent versions of their
/// counterpart. Neutrals borrow the other hue to avoid a detour through red.
List<int> lerpAmbientBlobs(List<int> a, List<int> b, double t) {
  if (t.isNaN || t <= 0) return List.unmodifiable(a);
  if (t >= 1) return List.unmodifiable(b);
  final colors = <int>[];
  for (var i = 0; i < math.max(a.length, b.length); i++) {
    final start = OklchColor.fromArgb(i < a.length ? a[i] : b[i] & 0xFFFFFF);
    final end = OklchColor.fromArgb(i < b.length ? b[i] : a[i] & 0xFFFFFF);
    final h1 = start.c == 0 ? end.h : start.h;
    final h2 = end.c == 0 ? h1 : end.h;
    final delta = (h2 - h1 + 180) % 360 - 180;
    colors.add(
      OklchColor(
        start.l + (end.l - start.l) * t,
        start.c + (end.c - start.c) * t,
        h1 + delta * t,
        alpha: (start.alpha + (end.alpha - start.alpha) * t).round(),
      ).toArgb(),
    );
  }
  return List.unmodifiable(colors);
}
