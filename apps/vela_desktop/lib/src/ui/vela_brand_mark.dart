import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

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
      tokens: VelaAppearanceScope.of(context),
    ),
  );
}

class _VelaBrandMarkPainter extends CustomPainter {
  const _VelaBrandMarkPainter({
    required this.radius,
    required this.floating,
    required this.glow,
    required this.tokens,
  });

  final double radius;
  final bool floating;
  final bool glow;
  final VelaVisualTokens tokens;
  Color get _cool => tokens.brandCoolColor;
  Color get _violet => tokens.brandVioletColor;
  Color get _warm => tokens.accentColor;
  // Preserve the white specular light and center stream from icon.svg on
  // light surfaces. A tinted sail separates the glass from the pale tile.
  Color get _ink =>
      tokens.isLight ? tokens.surfaceColor : tokens.textPrimaryColor;
  Color get _mid => tokens.isLight
      ? _mix(_violet, _cool, .38)
      : tokens.textSecondaryColor;
  Color get _shade => tokens.isLight
      ? _mix(tokens.textMutedColor, _violet, .52)
      : tokens.textMutedColor;
  Color _mix(Color start, Color end, double amount) =>
      Color.lerp(start, end, amount)!;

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
    final layers = [
      LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          _mix(tokens.surfaceColor, _cool, .14),
          tokens.insetSurfaceColor,
          tokens.surfaceColor,
          _mix(tokens.surfaceColor, _warm, .17),
        ],
        stops: [0, .32, .67, 1],
      ),
      RadialGradient(
        center: Alignment.bottomLeft,
        radius: .54,
        colors: [_cool.withAlpha(148), _cool.withAlpha(0)],
      ),
      RadialGradient(
        center: Alignment(.88, 1.18),
        radius: .52,
        colors: [_warm, _warm.withAlpha(117), _warm.withAlpha(0)],
        stops: [0, .33, 1],
      ),
      RadialGradient(
        center: Alignment(.84, -1.38),
        radius: .56,
        colors: [_violet.withAlpha(148), _violet.withAlpha(0)],
      ),
    ];
    for (final layer in layers) {
      canvas.drawRRect(tile, _fill(layer, rect));
    }
    final rim = LinearGradient(
      begin: Alignment(-.92, -.5),
      end: Alignment(1, .48),
      colors: [
        _mix(_cool, _shade, .42),
        _cool,
        _mix(_cool, _violet, .54),
        _violet,
        _mix(_violet, _warm, .5),
        _warm,
        tokens.accentSoftColor,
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
          ..color = _cool.withAlpha(64)
          ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 85),
      );
    }
    final tip = tokens.isLight ? _mid : _ink;
    final back = LinearGradient(
      begin: Alignment(-.32, -.96),
      end: Alignment(.24, 1),
      colors: [
        tip,
        _mix(_ink, _shade, .8),
        _mid,
        _shade,
        _mix(_ink, _shade, .42),
        tip,
      ],
      stops: [0, .18, .43, .65, .9, 1],
    );
    final fold = RadialGradient(
      center: Alignment(-.32, -.16),
      radius: .31,
      colors: [_shade.withAlpha(181), _shade.withAlpha(0)],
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

    stream(85, 909, 389, _cool);
    stream(107, 831, 600, _warm);

    final frost = LinearGradient(
      begin: Alignment(-.44, -1),
      end: Alignment(.34, .76),
      colors: [
        tip.withAlpha(189),
        _mix(_ink, _cool, .1).withAlpha(189),
        _mid.withAlpha(189),
        _mix(_ink, _shade, .44).withAlpha(189),
        _mix(_ink, _warm, .16).withAlpha(189),
        _mid.withAlpha(189),
      ],
      stops: [0, .23, .46, .72, .87, 1],
    );
    final sheen = RadialGradient(
      center: Alignment(-.62, .08),
      radius: .55,
      colors: [_ink.withAlpha(179), _ink.withAlpha(31), _ink.withAlpha(0)],
      stops: [0, .6, 1],
    );
    canvas.drawPath(_face, _fill(frost, bounds));
    canvas.drawPath(_face, _fill(sheen, bounds));
    canvas.drawPath(
      _face,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (.48 / scale).clamp(2.0, 12.0)
        ..color = _ink.withAlpha(212),
    );
    stream(205, 757, 489, _ink.withAlpha(236));
    canvas.restore();
  }

  @override
  bool shouldRepaint(_VelaBrandMarkPainter oldDelegate) =>
      oldDelegate.tokens != tokens ||
      oldDelegate.radius != radius ||
      oldDelegate.glow != glow ||
      oldDelegate.floating != floating;
}
