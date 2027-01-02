import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

/// Texture and on-demand ripples over the shared chromatic canvas.
/// Dark: cloud-masked glyphs or film grain. Light: subtle charcoal texture.
class HomeMatrixBackground extends StatefulWidget {
  const HomeMatrixBackground({
    super.key,
    this.ambientTintArgb,
    this.workspaceIntensity,
    this.cinemaHeroTint,
    this.cinemaHeroLeftTint,
    this.cinemaHeroEdge,
    this.child,
  });

  final ValueListenable<int?>? ambientTintArgb;

  /// Null preserves legacy pointer-down behavior. Zero keeps just the glow.
  final double? workspaceIntensity;

  /// Only the precision cinema stage replaces the cipher field with film grain.
  final double? cinemaHeroEdge;
  final ValueListenable<int?>? cinemaHeroTint;
  final ValueListenable<int?>? cinemaHeroLeftTint;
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
  ui.Image? _grain;
  final List<({Offset origin, int startedAtUs})> _ripples = <({Offset origin, int startedAtUs})>[];

  int _clockUs = 0;
  bool _reduceMotion = false;
  bool _oledPureBlack = false;
  bool _light = false;

  /// Exposed for tests verifying 0% idle wakeup.
  bool get isAnimating => _ticker.isActive;

  /// Exposed for tests verifying ripple lifecycle cleanup.
  Offset? get activeRippleOrigin => _ripples.isEmpty ? null : _ripples.last.origin;

  /// Exposed for tests verifying bounded concurrent ripple slots.
  int get activeRippleCount => _ripples.length;

  /// Exposed for tests verifying static Picture cache stability across tint changes.
  int get staticPictureBuildCount => _staticCache.pictureBuildCount;

  /// Exposed for tests verifying whole-row TextPainter baking count (1 per row).
  int get staticRowPainterCount => _staticCache.staticRowPainterCount;

  /// Backwards-compatible alias for [staticRowPainterCount].
  int get staticGlyphPainterCount => _staticCache.staticRowPainterCount;

  /// Exposed for tests verifying static Picture build latency (< 5 ms target).
  Duration get lastStaticBuildDuration => _staticCache.lastBuildDuration;

  void _onTick(Duration elapsed) {
    _clockUs = elapsed.inMicroseconds;
    _ripples.removeWhere((ripple) => (_clockUs - ripple.startedAtUs) >= _rippleDurationUs);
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
          progress: ((_clockUs - ripple.startedAtUs) / _rippleDurationUs).clamp(0.0, 1.0),
        ),
    ];
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tokens = VelaAppearanceScope.of(context);
    _reduceMotion = tokens.reduceMotion || MediaQuery.maybeDisableAnimationsOf(context) == true;
    if (tokens.isLight != _light || tokens.oledPureBlack) {
      _grain?.dispose();
      _grain = null;
      _light = tokens.isLight;
    }
    _oledPureBlack = tokens.oledPureBlack;
    if ((_reduceMotion || _oledPureBlack) && (_ticker.isActive || _ripples.isNotEmpty)) {
      _stopAndClearRipples();
    }
  }

  @override
  void didUpdateWidget(HomeMatrixBackground oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.cinemaHeroEdge == null && _grain != null) {
      _grain!.dispose();
      _grain = null;
    }
    if ((widget.workspaceIntensity == 0 ||
            (widget.cinemaHeroEdge == null) != (oldWidget.cinemaHeroEdge == null)) &&
        _ripples.isNotEmpty) {
      _stopAndClearRipples();
    }
  }

  void _startRipple(Offset position) {
    if (_reduceMotion || _oledPureBlack || widget.workspaceIntensity == 0) {
      return;
    }
    if (_ripples.length >= _maxRipples) {
      _ripples.removeAt(0);
    }
    _ripples.add((origin: position, startedAtUs: _clockUs));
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
    _grain?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    if (tokens.oledPureBlack) {
      return widget.child ?? const SizedBox.shrink();
    }

    Widget buildLayer(int? tintArgb) {
      final palette = AmbientTintColor.resolveHomeGlowPalette(ambientTintArgb: tintArgb);
      final intensity = widget.workspaceIntensity;
      final layers = Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (widget.cinemaHeroEdge != null) ...[
            _cinemaLight(
              widget.cinemaHeroLeftTint,
              _reduceMotion,
              name: 'cinema-hero-left-light',
              x: -0.39,
              upper: true,
            ),
            _cinemaLight(
              widget.cinemaHeroTint,
              _reduceMotion,
              name: 'cinema-hero-light',
              x: 0.36,
              upper: true,
            ),
            _cinemaLight(
              widget.ambientTintArgb,
              _reduceMotion,
              name: 'cinema-recent-light',
              x: -0.39,
              upper: false,
            ),
            if (!_light)
              RepaintBoundary(
                key: const ValueKey('cinema-film-grain'),
                child: RawImage(
                  image: _grain ??= _filmTile(tokens),
                  repeat: ImageRepeat.repeat,
                  fit: BoxFit.none,
                  filterQuality: FilterQuality.none,
                ),
              ),
            RepaintBoundary(
              child: CustomPaint(
                key: const ValueKey('cinema-ripple'),
                painter: _CinemaDots(_paintRevision, _snapshotActiveRipples, tokens.accentColor),
              ),
            ),
          ] else ...[
            RepaintBoundary(
              key: const ValueKey<String>('home-matrix-ambient-glow'),
              child: intensity != null
                  ? _workspaceGlow(palette, _reduceMotion)
                  : CustomPaint(painter: _HomeMatrixAmbientGlowPainter(palette: palette)),
            ),
            if (intensity != 0)
              RepaintBoundary(
                key: const ValueKey<String>('empty-stage-precision-grid'),
                child: CustomPaint(
                  painter: _HomeMatrixPainter(
                    cache: _staticCache,
                    ink: tokens.textPrimaryColor.withValues(alpha: _light ? .009 : intensity ?? 1),
                    light: _light,
                    accentColor: tokens.accentColor,
                    palette: palette,
                    repaint: _paintRevision,
                    activeRipples: _snapshotActiveRipples,
                  ),
                ),
              ),
          ],
          ?widget.child,
        ],
      );
      if (intensity != null) {
        // Allow descendant cards, buttons and scroll drags to win the arena.
        return GestureDetector(
          excludeFromSemantics: true,
          behavior: HitTestBehavior.opaque,
          onTapUp: _reduceMotion || intensity == 0
              ? null
              : (event) => _startRipple(event.localPosition),
          child: layers,
        );
      }
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _reduceMotion ? null : (event) => _startRipple(event.localPosition),
        child: layers,
      );
    }

    final tintListenable = widget.ambientTintArgb;
    if (tintListenable == null || widget.cinemaHeroEdge != null) return buildLayer(null);
    return ValueListenableBuilder<int?>(
      valueListenable: tintListenable,
      builder: (context, argb, _) => buildLayer(argb),
    );
  }

  // Rasterize only a small tile, independent of viewport size and tint.
  ui.Image _filmTile(VelaVisualTokens tokens) {
    const side = 160;
    const pointCount = (side * side) ~/ 10; // 10% coverage (~2,560 points)
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final random = math.Random(73);
    final points = Float32List(pointCount * 2);
    for (var i = 0; i < points.length; i++) {
      points[i] = random.nextInt(side) + 0.5;
    }
    final paint = Paint()..strokeWidth = 1;
    void scatter(Color ink) =>
        canvas.drawRawPoints(ui.PointMode.points, points, paint..color = ink);
    scatter(tokens.textPrimaryColor.withValues(alpha: _light ? .035 : .010));
    if (!_light) {
      points.shuffle(random);
      scatter(tokens.curtainColor.withValues(alpha: .032));
    }
    final picture = recorder.endRecording();
    final tile = picture.toImageSync(side, side);
    picture.dispose();
    return tile;
  }

  Widget _cinemaLight(
    ValueListenable<int?>? tint,
    bool reduceMotion, {
    required String name,
    required double x,
    required bool upper,
  }) {
    if (tint == null) return const SizedBox.shrink();
    return RepaintBoundary(
      child: ValueListenableBuilder<int?>(
        valueListenable: tint,
        builder: (context, argb, _) {
          if (argb == null) return const SizedBox.shrink();
          final target = Color(AmbientTintColor.clampAmbientTintArgb(argb)).withValues(
            alpha: _light
                ? (upper ? .32 : .24)
                : upper
                ? .38
                : .27,
          );
          Widget light(Color color) {
            return Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: upper ? widget.cinemaHeroEdge! - 240 : null,
                  bottom: upper ? null : -200,
                  height: upper ? 520 : 660,
                  child: Transform.scale(
                    scaleX: 1.75,
                    child: DecoratedBox(
                      key: ValueKey(name),
                      decoration: BoxDecoration(
                        gradient: RadialGradient(
                          center: Alignment(x, 0),
                          radius: 0.5,
                          colors: [
                            color,
                            color.withValues(alpha: color.a * 0.48),
                            color.withValues(alpha: 0),
                          ],
                          stops: const [0, 0.44, 1],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            );
          }

          if (reduceMotion) return light(target);
          return TweenAnimationBuilder<Color?>(
            tween: ColorTween(begin: target.withValues(alpha: 0), end: target),
            duration: const Duration(milliseconds: 600),
            curve: Curves.easeInOut,
            builder: (context, value, _) => light(value!),
          );
        },
      ),
    );
  }

  Widget _workspaceGlow(HomeAmbientGlowPalette palette, bool reduceMotion) {
    Widget glow(Color color) => DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          // Keep the glow visible in the space between cinema and the shelves.
          center: const Alignment(0, 0.38),
          radius: 1.25,
          stops: const [0, 0.5, 1],
          colors: [
            color,
            color.withValues(alpha: color.a * 0.64),
            color.withValues(alpha: 0),
          ],
        ),
      ),
    );
    final target = Color(
      palette.hasCoverTint ? palette.primaryGlowArgb : palette.bottomEdgeGlowArgb,
    );
    if (reduceMotion) return glow(target);
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(begin: target, end: target),
      duration: const Duration(milliseconds: 600),
      curve: Curves.easeInOut,
      builder: (context, color, _) => glow(color!),
    );
  }
}

class _CinemaDots extends CustomPainter {
  _CinemaDots(Listenable repaint, this.ripples, this.accent) : super(repaint: repaint);

  final List<({Offset origin, double progress})> Function() ripples;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    const step = 12.0;
    const band = 42.0;
    final ink = Paint();
    final color = Color.lerp(VelaVisualTokensFlutterX.glint, accent, 0.55)!;
    for (final (:origin, :progress) in ripples()) {
      final radius = Curves.easeOutCubic.transform(progress) * 180;
      final alpha = math.sin(math.pi * progress) * 0.62;
      final bounds = Rect.fromCircle(
        center: origin,
        radius: radius + band,
      ).intersect(Offset.zero & size);
      for (var y = (bounds.top / step).ceil() * step; y < bounds.bottom; y += step) {
        for (var x = (bounds.left / step).ceil() * step; x < bounds.right; x += step) {
          final point = Offset(x, y);
          final weight = 1 - ((point - origin).distance - radius).abs() / band;
          if (weight <= 0) continue;
          ink.color = color.withValues(alpha: alpha * weight * weight);
          canvas.drawCircle(point, 1, ink);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_CinemaDots oldDelegate) => oldDelegate.accent != accent;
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
            (const Alignment(-0.48, 1.18), 0.95, Color(palette.primaryGlowArgb)),
            (const Alignment(0.45, 1.14), 1.05, Color(palette.secondaryGlowArgb)),
            (const Alignment(0.0, 1.30), 1.25, Color(palette.bottomEdgeGlowArgb)),
          ]
        : <(Alignment center, double radius, Color color)>[
            (const Alignment(-0.45, 1.20), 1.00, Color(palette.secondaryGlowArgb)),
            (const Alignment(0.45, 1.18), 1.10, Color(palette.bottomEdgeGlowArgb)),
          ];
    for (final (center, radius, color) in glows) {
      final gradient = RadialGradient(
        center: center,
        radius: radius,
        colors: <Color>[color, color.withValues(alpha: 0)],
      );
      canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    }
  }

  @override
  bool shouldRepaint(_HomeMatrixAmbientGlowPainter oldDelegate) => oldDelegate.palette != palette;
}

class _HomeMatrixPainter extends CustomPainter {
  _HomeMatrixPainter({
    required this.cache,
    required this.ink,
    required this.light,
    required this.accentColor,
    required this.palette,
    required this.repaint,
    required this.activeRipples,
  }) : super(repaint: repaint);

  final _MatrixStaticCache cache;
  final Color ink;
  final bool light;
  final Color accentColor;
  final HomeAmbientGlowPalette palette;
  final Listenable repaint;
  final List<({Offset origin, double progress})> Function() activeRipples;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final staticPicture = cache.obtainPicture(size, ink, light);
    canvas.drawPicture(staticPicture);

    final ripples = activeRipples();
    if (ripples.isEmpty) return;

    final maxRadius = math.min(size.longestSide * 0.58, 520.0).clamp(180.0, 520.0);
    const bandHalfWidth = 64.0;
    final highlightColor = Color.lerp(ink, accentColor, 0.55)!;
    final ringBaseColor = Color.lerp(accentColor, Color(palette.matrixAccentTintArgb), 0.35)!;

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
      final minCol = math.max(0, ((origin.dx - outer) / _MatrixStaticCache.cellW).floor());
      final maxCol = math.min(
        (size.width / _MatrixStaticCache.cellW).floor(),
        ((origin.dx + outer) / _MatrixStaticCache.cellW).ceil(),
      );
      final minRow = math.max(0, ((origin.dy - outer) / _MatrixStaticCache.cellH).floor());
      final maxRow = math.min(
        (size.height / _MatrixStaticCache.cellH).ceil() - 1,
        ((origin.dy + outer) / _MatrixStaticCache.cellH).ceil(),
      );

      for (var row = minRow; row <= maxRow; row++) {
        final cy = row * _MatrixStaticCache.cellH + _MatrixStaticCache.cellH * 0.5;
        for (var col = minCol; col <= maxCol; col++) {
          final hash = _MatrixStaticCache.cellHash(col, row);
          final cx = col * _MatrixStaticCache.cellW + _MatrixStaticCache.cellW * 0.5;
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
              col * _MatrixStaticCache.cellW + _MatrixStaticCache.gridPadding,
              row * _MatrixStaticCache.cellH + _MatrixStaticCache.gridPadding,
            ),
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_HomeMatrixPainter oldDelegate) =>
      oldDelegate.ink != ink ||
      oldDelegate.light != light ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.repaint != repaint ||
      (activeRipples().isNotEmpty && oldDelegate.palette != palette);
}

class _MatrixStaticCache {
  static const double fontSize = 11.0;
  static const double cellW = 8.8;
  static const double cellH = 14.8;
  static const double gridPadding = 2.0;
  static const String alphabet = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';

  static const List<({Alignment center, double radius, double alpha})> _softCloudLayers =
      <({Alignment center, double radius, double alpha})>[
        (center: Alignment(-0.72, -0.52), radius: 0.78, alpha: 0.068),
        (center: Alignment(0.64, -0.38), radius: 0.86, alpha: 0.062),
        (center: Alignment(-0.18, 0.08), radius: 0.92, alpha: 0.056),
        (center: Alignment(0.76, 0.56), radius: 0.74, alpha: 0.066),
        (center: Alignment(-0.56, 0.68), radius: 0.82, alpha: 0.060),
        (center: Alignment(0.14, -0.78), radius: 0.62, alpha: 0.052),
      ];

  ui.Picture? _picture;
  Size _size = Size.zero;
  Color? _ink;
  bool? _light;
  int _pictureBuildCount = 0;
  int _staticRowPainterCount = 0;
  Duration _lastBuildDuration = Duration.zero;
  double? _cachedLetterSpacing;

  final Map<(int, int), TextPainter> _rippleGlyphs = <(int, int), TextPainter>{};

  int get pictureBuildCount => _pictureBuildCount;
  int get staticRowPainterCount => _staticRowPainterCount;
  Duration get lastBuildDuration => _lastBuildDuration;

  static int cellHash(int col, int row) {
    var h = (col * 73856093) ^ (row * 19349663);
    h = (h ^ (h >> 16)) * 0x45d9f3b;
    h = h ^ (h >> 16);
    return h & 0x7fffffff;
  }

  double _resolveLetterSpacing() {
    final cached = _cachedLetterSpacing;
    if (cached != null) return cached;
    final probe = TextPainter(
      text: const TextSpan(
        text: '0123456789',
        style: TextStyle(
          fontSize: fontSize,
          height: 1.0,
          fontFamily: 'Consolas',
          fontFamilyFallback: <String>['Microsoft YaHei UI', 'monospace'],
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final charWidth = probe.width / 10.0;
    probe.dispose();
    final spacing = cellW - charWidth;
    _cachedLetterSpacing = spacing;
    return spacing;
  }

  TextPainter rippleGlyphPainter({required int glyphIndex, required Color color}) {
    final key = (glyphIndex, color.toARGB32());
    return _rippleGlyphs.putIfAbsent(key, () {
      return TextPainter(
        text: TextSpan(
          text: alphabet[glyphIndex],
          style: TextStyle(
            color: color,
            fontSize: fontSize,
            height: 1.0,
            fontFamily: 'Consolas',
            fontFamilyFallback: const <String>['Microsoft YaHei UI', 'monospace'],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
    });
  }

  ui.Picture obtainPicture(Size size, Color ink, bool light) {
    if (_picture != null && _size == size && _ink == ink && _light == light) {
      return _picture!;
    }
    final sw = Stopwatch()..start();
    _picture?.dispose();
    _size = size;
    _ink = ink;
    _light = light;
    _pictureBuildCount++;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final rect = Offset.zero & size;

    final cols = (size.width / cellW).ceil() + 1;
    final rows = (size.height / cellH).ceil();
    _staticRowPainterCount = rows;

    if (rows > 0 && cols > 0) {
      final letterSpacing = _resolveLetterSpacing();
      final rowStyle = TextStyle(
        color: ink,
        fontSize: fontSize,
        height: 1.0,
        letterSpacing: letterSpacing,
        fontFamily: 'Consolas',
        fontFamilyFallback: const <String>['Microsoft YaHei UI', 'monospace'],
      );

      canvas.saveLayer(rect, Paint());
      final rowBuffer = StringBuffer();
      for (var row = 0; row < rows; row++) {
        rowBuffer.clear();
        for (var col = 0; col < cols; col++) {
          final hash = cellHash(col, row);
          rowBuffer.write(alphabet[hash % alphabet.length]);
        }
        final rowPainter = TextPainter(
          text: TextSpan(text: rowBuffer.toString(), style: rowStyle),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        rowPainter.paint(canvas, Offset(gridPadding, row * cellH + gridPadding));
        rowPainter.dispose();
      }

      canvas.saveLayer(rect, Paint()..blendMode = BlendMode.dstIn);
      if (!light) {
        canvas.drawRect(rect, Paint()..color = ink.withValues(alpha: .022));
        for (final cloud in _softCloudLayers) {
          final gradient = RadialGradient(
            center: cloud.center,
            radius: cloud.radius,
            colors: <Color>[
              ink.withValues(alpha: cloud.alpha),
              ink.withValues(alpha: cloud.alpha * .45),
              ink.withValues(alpha: 0),
            ],
            stops: const <double>[0.0, 0.48, 1.0],
          );
          canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
        }
      } else {
        // Gentle top & edge fade so light precision grid reads as subtle tactile shimmer.
        final fade = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const <double>[0.0, 0.24, 0.78, 1.0],
          colors: <Color>[
            ink.withValues(alpha: 0),
            ink.withValues(alpha: .85),
            ink.withValues(alpha: .72),
            ink.withValues(alpha: .15),
          ],
        );
        canvas.drawRect(rect, Paint()..shader = fade.createShader(rect));
      }
      canvas.restore();
      canvas.restore();
    }

    _picture = recorder.endRecording();
    sw.stop();
    _lastBuildDuration = sw.elapsed;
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
    clearRippleCache();
  }
}
