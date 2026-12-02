import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'vela_brand_mark.dart';

/// Scheme 2 ("Starlight Sheen") pure-vector startup splash screen.
///
/// Renders [VelaBrandMark] on an opaque `#0D0D0D` backdrop (obeying ADR-001's
/// zero desktop bleed-through rule), plays a ~650 ms spring scale + diagonal
/// pink-cyan sheen sweep + `Vela` wordmark fade-in + quick clean fade-out, then
/// stops its ticker and invokes [onFinished] once.
class VelaStartupSplash extends StatefulWidget {
  const VelaStartupSplash({
    super.key,
    required this.onFinished,
    this.skip = false,
  });

  final VoidCallback onFinished;
  final bool skip;

  @override
  State<VelaStartupSplash> createState() => _VelaStartupSplashState();
}

class _VelaStartupSplashState extends State<VelaStartupSplash>
    with SingleTickerProviderStateMixin {
  static const Duration _totalDuration = Duration(milliseconds: 650);
  static const double _markSize = 72;

  AnimationController? _controller;
  Timer? _settleTimer;
  late final Animation<double> _scaleAnim;
  late final Animation<double> _markOpacity;
  late final Animation<double> _sheenAnim;
  late final Animation<double> _wordmarkOpacity;
  late final Animation<double> _wordmarkOffsetY;
  late final Animation<double> _fadeOutOpacity;
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    if (widget.skip) {
      _scheduleSkipFinish();
      return;
    }
    _initAndStartAnimation();
  }

  void _initAndStartAnimation() {
    final controller = AnimationController(
      vsync: this,
      duration: _totalDuration,
    );
    _controller = controller;
    _scaleAnim = Tween<double>(begin: 0.88, end: 1.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.0, 0.50, curve: Curves.easeOutBack),
      ),
    );
    _markOpacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.0, 0.25, curve: Curves.easeOut),
      ),
    );
    _sheenAnim = CurvedAnimation(
      parent: controller,
      curve: const Interval(0.16, 0.72, curve: Curves.easeInOutCubic),
    );
    _wordmarkOpacity = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.18, 0.54, curve: Curves.easeOut),
      ),
    );
    _wordmarkOffsetY = Tween<double>(begin: 6.0, end: 0.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.18, 0.54, curve: Curves.easeOutCubic),
      ),
    );
    _fadeOutOpacity = Tween<double>(begin: 1.0, end: 0.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.76, 1.0, curve: Curves.easeInCubic),
      ),
    );
    controller.addStatusListener(_onAnimationStatus);
    // Defer the start until the native Windows window has actually painted:
    // two post-frame callbacks plus a short settle timer guarantee the splash
    // can never finish before the window becomes visible.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.skip || _finished) return;
        _settleTimer = Timer(const Duration(milliseconds: 160), () {
          if (mounted && !widget.skip && !_finished) {
            _controller?.forward();
          }
        });
      });
    });
  }

  void _scheduleSkipFinish() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _finishOnce();
      }
    });
  }

  void _onAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) {
      _controller?.stop();
      _finishOnce();
    }
  }

  void _finishOnce() {
    if (_finished) return;
    _finished = true;
    widget.onFinished();
  }

  @override
  void didUpdateWidget(VelaStartupSplash oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.skip && widget.skip) {
      _settleTimer?.cancel();
      _controller?.stop();
      _scheduleSkipFinish();
    }
  }

  @override
  void dispose() {
    _settleTimer?.cancel();
    final controller = _controller;
    if (controller != null) {
      controller.removeStatusListener(_onAnimationStatus);
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.skip) {
      return const SizedBox.shrink();
    }
    final controller = _controller!;
    final radius = VelaBrandMark.resolvedRadiusFor(_markSize, null);
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        return Opacity(
          opacity: _fadeOutOpacity.value,
          child: ColoredBox(
            key: const ValueKey<String>('vela-startup-splash'),
            color: const Color(0xFF0D0D0D),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Opacity(
                    opacity: _markOpacity.value.clamp(0.0, 1.0),
                    child: Transform.scale(
                      scale: _scaleAnim.value,
                      child: SizedBox.square(
                        dimension: _markSize,
                        child: Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            const VelaBrandMark(
                              size: _markSize,
                              showAmbientGlow: true,
                            ),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(radius),
                              child: IgnorePointer(
                                child: CustomPaint(
                                  painter: _StarlightSheenPainter(
                                    progress: _sheenAnim.value,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Opacity(
                    opacity: _wordmarkOpacity.value.clamp(0.0, 1.0),
                    child: Transform.translate(
                      offset: Offset(0, _wordmarkOffsetY.value),
                      child: const Text(
                        'Vela',
                        style: TextStyle(
                          color: Color(0xFFE8ECF2),
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 2.2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StarlightSheenPainter extends CustomPainter {
  const _StarlightSheenPainter({required this.progress});

  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0.0 || progress >= 1.0) return;
    final rect = Offset.zero & size;
    final center = -1.2 + 2.4 * progress;
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment(center - 0.55, center - 0.55),
        end: Alignment(center + 0.55, center + 0.55),
        colors: const <Color>[
          Color(0x00FB7299),
          Color(0x3DFB7299),
          Color(0x5CE8ECF2),
          Color(0x3D7CC4D4),
          Color(0x007CC4D4),
        ],
        stops: const <double>[0.0, 0.25, 0.5, 0.75, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
  }

  @override
  bool shouldRepaint(_StarlightSheenPainter oldDelegate) =>
      oldDelegate.progress != progress;
}
