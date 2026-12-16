import 'package:flutter/widgets.dart';

/// Vector companion to docs/assets/icon.svg and vela-floating.svg.
///
/// The splash and its landing mark share the same floating silhouette.
/// A full glass tile is available on the About page.
class VelaBrandMark extends StatelessWidget {
  const VelaBrandMark({
    super.key,
    this.size = 44,
    this.showAmbientGlow = false,
    this.borderRadius,
    this.floating = true,
  });

  final double size;
  final bool showAmbientGlow;
  final double? borderRadius;
  final bool floating;

  static double resolvedRadiusFor(double size, double? borderRadius) =>
      borderRadius ?? size * .262;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size),
    painter: _VelaBrandMarkPainter(
      radius: resolvedRadiusFor(size, borderRadius),
      floating: floating,
      glow: showAmbientGlow,
    ),
  );
}

class _VelaBrandMarkPainter extends CustomPainter {
  const _VelaBrandMarkPainter({
    required this.radius,
    required this.floating,
    required this.glow,
  });

  final double radius;
  final bool floating;
  final bool glow;

  // Both panels use the same leading edge on the 1000-unit SVG canvas.
  static Path _edge() => Path()
    ..moveTo(278, 177)
    ..cubicTo(309, 169, 355, 183, 397, 201)
    ..cubicTo(527, 258, 739, 375, 805, 447)
    ..cubicTo(863, 509, 831, 536, 741, 591)
    ..cubicTo(611, 681, 352, 845, 237, 829);

  static final _sail = _edge()
    ..cubicTo(205, 824, 224, 782, 243, 741)
    ..cubicTo(334, 540, 355, 369, 274, 220)
    ..quadraticBezierTo(253, 184, 278, 177)
    ..close();

  static final _face = _edge()
    ..cubicTo(305, 825, 421, 630, 431, 479)
    ..cubicTo(445, 313, 342, 187, 278, 177)
    ..close();

  static Paint _fill(Gradient gradient, Rect bounds) =>
      Paint()..shader = gradient.createShader(bounds);

  void _paintTile(Canvas canvas, double scale) {
    const rect = Rect.fromLTWH(27, 27, 946, 946);
    final tile = RRect.fromRectAndRadius(rect, Radius.circular(radius / scale));
    const layers = [
      LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          Color(0xff172b41),
          Color(0xff101623),
          Color(0xff131423),
          Color(0xff38203d),
        ],
        stops: [0, .32, .67, 1],
      ),
      RadialGradient(
        center: Alignment.bottomLeft,
        radius: .54,
        colors: [Color(0x9418dffa), Color(0x000f88b9)],
      ),
      RadialGradient(
        center: Alignment(.88, 1.18),
        radius: .52,
        colors: [Color(0xffff747d), Color(0x75ed448f), Color(0x00ad4989)],
        stops: [0, .33, 1],
      ),
      RadialGradient(
        center: Alignment(.84, -1.38),
        radius: .56,
        colors: [Color(0x94ad77ff), Color(0x004d2986)],
      ),
    ];
    for (final layer in layers) {
      canvas.drawRRect(tile, _fill(layer, rect));
    }
    const rim = LinearGradient(
      begin: Alignment(-.92, -.5),
      end: Alignment(1, .48),
      colors: [
        Color(0xff427caa),
        Color(0xff62efff),
        Color(0xff497ebc),
        Color(0xff777de2),
        Color(0xffb488e5),
        Color(0xffff8dc5),
        Color(0xffffdab3),
      ],
      stops: [0, .13, .32, .57, .81, .94, 1],
    );
    canvas.drawRRect(
      tile,
      _fill(rim, rect)
        ..style = PaintingStyle.stroke
        ..strokeWidth = (.8 / scale).clamp(4.5, 24.0),
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = size.shortestSide / 1000;
    canvas.save();
    canvas.scale(scale);
    if (floating) {
      canvas.translate(-75, -75);
      canvas.scale(1.15);
    } else {
      _paintTile(canvas, scale);
    }
    final bounds = _sail.getBounds();
    if (glow) {
      canvas.drawPath(
        _sail,
        Paint()
          ..color = const Color(0x407cc4ff)
          ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 85),
      );
    }
    const back = LinearGradient(
      begin: Alignment(-.32, -.96),
      end: Alignment(.24, 1),
      colors: [
        Color(0xf0ffffff),
        Color(0xf0a9b8d1),
        Color(0xf0d6dfef),
        Color(0xf097a4be),
        Color(0xf0cbd9eb),
        Color(0xf0ffffff),
      ],
      stops: [0, .18, .43, .65, .9, 1],
    );
    const fold = RadialGradient(
      center: Alignment(-.32, -.16),
      radius: .31,
      colors: [Color(0xb556607e), Color(0x008593ac)],
    );
    canvas.drawPath(_sail, _fill(back, bounds));
    canvas.drawPath(_sail, _fill(fold, bounds));

    // Preserve the three wind lines at small sizes. The two colored lines
    // run behind frosted glass, while the middle one crosses the front.
    final height = (1.25 / scale).clamp(32.0, 64.0);
    void stream(double left, double right, double y, Color color) {
      final line = Rect.fromLTRB(left, y - height / 2, right, y + height / 2);
      final gradient = LinearGradient(
        colors: [color.withAlpha(0), color],
        stops: const [0, .31],
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(line, Radius.circular(height / 2)),
        _fill(gradient, line),
      );
    }

    stream(85, 909, 389, const Color(0xff71ddff));
    stream(107, 831, 600, const Color(0xffff679f));

    const frost = LinearGradient(
      begin: Alignment(-.44, -1),
      end: Alignment(.34, .76),
      colors: [
        Color(0xbdffffff),
        Color(0xbde9edfc),
        Color(0xbddae3f4),
        Color(0xbdc2c1d2),
        Color(0xbdddd0de),
        Color(0xbdc6cede),
      ],
      stops: [0, .23, .46, .72, .87, 1],
    );
    const sheen = RadialGradient(
      center: Alignment(-.62, .08),
      radius: .55,
      colors: [Color(0xb3ffffff), Color(0x1fffffff), Color(0x00ffffff)],
      stops: [0, .6, 1],
    );
    canvas.drawPath(_face, _fill(frost, bounds));
    canvas.drawPath(_face, _fill(sheen, bounds));
    canvas.drawPath(
      _face,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (.48 / scale).clamp(2.0, 12.0)
        ..color = const Color(0xd4ffffff),
    );
    stream(205, 757, 489, const Color(0xecffffff));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_VelaBrandMarkPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.glow != glow ||
      oldDelegate.floating != floating;
}
