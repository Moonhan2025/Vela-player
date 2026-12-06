import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'appearance_tokens_ext.dart';

/// Home stage precision matrix background:
/// - Static pre-cached monospace alphanumeric field modulated by soft clouds
///   (resting alpha ~0.02–0.09);
/// - 2–3 layered large-radius bottom-edge soft-fog radial glows blending
///   accent color and optional home ambient cover tint (no BackdropFilter);
/// - On-demand ~700ms radial tap ripple reveal via [Listener] with
///   [HitTestBehavior.translucent] (never mouse-hover tracking), stopping cleanly
///   at rest for 0% idle wakeup;
/// - Disabled under OLED pure-black mode; ripple disabled under Reduce Motion.
class HomeMatrixBackground extends StatefulWidget {
  const HomeMatrixBackground({
    super.key,
    this.ambientTintArgb,
    this.child,
  });

  final ValueListenable<int?>? ambientTintArgb;
  final Widget? child;

  @override
  State<HomeMatrixBackground> createState() => HomeMatrixBackgroundState();
}

class HomeMatrixBackgroundState extends State<HomeMatrixBackground>
    with SingleTickerProviderStateMixin {
  static const Duration _rippleDuration = Duration(milliseconds: 700);

  late final AnimationController _rippleController = AnimationController(
    vsync: this,
    duration: _rippleDuration,
  );
  final _MatrixStaticCache _staticCache = _MatrixStaticCache();

  Offset? _rippleOrigin;
  bool _reduceMotion = false;

  /// Exposed for tests verifying 0% idle wakeup.
  bool get isAnimating => _rippleController.isAnimating;

  /// Exposed for tests verifying ripple lifecycle cleanup.
  Offset? get activeRippleOrigin => _rippleOrigin;

  @override
  void initState() {
    super.initState();
    _rippleController.addStatusListener(_handleRippleStatus);
  }

  void _handleRippleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed ||
        status == AnimationStatus.dismissed) {
      _rippleController
        ..stop()
        ..reset();
      if (mounted) {
        setState(() => _rippleOrigin = null);
      } else {
        _rippleOrigin = null;
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tokens = VelaAppearanceScope.of(context);
    _reduceMotion = tokens.reduceMotion;
    if ((_reduceMotion || tokens.oledPureBlack) &&
        (_rippleController.isAnimating || _rippleOrigin != null)) {
      _rippleController
        ..stop()
        ..reset();
      _rippleOrigin = null;
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_reduceMotion) return;
    _rippleOrigin = event.localPosition;
    _rippleController.forward(from: 0.0);
  }

  @override
  void dispose() {
    _rippleController.removeStatusListener(_handleRippleStatus);
    _rippleController.dispose();
    _staticCache.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    if (tokens.oledPureBlack) {
      return widget.child ?? const SizedBox.shrink();
    }

    Widget buildLayer(int? tintArgb) {
      final tint = tintArgb == null ? null : Color(tintArgb);
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: tokens.reduceMotion ? null : _handlePointerDown,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            RepaintBoundary(
              key: const ValueKey<String>('empty-stage-precision-grid'),
              child: AnimatedBuilder(
                animation: _rippleController,
                builder: (context, _) => CustomPaint(
                  painter: _HomeMatrixPainter(
                    cache: _staticCache,
                    accentColor: tokens.accentColor,
                    accentSoftColor: tokens.accentSoftColor,
                    ambientTintColor: tint,
                    rippleOrigin: _rippleOrigin,
                    rippleProgress: _rippleController.value,
                  ),
                ),
              ),
            ),
            ?widget.child,
          ],
        ),
      );
    }

    final tintListenable = widget.ambientTintArgb;
    if (tintListenable == null) return buildLayer(null);
    return ValueListenableBuilder<int?>(
      valueListenable: tintListenable,
      builder: (context, argb, _) => buildLayer(argb),
    );
  }
}

class _HomeMatrixPainter extends CustomPainter {
  const _HomeMatrixPainter({
    required this.cache,
    required this.accentColor,
    required this.accentSoftColor,
    required this.ambientTintColor,
    required this.rippleOrigin,
    required this.rippleProgress,
  });

  final _MatrixStaticCache cache;
  final Color accentColor;
  final Color accentSoftColor;
  final Color? ambientTintColor;
  final Offset? rippleOrigin;
  final double rippleProgress;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final staticPicture = cache.obtainPicture(
      size: size,
      accentColor: accentColor,
      accentSoftColor: accentSoftColor,
      ambientTintColor: ambientTintColor,
    );
    canvas.drawPicture(staticPicture);

    final origin = rippleOrigin;
    if (origin == null || rippleProgress <= 0.0 || rippleProgress >= 1.0) {
      return;
    }

    final eased = Curves.easeOutCubic.transform(rippleProgress);
    final maxRadius = math.min(size.longestSide * 0.58, 520.0).clamp(
      180.0,
      520.0,
    );
    final radius = eased * maxRadius;
    const bandHalfWidth = 64.0;
    final envelope = math.sin(rippleProgress * math.pi).clamp(0.0, 1.0);
    if (envelope <= 0.001) return;

    // Subtle radial ring wave halo.
    if (radius > 4.0) {
      final ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 22.0
        ..color = Color.lerp(
          accentColor,
          ambientTintColor ?? accentSoftColor,
          0.35,
        )!.withValues(alpha: 0.08 * envelope);
      canvas.drawCircle(origin, radius, ringPaint);
    }

    final outer = radius + bandHalfWidth;
    final inner = math.max(0.0, radius - bandHalfWidth);
    final minCol = math.max(
      0,
      ((origin.dx - outer) / _MatrixStaticCache.cellW).floor(),
    );
    final maxCol = math.min(
      (size.width / _MatrixStaticCache.cellW).floor(),
      ((origin.dx + outer) / _MatrixStaticCache.cellW).ceil(),
    );
    final minRow = math.max(
      0,
      ((origin.dy - outer) / _MatrixStaticCache.cellH).floor(),
    );
    final maxRow = math.min(
      (size.height / _MatrixStaticCache.cellH).floor(),
      ((origin.dy + outer) / _MatrixStaticCache.cellH).ceil(),
    );

    final highlightColor = Color.lerp(Colors.white, accentColor, 0.55)!;
    for (var row = minRow; row <= maxRow; row++) {
      final cy = row * _MatrixStaticCache.cellH + _MatrixStaticCache.cellH * 0.5;
      for (var col = minCol; col <= maxCol; col++) {
        final hash = _MatrixStaticCache.cellHash(col, row);
        if (hash % 7 == 0) continue;
        final cx =
            col * _MatrixStaticCache.cellW + _MatrixStaticCache.cellW * 0.5;
        final dist = (Offset(cx, cy) - origin).distance;
        if (dist < inner || dist > outer) continue;
        final band = 1.0 - ((dist - radius).abs() / bandHalfWidth);
        if (band <= 0.0) continue;
        final strength = (band * band * envelope).clamp(0.0, 1.0);
        final bucket = (strength * 3.99).floor().clamp(0, 3);
        final alpha = switch (bucket) {
          0 => 0.11,
          1 => 0.18,
          2 => 0.25,
          _ => 0.34,
        };
        final painter = cache.glyphPainter(
          glyphIndex: hash % _MatrixStaticCache.alphabet.length,
          color: highlightColor.withValues(alpha: alpha),
        );
        painter.paint(
          canvas,
          Offset(
            col * _MatrixStaticCache.cellW + 4.0,
            row * _MatrixStaticCache.cellH + 4.0,
          ),
        );
      }
    }
  }

  @override
  bool shouldRepaint(_HomeMatrixPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.accentSoftColor != accentSoftColor ||
      oldDelegate.ambientTintColor != ambientTintColor ||
      oldDelegate.rippleOrigin != rippleOrigin ||
      oldDelegate.rippleProgress != rippleProgress;
}

class _MatrixStaticCache {
  static const double cellW = 20.0;
  static const double cellH = 22.0;
  static const String alphabet = '0123456789ABCDEFabcdef.:+-/*';

  ui.Picture? _picture;
  Size _size = Size.zero;
  Color _accent = Colors.transparent;
  Color _softAccent = Colors.transparent;
  Color? _tint;

  final Map<(int, int), TextPainter> _glyphs = <(int, int), TextPainter>{};

  static int cellHash(int col, int row) =>
      ((col * 73856093) ^ (row * 19349663)) & 0x7fffffff;

  TextPainter glyphPainter({
    required int glyphIndex,
    required Color color,
  }) {
    final key = (glyphIndex, color.toARGB32());
    return _glyphs.putIfAbsent(key, () {
      return TextPainter(
        text: TextSpan(
          text: alphabet[glyphIndex],
          style: TextStyle(
            color: color,
            fontSize: 10.5,
            height: 1.0,
            fontFamily: 'Consolas',
            fontFamilyFallback: const <String>[
              'Microsoft YaHei UI',
              'monospace',
            ],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
    });
  }

  ui.Picture obtainPicture({
    required Size size,
    required Color accentColor,
    required Color accentSoftColor,
    required Color? ambientTintColor,
  }) {
    if (_picture != null &&
        _size == size &&
        _accent == accentColor &&
        _softAccent == accentSoftColor &&
        _tint == ambientTintColor) {
      return _picture!;
    }
    _picture?.dispose();
    _size = size;
    _accent = accentColor;
    _softAccent = accentSoftColor;
    _tint = ambientTintColor;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final rect = Offset.zero & size;

    // 1. Bottom-edge 2-3 layered large-radius soft-fog radial glows.
    final fogTint = ambientTintColor ?? accentSoftColor;
    final blended = Color.lerp(accentColor, fogTint, 0.5)!;
    final glows = <(Alignment center, double radius, Color color)>[
      (const Alignment(-0.48, 1.18), 0.95, accentColor.withAlpha(0x1E)),
      (const Alignment(0.45, 1.14), 1.05, fogTint.withAlpha(0x1A)),
      (const Alignment(0.0, 1.30), 1.25, blended.withAlpha(0x14)),
    ];
    for (final (center, radius, color) in glows) {
      final gradient = RadialGradient(
        center: center,
        radius: radius,
        colors: <Color>[color, const Color(0x00000000)],
      );
      canvas.drawRect(
        rect,
        Paint()..shader = gradient.createShader(rect),
      );
    }

    // 2. Latent monospace alphanumeric matrix modulated by soft clouds.
    final cols = (size.width / cellW).ceil();
    final rows = (size.height / cellH).ceil();
    final bottomGlowTint = Color.lerp(Colors.white, fogTint, 0.45)!;

    for (var row = 0; row < rows; row++) {
      final yNorm = size.height <= 0 ? 0.0 : (row * cellH) / size.height;
      final bottomBoost = yNorm > 0.55
          ? ((yNorm - 0.55) / 0.45).clamp(0.0, 1.0)
          : 0.0;
      final bottomFactor = bottomBoost * bottomBoost;

      for (var col = 0; col < cols; col++) {
        final hash = cellHash(col, row);
        if (hash % 7 == 0) continue;

        final cloud = (0.5 +
                0.28 * math.sin(col * 0.23 + row * 0.14) +
                0.22 * math.cos(col * 0.11 - row * 0.27))
            .clamp(0.0, 1.0);

        final bucket = (cloud * 4.99).floor().clamp(0, 4);
        final baseAlpha = switch (bucket) {
          0 => 0.02,
          1 => 0.036,
          2 => 0.054,
          3 => 0.072,
          _ => 0.09,
        };
        final bottomBucket = (bottomFactor * 2.99).floor().clamp(0, 2);
        final alpha = (baseAlpha + bottomBucket * 0.018).clamp(0.02, 0.126);
        final color = bottomBucket > 0
            ? bottomGlowTint.withValues(alpha: alpha)
            : Colors.white.withValues(alpha: alpha);

        final painter = glyphPainter(
          glyphIndex: hash % alphabet.length,
          color: color,
        );
        painter.paint(canvas, Offset(col * cellW + 4.0, row * cellH + 4.0));
      }
    }

    _picture = recorder.endRecording();
    return _picture!;
  }

  void dispose() {
    _picture?.dispose();
    _picture = null;
    for (final painter in _glyphs.values) {
      painter.dispose();
    }
    _glyphs.clear();
  }
}
