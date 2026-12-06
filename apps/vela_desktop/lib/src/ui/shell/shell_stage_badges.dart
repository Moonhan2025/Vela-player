// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../appearance_tokens_ext.dart';

/// Bilibili-style pause watermark badge shown in the bottom-right corner of the
/// playback stage while paused.
class ShellPausedBadge extends StatefulWidget {
  const ShellPausedBadge({super.key, required this.onTap});

  final VoidCallback onTap;

  @override
  State<ShellPausedBadge> createState() => _ShellPausedBadgeState();
}

class _ShellPausedBadgeState extends State<ShellPausedBadge> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.85 + 0.15 * t, child: child),
        );
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedScale(
            scale: _hovered ? 1.05 : 1.0,
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            child: AnimatedOpacity(
              opacity: _hovered ? 1.0 : 0.9,
              duration: const Duration(milliseconds: 140),
              child: const SizedBox(
                width: 58,
                height: 56,
                child: CustomPaint(painter: _PauseTvWatermarkPainter()),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A TV-shaped pause watermark (rounded body, two antennae, rounded play
/// cutout). Deliberately shaped differently from Bililili's mascot logo.
class _PauseTvWatermarkPainter extends CustomPainter {
  const _PauseTvWatermarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final body = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(w * 0.03, h * 0.26, w * 0.94, h * 0.70),
          Radius.circular(h * 0.15),
        ),
      );

    final cx = w * 0.52;
    final cy = h * 0.61;
    final half = h * 0.18;
    final play = Path()
      ..moveTo(cx - half * 0.72, cy - half)
      ..quadraticBezierTo(
        cx - half * 0.95,
        cy - half * 1.02,
        cx - half * 0.38,
        cy - half * 0.72,
      )
      ..lineTo(cx + half * 0.92, cy - half * 0.10)
      ..quadraticBezierTo(
        cx + half * 1.12,
        cy,
        cx + half * 0.92,
        cy + half * 0.10,
      )
      ..lineTo(cx - half * 0.38, cy + half * 0.72)
      ..quadraticBezierTo(
        cx - half * 0.95,
        cy + half * 1.02,
        cx - half * 0.72,
        cy + half,
      )
      ..close();
    final shape = Path.combine(PathOperation.difference, body, play);

    final antennaLeft = <Offset>[
      Offset(w * 0.40, h * 0.26),
      Offset(w * 0.30, h * 0.05),
    ];
    final antennaRight = <Offset>[
      Offset(w * 0.62, h * 0.26),
      Offset(w * 0.71, h * 0.02),
    ];
    final antennaLeftPath = Path()..addPolygon(antennaLeft, false);
    final antennaRightPath = Path()..addPolygon(antennaRight, false);
    final strokeWidth = h * 0.062;

    final shadowFill = Paint()
      ..color = const Color(0x59000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final shadowStroke = Paint()
      ..color = const Color(0x59000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    final whiteFill = Paint()..color = const Color(0xF7FFFFFF);
    final whiteStroke = Paint()
      ..color = const Color(0xF7FFFFFF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.save();
    canvas.translate(0, 2.2);
    canvas.drawPath(shape, shadowFill);
    canvas.drawPath(antennaLeftPath, shadowStroke);
    canvas.drawPath(antennaRightPath, shadowStroke);
    canvas.restore();

    canvas.drawPath(shape, whiteFill);
    canvas.drawPath(antennaLeftPath, whiteStroke);
    canvas.drawPath(antennaRightPath, whiteStroke);
  }

  @override
  bool shouldRepaint(covariant _PauseTvWatermarkPainter oldDelegate) => false;
}

/// Top-center pill badge shown during hold-to-boost playback or S0 original
/// quality hold comparison.
class ShellSpeedBoostBadge extends StatelessWidget {
  const ShellSpeedBoostBadge(double rate, {super.key}) : boostRate = rate;
  const ShellSpeedBoostBadge.original({super.key}) : boostRate = null;

  final double? boostRate;

  @override
  Widget build(BuildContext context) {
    final rate = boostRate;
    final rateLabel = rate != null && rate == rate.truncateToDouble()
        ? rate.toInt().toString()
        : '$rate';
    final tokens = VelaAppearanceScope.of(context);
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: tokens.effectiveDuration(const Duration(milliseconds: 160)),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.9 + 0.1 * t, child: child),
        );
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xCC101218),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: const Color(0x33FFFFFF)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              rate == null
                  ? Icons.compare_rounded
                  : Icons.keyboard_double_arrow_right_rounded,
              size: 16,
              color: tokens.accentColor,
            ),
            const SizedBox(width: 4),
            Text(
              rate == null ? '原画对比中 (S0)' : '${rateLabel}x 快进中',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
