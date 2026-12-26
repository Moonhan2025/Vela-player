import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

/// One asymmetric four-point glint for both the sail and its orbit.
void paintVelaGlint(
  Canvas canvas,
  Offset center,
  double radius, {
  Color color = VelaVisualTokensFlutterX.glint,
}) {
  if (radius <= 0) return;
  canvas.save();
  canvas.translate(center.dx, center.dy);
  canvas.scale(radius);
  final path = Path()
    ..moveTo(0, -1)
    ..quadraticBezierTo(.09, -.11, .82, 0)
    ..quadraticBezierTo(.09, .11, 0, 1)
    ..quadraticBezierTo(-.09, .11, -.82, 0)
    ..quadraticBezierTo(-.09, -.11, 0, -1);
  canvas.drawPath(path, Paint()..color = color);
  canvas.restore();
}

class VelaLoadingIndicator extends StatefulWidget {
  const VelaLoadingIndicator({super.key, this.size = 24});
  final double size;

  @override
  State<VelaLoadingIndicator> createState() => _VelaLoadingIndicatorState();
}

class _VelaLoadingIndicatorState extends State<VelaLoadingIndicator>
    with SingleTickerProviderStateMixin {
  late final _orbit = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1280),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final still =
        VelaAppearanceScope.of(context).reduceMotion ||
        MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    if (still) {
      _orbit.stop();
    } else if (!_orbit.isAnimating) {
      _orbit.repeat();
    }
  }

  @override
  void dispose() {
    _orbit.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: '加载中',
    child: RepaintBoundary(
      child: CustomPaint(
        size: Size.square(widget.size),
        painter: _OrbitPainter(_orbit, VelaAppearanceScope.of(context)),
      ),
    ),
  );
}

class _OrbitPainter extends CustomPainter {
  final VelaVisualTokens tokens;
  _OrbitPainter(this.orbit, this.tokens) : super(repaint: orbit);
  final Animation<double> orbit;

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.shortestSide;
    final center = size.center(Offset.zero);
    final radius = unit * .33;
    final angle = math.pi * (2 * orbit.value - .25);
    final ring = Rect.fromCircle(center: center, radius: radius);
    final trail = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = unit * .075
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        transform: GradientRotation(angle),
        colors: [
          tokens.brandCoolColor.withAlpha(0),
          tokens.brandCoolColor.withAlpha(48),
          tokens.brandCoolColor,
          tokens.accentColor,
          tokens.textPrimaryColor,
        ],
        stops: const [0, .24, .6, .88, 1],
      ).createShader(ring);
    canvas.drawArc(ring, angle + .08, 2 * math.pi - .09, false, trail);
    paintVelaGlint(
      canvas,
      center + Offset.fromDirection(angle, radius),
      unit * .165,
      color: tokens.textPrimaryColor,
    );
    paintVelaGlint(
      canvas,
      center,
      unit * (.14 + .035 * math.sin(angle)),
      color: tokens.textPrimaryColor,
    );
  }

  @override
  bool shouldRepaint(_OrbitPainter oldDelegate) =>
      oldDelegate.orbit != orbit || oldDelegate.tokens != tokens;
}
