// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Pure-vector Vela sail brand mark faithful to `docs/assets/icon.svg`.
///
/// Renders the `#11131C` rounded tile, `#E8ECF2` mast + even-odd wind-cut sail,
/// and `#7CC4D4` ice-cyan wind tail without any `flutter_svg` dependency.
class VelaBrandMark extends StatelessWidget {
  const VelaBrandMark({
    super.key,
    this.size = 44,
    this.showAmbientGlow = false,
    this.borderRadius,
  });

  final double size;
  final bool showAmbientGlow;
  final double? borderRadius;

  static double resolvedRadiusFor(double size, double? borderRadius) =>
      borderRadius ?? size * (56.0 / 256.0);

  @override
  Widget build(BuildContext context) {
    final radius = resolvedRadiusFor(size, borderRadius);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(
          color: showAmbientGlow
              ? const Color(0x28FFFFFF)
              : const Color(0x18FFFFFF),
          width: 0.9,
        ),
        boxShadow: showAmbientGlow
            ? const <BoxShadow>[
                BoxShadow(
                  color: Color(0x66000000),
                  blurRadius: 16,
                  offset: Offset(0, 6),
                ),
                BoxShadow(
                  color: Color(0x1E7CC4D4),
                  blurRadius: 18,
                  spreadRadius: -2,
                ),
                BoxShadow(
                  color: Color(0x18FB7299),
                  blurRadius: 20,
                  spreadRadius: -4,
                ),
              ]
            : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: CustomPaint(
          size: Size.square(size),
          painter: _VelaBrandMarkPainter(radius: radius),
        ),
      ),
    );
  }
}

class _VelaBrandMarkPainter extends CustomPainter {
  const _VelaBrandMarkPainter({required this.radius});

  final double radius;

  static const Color _bgColor = Color(0xFF11131C);
  static const Color _sailColor = Color(0xFFE8ECF2);
  static const Color _windTailColor = Color(0xFF7CC4D4);

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final bgPaint = Paint()..color = _bgColor;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      bgPaint,
    );

    final scale = size.shortestSide / 256.0;
    canvas.save();
    canvas.scale(scale, scale);
    canvas.translate(128.0, 128.0);
    canvas.scale(0.74, 0.74);
    canvas.translate(-150.0, -128.0);

    final fillPaint = Paint()
      ..color = _sailColor
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    // Mast: (58, 28, 10, 200, rx: 5)
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(58, 28, 10, 200),
        const Radius.circular(5),
      ),
      fillPaint,
    );

    // Outer sail curve: M80 40 Q176 70 216 140 Q150 168 80 216 Z
    final outerSail = Path()
      ..moveTo(80, 40)
      ..quadraticBezierTo(176, 70, 216, 140)
      ..quadraticBezierTo(150, 168, 80, 216)
      ..close();

    // Even-odd sail with three pill wind cutouts
    final cutSail = Path()
      ..fillType = PathFillType.evenOdd
      ..addPath(outerSail, Offset.zero)
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(124, 96, 38, 8),
          const Radius.circular(4),
        ),
      )
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(104, 122, 84, 8),
          const Radius.circular(4),
        ),
      )
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(144, 148, 16, 8),
          const Radius.circular(4),
        ),
      );

    canvas.drawPath(cutSail, fillPaint);

    // Rounded sail contour stroke
    final sailStrokePaint = Paint()
      ..color = _sailColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;
    canvas.drawPath(outerSail, sailStrokePaint);

    // Ice-cyan wind tail stroke: (220, 126) -> (240, 126)
    final windTailPaint = Paint()
      ..color = _windTailColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round
      ..isAntiAlias = true;
    canvas.drawLine(
      const Offset(220, 126),
      const Offset(240, 126),
      windTailPaint,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(_VelaBrandMarkPainter oldDelegate) =>
      oldDelegate.radius != radius;
}
