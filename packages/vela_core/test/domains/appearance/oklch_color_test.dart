import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('D65 reference primaries and neutrals', () {
    for (final (argb, l, c, h) in [
      (0xFFFF0000, 0.627955, 0.257683, 29.2339),
      (0xFF00FF00, 0.866440, 0.294827, 142.4953),
      (0xFF0000FF, 0.452014, 0.313214, 264.0520),
      (0xFFFFFFFF, 1.0, 0.0, 0.0),
      (0xFF000000, 0.0, 0.0, 0.0),
    ]) {
      final color = OklchColor.fromArgb(argb);
      expect(color.l, closeTo(l, 1e-6));
      expect(color.c, closeTo(c, 1e-6));
      expect(color.h, closeTo(h, 1e-4));
    }
  });

  test('straight ARGB round-trips including the transfer function knee', () {
    const channels = [0, 1, 10, 11, 32, 127, 188, 254, 255];
    for (final r in channels) {
      for (final g in channels) {
        for (final b in channels) {
          final argb = (g << 24) | (r << 16) | (g << 8) | b;
          expect(OklchColor.fromArgb(argb).toArgb(), argb);
        }
      }
    }
  });

  test('interpolation takes the short arc and borrows chromatic hue', () {
    final a = const OklchColor(0.6, 0.12, 350).toArgb();
    final b = const OklchColor(0.6, 0.12, 10).toArgb();
    for (final (start, end) in [(a, b), (b, a)]) {
      final mid = OklchColor.fromArgb(
        lerpAmbientBlobs([start], [end], 0.5).single,
      );
      expect(mid.h, anyOf(lessThan(2), greaterThan(358)));
      expect(mid.c, closeTo(0.12, 0.003));
    }
    const gray = 0xFF888888;
    const mint = 0xFF2DD4BF;
    for (final (start, end) in [(gray, mint), (mint, gray)]) {
      final mid = OklchColor.fromArgb(
        lerpAmbientBlobs([start], [end], 0.5).single,
      );
      expect(mid.h, closeTo(OklchColor.fromArgb(mint).h, 2));
    }
  });

  test('bounded endpoints, unequal lists and transparent OLED transitions', () {
    const a = [0xFF123456];
    const b = [0xFFABCDEF, 0x80606060];
    for (final t in [-1.0, 0.0, double.nan]) {
      expect(lerpAmbientBlobs(a, b, t), a);
    }
    for (final t in [1.0, 2.0]) {
      expect(lerpAmbientBlobs(a, b, t), b);
      expect(lerpAmbientBlobs(a, [], t), isEmpty);
    }
    expect(lerpAmbientBlobs([], [], 0.5), isEmpty);
    expect(lerpAmbientBlobs([], a, 0.5), [0x80123456]);
    expect(lerpAmbientBlobs(a, [], 0.5), [0x80123456]);
    expect(lerpAmbientBlobs(a, b, 0.5).last, 0x40606060);
    expect(() => lerpAmbientBlobs(a, b, 0.5).clear(), throwsUnsupportedError);
  });
}
