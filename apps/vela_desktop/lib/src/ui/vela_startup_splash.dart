import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart' show VelaVisualTokens;

import 'appearance_tokens_ext.dart';
import 'vela_brand_mark.dart';
import 'vela_loading_indicator.dart';

/// Scheme 2 ("Starlight Sheen") pure-vector startup splash screen.
///
/// Renders [VelaBrandMark] on an opaque `#0D0D0D` backdrop (obeying ADR-001's
/// zero desktop bleed-through rule), plays a 900 ms spring scale + diagonal
/// pink-cyan sheen sweep, then lands the mark in the empty home's brand slot.
/// The splash fades out when the slot is unavailable or moves during flight.
class VelaStartupSplash extends StatefulWidget {
  const VelaStartupSplash({
    super.key,
    required this.onFinished,
    this.skip = false,
    this.workspaceFlight = false,
    this.destinationKey,
    this.prepareHome,
  });

  final VoidCallback onFinished;
  final bool skip;
  final bool workspaceFlight;
  final GlobalKey? destinationKey;
  final Future<void> Function(BuildContext)? prepareHome;

  @override
  State<VelaStartupSplash> createState() => _VelaStartupSplashState();
}

class _VelaStartupSplashState extends State<VelaStartupSplash>
    with SingleTickerProviderStateMixin {
  static const Duration _totalDuration = Duration(milliseconds: 900);
  static const Duration _prepareBudget = Duration(milliseconds: 250);
  static const double _markSize = 72;
  static const double _flightStart = 0.58;
  static const _flightCurve = Interval(
    _flightStart,
    1,
    curve: Curves.easeInOutCubicEmphasized,
  );

  final GlobalKey _overlayKey = GlobalKey();
  final GlobalKey _markKey = GlobalKey();
  Rect? _flightFrom;
  Rect? _flightTo;
  Size? _flightViewport;
  double? _fallbackStart;

  AnimationController? _controller;
  late final Animation<double> _scaleAnim;
  late final Animation<double> _markOpacity;
  late final Animation<double> _sheenAnim;
  late final Animation<double> _wordmarkOpacity;
  late final Animation<double> _wordmarkOffsetY;
  late final Animation<double> _fadeOutOpacity;
  bool _finished = false;
  bool _homeReady = false;
  Timer? _prepareTimer;
  bool _preparationStarted = false;
  bool _skipMotion = false;
  bool _skipFinishScheduled = false;

  @override
  void initState() {
    super.initState();
    if (widget.skip) {
      _scheduleSkipFinish();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if ((VelaAppearanceScope.of(context).reduceMotion ||
            MediaQuery.disableAnimationsOf(context)) &&
        !_skipMotion) {
      _skipMotion = true;
      _controller?.stop();
      _scheduleSkipFinish();
    }
    if (_skipMotion || widget.skip) return;
    if (_controller == null) _initAndStartAnimation();
    if (_preparationStarted) return;
    _preparationStarted = true;
    final prepare = widget.prepareHome;
    if (prepare == null) {
      _homeReady = true;
    } else {
      unawaited(_prepareHome(prepare));
    }
  }

  Future<void> _prepareHome(Future<void> Function(BuildContext) prepare) async {
    _prepareTimer = Timer(_prepareBudget, _releaseHome);
    try {
      await prepare(context);
    } catch (_) {
      // Artwork is optional. Keep the splash usable on cache failures.
    }
    _releaseHome();
  }

  void _releaseHome() {
    if (!mounted || _finished || _homeReady) return;
    _prepareTimer?.cancel();
    setState(() => _homeReady = true);
    if (_controller?.value == 1) _finishOnce();
  }

  void _initAndStartAnimation() {
    final controller = AnimationController(
      vsync: this,
      duration: widget.workspaceFlight
          ? const Duration(milliseconds: 1150)
          : _totalDuration,
    );
    _controller = controller;
    _scaleAnim = Tween<double>(begin: 0.78, end: 1.0).animate(
      CurvedAnimation(
        parent: controller,
        curve: const Interval(0.0, 0.36, curve: Curves.easeOutBack),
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
      curve: const Interval(0.19, _flightStart, curve: Curves.easeInOut),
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
        curve: const Interval(_flightStart, 1.0, curve: Curves.easeInOut),
      ),
    );
    controller.addListener(_checkLanding);
    // Start immediately after the first painted frame so the window is ready
    // without adding a fixed settle delay.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !widget.skip && !_skipMotion && !_finished) {
        _controller?.forward();
      }
    });
  }

  void _scheduleSkipFinish() {
    if (_finished || _skipFinishScheduled) return;
    _skipFinishScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _finishOnce();
      }
    });
  }

  void _checkLanding() {
    if (_controller!.value == 1) {
      _controller?.stop();
      if (_homeReady) _finishOnce();
    }
  }

  void _finishOnce() {
    if (_finished) return;
    _finished = true;
    _prepareTimer?.cancel();
    widget.onFinished();
  }

  @override
  void didUpdateWidget(VelaStartupSplash oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.skip && widget.skip) {
      _controller?.stop();
      _scheduleSkipFinish();
    }
  }

  @override
  void dispose() {
    _prepareTimer?.cancel();
    final controller = _controller;
    if (controller != null) {
      controller.removeListener(_checkLanding);
      controller.dispose();
    }
    super.dispose();
  }

  Rect? _measureInOverlay(GlobalKey key, RenderBox overlay) {
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    final topLeft = overlay.globalToLocal(box.localToGlobal(Offset.zero));
    final bottomRight = overlay.globalToLocal(
      box.localToGlobal(box.size.bottomRight(Offset.zero)),
    );
    final rect = Rect.fromPoints(topLeft, bottomRight);
    final viewport = Offset.zero & overlay.size;
    return rect.isFinite && !rect.isEmpty && viewport.intersect(rect) == rect
        ? rect
        : null;
  }

  void _trackFlightGeometry(double progress, Rect? paintedRect) {
    if (!mounted || _finished || widget.skip || _fallbackStart != null) return;
    final destinationKey = widget.destinationKey;
    final overlay = _overlayKey.currentContext?.findRenderObject();
    if (destinationKey == null ||
        overlay is! RenderBox ||
        !overlay.attached ||
        !overlay.hasSize) {
      _fallbackStart = progress;
      return;
    }
    final destination = _measureInOverlay(destinationKey, overlay);
    if (_flightTo == null) {
      final source = _measureInOverlay(_markKey, overlay);
      if (source == null || destination == null) {
        _fallbackStart = progress;
        return;
      }
      setState(() {
        _flightFrom = source;
        _flightTo = destination;
        _flightViewport = overlay.size;
      });
    } else if (destination != _flightTo || overlay.size != _flightViewport) {
      // Fade at the last painted position if the target layout changes.
      setState(() {
        _flightFrom = paintedRect;
        _flightTo = null;
        _fallbackStart = progress;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.skip) {
      return const SizedBox.shrink();
    }
    final tokens = VelaAppearanceScope.of(context);
    final maskColor = tokens.stageMaskColor;
    return Semantics(
      container: true,
      liveRegion: true,
      excludeSemantics: true,
      label: '正在启动 Vela',
      child: _buildMask(tokens, maskColor),
    );
  }

  Widget _buildMask(VelaVisualTokens tokens, Color maskColor) {
    if (_skipMotion) {
      return ColoredBox(
        key: const ValueKey<String>('vela-startup-splash'),
        color: maskColor,
      );
    }
    final controller = _controller!;
    final radius = VelaBrandMark.resolvedRadiusFor(_markSize, null);
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final progress = controller.value;
        final markRect = _flightTo == null
            ? _flightFrom
            : Rect.lerp(
                _flightFrom,
                _flightTo,
                _flightCurve.transform(progress),
              );
        if (widget.destinationKey != null &&
            progress >= _flightStart &&
            _fallbackStart == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _trackFlightGeometry(progress, markRect);
          });
        }
        return Stack(
          key: _overlayKey,
          fit: StackFit.expand,
          children: <Widget>[
            Opacity(
              opacity: _homeReady ? _fadeOutOpacity.value : 1,
              child: ColoredBox(
                key: const ValueKey<String>('vela-startup-splash'),
                color: maskColor,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox.square(
                        key: _markKey,
                        dimension: _markSize,
                        child: markRect == null
                            ? Opacity(
                                opacity: _markOpacity.value,
                                child: Transform.scale(
                                  scale: _scaleAnim.value,
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: <Widget>[
                                      const VelaBrandMark(
                                        size: _markSize,
                                        showAmbientGlow: true,
                                      ),
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(
                                          radius,
                                        ),
                                        child: CustomPaint(
                                          painter: _StarlightSheenPainter(
                                            progress: _sheenAnim.value,
                                            tokens: tokens,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )
                            : null,
                      ),
                      const SizedBox(height: 16),
                      Opacity(
                        opacity: _wordmarkOpacity.value,
                        child: Transform.translate(
                          offset: Offset(0, _wordmarkOffsetY.value),
                          child: Text(
                            'Vela',
                            style: TextStyle(
                              color: tokens.textPrimaryColor,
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
            ),
            if (markRect != null)
              Positioned.fromRect(
                rect: markRect,
                child: Opacity(
                  opacity: _fallbackStart == null
                      ? 1
                      : 1 - Interval(_fallbackStart!, 1).transform(progress),
                  child: VelaBrandMark(
                    key: const ValueKey<String>('vela-startup-flying-mark'),
                    size: markRect.width,
                    showAmbientGlow: true,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _StarlightSheenPainter extends CustomPainter {
  const _StarlightSheenPainter({required this.progress, required this.tokens});
  final VelaVisualTokens tokens;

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
        colors: <Color>[
          tokens.accentColor.withAlpha(0),
          tokens.accentColor.withAlpha(61),
          tokens.textPrimaryColor.withAlpha(92),
          tokens.brandCoolColor.withAlpha(61),
          tokens.brandCoolColor.withAlpha(0),
        ],
        stops: const <double>[0.0, 0.25, 0.5, 0.75, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, paint);
    final bloom = 4 * progress * (1 - progress);
    paintVelaGlint(
      canvas,
      Offset(size.width * progress, size.height * (.77 - .53 * progress)),
      size.shortestSide * .15 * bloom,
      color: tokens.textPrimaryColor,
    );
    paintVelaGlint(
      canvas,
      Offset(
        size.width * (progress - .14),
        size.height * (.63 - .53 * progress),
      ),
      size.shortestSide * .06 * bloom * bloom,
      color: tokens.textPrimaryColor,
    );
  }

  @override
  bool shouldRepaint(_StarlightSheenPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.tokens != tokens;
}
