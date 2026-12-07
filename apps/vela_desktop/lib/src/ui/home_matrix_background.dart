import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

/// Home stage precision matrix background:
/// - Decoupled static pre-cached monochrome alphanumeric `ui.Picture`
///   modulated by soft clouds (resting alpha ~0.02–0.09), cached solely by
///   viewport [Size] with <= `alphabet.length * 5` (140) [TextPainter] glyphs;
/// - Independent bottom-edge soft-fog radial glow layer driven strictly by
///   [AmbientTintColor.resolveHomeGlowPalette] (neutral low-alpha slate when
///   cover tint is OFF/absent; HSL-clamped cover hue when ON);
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
  static const int _maxRipples = 3;
  static const int _rippleDurationUs = 700000;

  late final Ticker _ticker = createTicker(_onTick);
  final ValueNotifier<int> _paintRevision = ValueNotifier<int>(0);
  final _MatrixStaticCache _staticCache = _MatrixStaticCache();
  final List<({Offset origin, int startedAtUs})> _ripples =
      <({Offset origin, int startedAtUs})>[];

  int _clockUs = 0;
  bool _reduceMotion = false;
  bool _oledPureBlack = false;

  /// Exposed for tests verifying 0% idle wakeup.
  bool get isAnimating => _ticker.isActive;

  /// Exposed for tests verifying ripple lifecycle cleanup.
  Offset? get activeRippleOrigin =>
      _ripples.isEmpty ? null : _ripples.last.origin;

  /// Exposed for tests verifying bounded concurrent ripple slots.
  int get activeRippleCount => _ripples.length;

  /// Exposed for tests verifying static Picture cache stability across tint changes.
  int get staticPictureBuildCount => _staticCache.pictureBuildCount;

  /// Exposed for tests verifying static glyph cache stays <= alphabet.length * 5.
  int get staticGlyphPainterCount => _staticCache.staticGlyphCount;

  void _onTick(Duration elapsed) {
    _clockUs = elapsed.inMicroseconds;
    _ripples.removeWhere(
      (ripple) => (_clockUs - ripple.startedAtUs) >= _rippleDurationUs,
    );
    if (_ripples.isEmpty) {
      _ticker.stop();
      _clockUs = 0;
      _staticCache.clearRippleCache();
    }
    _paintRevision.value++;
  }

  void _stopAndClearRipples() {
    _ripples.clear();
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _clockUs = 0;
    _staticCache.clearRippleCache();
    _paintRevision.value++;
  }

  List<({Offset origin, double progress})> _snapshotActiveRipples() {
    if (_ripples.isEmpty) return const <({Offset origin, double progress})>[];
    return <({Offset origin, double progress})>[
      for (final ripple in _ripples)
        (
          origin: ripple.origin,
          progress: ((_clockUs - ripple.startedAtUs) / _rippleDurationUs)
              .clamp(0.0, 1.0),
        ),
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tokens = VelaAppearanceScope.of(context);
    _reduceMotion = tokens.reduceMotion;
    _oledPureBlack = tokens.oledPureBlack;
    if ((_reduceMotion || _oledPureBlack) &&
        (_ticker.isActive || _ripples.isNotEmpty)) {
      _stopAndClearRipples();
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_reduceMotion || _oledPureBlack) return;
    if (_ripples.length >= _maxRipples) {
      _ripples.removeAt(0);
    }
    _ripples.add((origin: event.localPosition, startedAtUs: _clockUs));
    if (!_ticker.isActive) {
      _ticker.start();
    }
    _paintRevision.value++;
  }

  @override
  void dispose() {
    _ripples.clear();
    _ticker.dispose();
    _paintRevision.dispose();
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
      final palette = AmbientTintColor.resolveHomeGlowPalette(
        ambientTintArgb: tintArgb,
      );
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: tokens.reduceMotion ? null : _handlePointerDown,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            RepaintBoundary(
              key: const ValueKey<String>('home-matrix-ambient-glow'),
              child: CustomPaint(
                painter: _HomeMatrixAmbientGlowPainter(palette: palette),
              ),
            ),
            RepaintBoundary(
              key: const ValueKey<String>('empty-stage-precision-grid'),
              child: CustomPaint(
                painter: _HomeMatrixPainter(
                  cache: _staticCache,
                  accentColor: tokens.accentColor,
                  palette: palette,
                  repaint: _paintRevision,
                  activeRipples: _snapshotActiveRipples,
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

class _HomeMatrixAmbientGlowPainter extends CustomPainter {
  const _HomeMatrixAmbientGlowPainter({required this.palette});

  final HomeAmbientGlowPalette palette;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final glows = palette.hasCoverTint
        ? <(Alignment center, double radius, Color color)>[
            (
              const Alignment(-0.48, 1.18),
              0.95,
              Color(palette.primaryGlowArgb),
            ),
            (
              const Alignment(0.45, 1.14),
              1.05,
              Color(palette.secondaryGlowArgb),
            ),
            (
              const Alignment(0.0, 1.30),
              1.25,
              Color(palette.bottomEdgeGlowArgb),
            ),
          ]
        : <(Alignment center, double radius, Color color)>[
            (
              const Alignment(-0.45, 1.20),
              1.00,
              Color(palette.secondaryGlowArgb),
            ),
            (
              const Alignment(0.45, 1.18),
              1.10,
              Color(palette.bottomEdgeGlowArgb),
            ),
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
  }

  @override
  bool shouldRepaint(_HomeMatrixAmbientGlowPainter oldDelegate) =>
      oldDelegate.palette != palette;
}

class _HomeMatrixPainter extends CustomPainter {
  _HomeMatrixPainter({
    required this.cache,
    required this.accentColor,
    required this.palette,
    required this.repaint,
    required this.activeRipples,
  }) : super(repaint: repaint);

  final _MatrixStaticCache cache;
  final Color accentColor;
  final HomeAmbientGlowPalette palette;
  final Listenable repaint;
  final List<({Offset origin, double progress})> Function() activeRipples;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final staticPicture = cache.obtainPicture(size: size);
    canvas.drawPicture(staticPicture);

    final ripples = activeRipples();
    if (ripples.isEmpty) return;

    final maxRadius = math.min(size.longestSide * 0.58, 520.0).clamp(
      180.0,
      520.0,
    );
    const bandHalfWidth = 64.0;
    final highlightColor = Color.lerp(Colors.white, accentColor, 0.55)!;
    final ringBaseColor = Color.lerp(
      accentColor,
      Color(palette.matrixAccentTintArgb),
      0.35,
    )!;

    for (final ripple in ripples) {
      final origin = ripple.origin;
      final rippleProgress = ripple.progress;
      if (rippleProgress <= 0.0 || rippleProgress >= 1.0) {
        continue;
      }

      final eased = Curves.easeOutCubic.transform(rippleProgress);
      final radius = eased * maxRadius;
      final envelope = math.sin(rippleProgress * math.pi).clamp(0.0, 1.0);
      if (envelope <= 0.001) continue;

      // Subtle radial ring wave halo.
      if (radius > 4.0) {
        final ringPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 22.0
          ..color = ringBaseColor.withValues(alpha: 0.08 * envelope);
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

      for (var row = minRow; row <= maxRow; row++) {
        final cy =
            row * _MatrixStaticCache.cellH + _MatrixStaticCache.cellH * 0.5;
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
          final painter = cache.rippleGlyphPainter(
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
  }

  @override
  bool shouldRepaint(_HomeMatrixPainter oldDelegate) =>
      oldDelegate.accentColor != accentColor ||
      oldDelegate.repaint != repaint ||
      (activeRipples().isNotEmpty && oldDelegate.palette != palette);
}

class _MatrixStaticCache {
  static const double cellW = 20.0;
  static const double cellH = 22.0;
  static const String alphabet = '0123456789ABCDEFabcdef.:+-/*';
  static const List<double> _staticAlphas = <double>[
    0.02,
    0.036,
    0.054,
    0.072,
    0.09,
  ];

  ui.Picture? _picture;
  Size _size = Size.zero;
  int _pictureBuildCount = 0;

  final Map<(int, int), TextPainter> _staticGlyphs = <(int, int), TextPainter>{};
  final Map<(int, int), TextPainter> _rippleGlyphs = <(int, int), TextPainter>{};

  int get pictureBuildCount => _pictureBuildCount;
  int get staticGlyphCount => _staticGlyphs.length;

  static int cellHash(int col, int row) =>
      ((col * 73856093) ^ (row * 19349663)) & 0x7fffffff;

  TextPainter _staticGlyphPainter({
    required int glyphIndex,
    required int bucket,
  }) {
    final key = (glyphIndex, bucket);
    return _staticGlyphs.putIfAbsent(key, () {
      return TextPainter(
        text: TextSpan(
          text: alphabet[glyphIndex],
          style: TextStyle(
            color: Colors.white.withValues(alpha: _staticAlphas[bucket]),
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

  TextPainter rippleGlyphPainter({
    required int glyphIndex,
    required Color color,
  }) {
    final key = (glyphIndex, color.toARGB32());
    return _rippleGlyphs.putIfAbsent(key, () {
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

  ui.Picture obtainPicture({required Size size}) {
    if (_picture != null && _size == size) {
      return _picture!;
    }
    _picture?.dispose();
    _size = size;
    _pictureBuildCount++;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);

    final cols = (size.width / cellW).ceil();
    final rows = (size.height / cellH).ceil();

    for (var row = 0; row < rows; row++) {
      for (var col = 0; col < cols; col++) {
        final hash = cellHash(col, row);
        if (hash % 7 == 0) continue;

        final cloud = (0.5 +
                0.28 * math.sin(col * 0.23 + row * 0.14) +
                0.22 * math.cos(col * 0.11 - row * 0.27))
            .clamp(0.0, 1.0);

        final bucket = (cloud * 4.99).floor().clamp(0, 4);
        final painter = _staticGlyphPainter(
          glyphIndex: hash % alphabet.length,
          bucket: bucket,
        );
        painter.paint(canvas, Offset(col * cellW + 4.0, row * cellH + 4.0));
      }
    }

    _picture = recorder.endRecording();
    return _picture!;
  }

  void clearRippleCache() {
    for (final painter in _rippleGlyphs.values) {
      painter.dispose();
    }
    _rippleGlyphs.clear();
  }

  void dispose() {
    _picture?.dispose();
    _picture = null;
    for (final painter in _staticGlyphs.values) {
      painter.dispose();
    }
    _staticGlyphs.clear();
    clearRippleCache();
  }
}
