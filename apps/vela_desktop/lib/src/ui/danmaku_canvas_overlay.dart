import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmaku_layout_engine.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';

/// 120Hz+ high-refresh transparent danmaku overlay rendered directly on the
/// Flutter overlay window above Plan B Vulkan video.
///
/// Uses Stage 0 `DanmakuArray` velocity-aware lane assignment so dense scenes
/// (e.g. Ave Mujica) never overlap, jump lanes mid-flight, or obscure faces.
class DanmakuCanvasOverlay extends StatefulWidget {
  const DanmakuCanvasOverlay({
    super.key,
    required this.repaintListenable,
    required this.pipeline,
    required this.positionProvider,
    required this.visible,
    required this.opacity,
    required this.displayAreaFraction,
    this.maxVisibleLanes = 12,
    this.maxScreenDanmaku = 28,
    this.fontScale = 1.0,
    this.scrollSpeed = 1.0,
    this.scaleWithScreen = true,
    this.avoidSubtitles = false,
    this.fontFamily = 'Microsoft YaHei UI',
    this.bold = true,
    this.strokeStyle = DanmakuStrokeStyle.outline,
  });

  final Listenable repaintListenable;
  final DanmakuPipeline pipeline;
  final Duration Function() positionProvider;
  final bool visible;
  final double opacity;
  final double displayAreaFraction;
  final int maxVisibleLanes;
  final int maxScreenDanmaku;
  final double fontScale;
  final double scrollSpeed;
  final bool scaleWithScreen;
  final bool avoidSubtitles;
  final String fontFamily;
  final bool bold;
  final DanmakuStrokeStyle strokeStyle;

  @override
  State<DanmakuCanvasOverlay> createState() => _DanmakuCanvasOverlayState();
}

@visibleForTesting
abstract interface class DanmakuCanvasOverlayDebugHandle {
  int get spriteCacheLength;
  List<String> get spriteCacheKeys;
  double get maxItemLifetimeSec;
}

class _DanmakuCanvasOverlayState extends State<DanmakuCanvasOverlay>
    implements DanmakuCanvasOverlayDebugHandle {
  // The painter (and its expensive layout/text caches) must survive parent
  // rebuilds; recreating it per build re-lays out the whole danmaku timeline
  // and collapses the overlay to single-digit FPS on dense episodes.
  late final _DanmakuPainter _painter = _DanmakuPainter(
    repaint: widget.repaintListenable,
    pipeline: widget.pipeline,
    positionProvider: widget.positionProvider,
    opacity: widget.opacity,
    displayAreaFraction: widget.displayAreaFraction,
    maxVisibleLanes: widget.maxVisibleLanes,
    maxScreenDanmaku: widget.maxScreenDanmaku,
    fontScale: widget.fontScale,
    scrollSpeed: widget.scrollSpeed,
    scaleWithScreen: widget.scaleWithScreen,
    avoidSubtitles: widget.avoidSubtitles,
    fontFamily: widget.fontFamily,
    bold: widget.bold,
    strokeStyle: widget.strokeStyle,
  );

  void _syncPainter() {
    final painter = _painter;
    if (!identical(painter.pipeline, widget.pipeline)) {
      painter.pipeline = widget.pipeline;
      painter.clearCaches();
    }
    if (painter.fontFamily != widget.fontFamily || painter.bold != widget.bold) {
      painter.fontFamily = widget.fontFamily;
      painter.bold = widget.bold;
      painter.clearCaches();
    }
    if (painter.strokeStyle != widget.strokeStyle) {
      painter.strokeStyle = widget.strokeStyle;
      painter._disposeSprites();
    }
    painter.positionProvider = widget.positionProvider;
    painter.opacity = widget.opacity;
    painter.displayAreaFraction = widget.displayAreaFraction;
    painter.maxVisibleLanes = widget.maxVisibleLanes;
    painter.maxScreenDanmaku = widget.maxScreenDanmaku;
    painter.fontScale = widget.fontScale;
    painter.scrollSpeed = widget.scrollSpeed;
    painter.scaleWithScreen = widget.scaleWithScreen;
    painter.avoidSubtitles = widget.avoidSubtitles;
  }

  @override
  int get spriteCacheLength => _painter._spriteCache.length;

  @override
  List<String> get spriteCacheKeys =>
      List<String>.unmodifiable(_painter._spriteCache.keys);

  @override
  double get maxItemLifetimeSec => _painter._maxItemLifetimeSec;

  @override
  void dispose() {
    _painter.clearCaches();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) {
      return const SizedBox.shrink();
    }
    _syncPainter();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if ((_painter.dpr - dpr).abs() > 0.01) {
      _painter.dpr = dpr;
      _painter.clearCaches();
    }
    return RepaintBoundary(
      child: CustomPaint(
        painter: _painter,
        size: Size.infinite,
      ),
    );
  }
}

class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter({
    required Listenable repaint,
    required this.pipeline,
    required this.positionProvider,
    required this.opacity,
    required this.displayAreaFraction,
    required this.maxVisibleLanes,
    required this.maxScreenDanmaku,
    required this.fontScale,
    required this.scrollSpeed,
    required this.scaleWithScreen,
    required this.avoidSubtitles,
    required this.fontFamily,
    required this.bold,
    required this.strokeStyle,
  }) : super(repaint: repaint);

  DanmakuPipeline pipeline;
  Duration Function() positionProvider;
  double opacity;
  double displayAreaFraction;
  int maxVisibleLanes;
  int maxScreenDanmaku;
  double fontScale;
  double scrollSpeed;
  bool scaleWithScreen;
  bool avoidSubtitles;
  String fontFamily;
  bool bold;
  DanmakuStrokeStyle strokeStyle;
  double dpr = 1.0;

  void clearCaches() {
    _cachedLayout = const <DanmakuLayoutItem>[];
    _cachedRevision = -1;
    _cachedStyleSignature = '';
    _maxItemLifetimeSec = 16.0;
    _disposeSprites();
    _widthCache.clear();
  }

  void _disposeSprites() {
    for (final sprite in _spriteCache.values) {
      sprite.image.dispose();
    }
    _spriteCache.clear();
  }

  static const double _referenceCanvasHeight = 1080.0;
  static const double _referenceFontSize = 38.0;
  static const double _nonScaledReferenceFontSize = 32.0;
  static const List<String> _fontFamilyFallback = <String>[
    'Microsoft YaHei UI',
    'sans-serif',
  ];

  // Lane pitch in multiples of the font size; matches Bilibili's tighter rows.
  static const double _lanePitch = 1.5;

  // Pre-composited sprites: outline + fill are rasterized opaquely once, then
  // drawn with group opacity. This matches libass `\alpha` semantics and keeps
  // the fill bright (tinting the fill itself would darken it under the outline).
  final Map<String, _DanmakuSprite> _spriteCache = <String, _DanmakuSprite>{};
  final Map<String, double> _widthCache = <String, double>{};
  final Set<String> _inFrameKeys = <String>{};
  final Paint _imagePaint = Paint()..filterQuality = FilterQuality.low;

  // Cached deterministic DanmakuArray layout.
  List<DanmakuLayoutItem> _cachedLayout = const <DanmakuLayoutItem>[];
  int _cachedRevision = -1;
  int _cachedWidth = -1;
  int _cachedHeight = -1;
  double _cachedArea = -1.0;
  int _cachedMaxLanes = -1;
  double _maxItemLifetimeSec = 16.0;
  String _cachedFallbackSignature = '';
  String _cachedStyleSignature = '';

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final now = positionProvider();
    final nowSec = now.inMicroseconds / 1000000.0;
    final items = _ensureLayout(size, now);
    if (items.isEmpty) return;

    final minStartSec = nowSec - _maxItemLifetimeSec;

    // Binary search first item whose startTimeSec >= minStartSec, then walk
    // backwards slightly to catch fixed/long-duration overlap cleanly.
    var idx = _lowerBoundStart(items, minStartSec);
    if (idx > 0) idx--;

    _inFrameKeys.clear();
    _imagePaint.color =
        Color.fromRGBO(255, 255, 255, opacity.clamp(0.0, 1.0));

    for (var i = idx; i < items.length; i++) {
      final item = items[i];
      if (item.startTimeSec > nowSec) break;

      // Scrolling comments are culled purely by geometry below, so a stale or
      // mismatched lifetime can never erase them before they exit the canvas.
      // Fixed comments still end on their scheduled lifetime.
      final isFixed = item.comment.mode == DanmakuMode.topFixed ||
          item.comment.mode == DanmakuMode.bottomFixed;
      if (isFixed && item.endTimeSec < nowSec) continue;

      final comment = item.comment;
      final elapsed = nowSec - item.startTimeSec;

      if (isFixed) {
        // Center on the rasterized glyph width instead of the layout estimate
        // so merged `xN` labels sit exactly in the middle of the stage.
        final sprite = _obtainSprite(item);
        _inFrameKeys.add(sprite.key);
        final fillWidth = sprite.width - sprite.pad * 2;
        final x = (size.width - fillWidth) * 0.5;
        _paintComment(canvas, item, sprite, Offset(x, item.y));
        continue;
      }

      final x = comment.mode == DanmakuMode.reverseScrollLtr
          ? -item.width + elapsed * item.velocity
          : size.width - elapsed * item.velocity;
      if (x + item.width < -16 || x > size.width + 16) continue;

      final sprite = _obtainSprite(item);
      _inFrameKeys.add(sprite.key);
      _paintComment(canvas, item, sprite, Offset(x, item.y));
    }

    while (_spriteCache.length > 320) {
      String? victimKey;
      for (final candidateKey in _spriteCache.keys) {
        if (!_inFrameKeys.contains(candidateKey)) {
          victimKey = candidateKey;
          break;
        }
      }
      if (victimKey == null) break;
      _spriteCache.remove(victimKey)?.image.dispose();
    }
    _inFrameKeys.clear();
    if (_widthCache.length > 2400) {
      _widthCache.clear();
    }
  }

  List<DanmakuLayoutItem> _ensureLayout(Size size, Duration now) {
    final w = size.width.round();
    final h = size.height.round();
    final styleSignature =
        '${fontScale.toStringAsFixed(2)}|${scrollSpeed.toStringAsFixed(2)}|$scaleWithScreen|$avoidSubtitles|$fontFamily|${bold ? 1 : 0}|${strokeStyle.name}';
    final referenceFont = scaleWithScreen
        ? _referenceFontSize * size.height / _referenceCanvasHeight
        : _nonScaledReferenceFontSize;
    final baseFontSize = math.max(10.0, referenceFont * fontScale);
    final scale = baseFontSize / _referenceFontSize;
    final baseScrollSec =
        DanmakuLayoutEngine.defaultScrollDuration.inMicroseconds / 1000000.0;
    // Constant pixel speed across window sizes: a 1920-wide stage keeps the
    // 14s baseline, smaller stages (e.g. the 640-wide PiP) complete sooner so
    // glyphs do not crawl relative to the normal window.
    final scrollDuration = Duration(
      microseconds: math.max(
        1,
        (baseScrollSec * (w / 1920.0) / math.max(0.1, scrollSpeed)) * 1000000,
      ).round(),
    );
    final bottomPadding = avoidSubtitles
        ? math.max(40.0, size.height * 0.15)
        : 32.0 * scale;

    final pipe = pipeline;
    if (pipe is VelaDanmakuPipeline) {
      final rev = pipe.timelineRevision;
      final effectiveLanes =
          math.min(maxVisibleLanes, pipe.filterConfig.maxVisibleLanes);
      if (_cachedRevision == rev &&
          _cachedWidth == w &&
          _cachedHeight == h &&
          (_cachedArea - displayAreaFraction).abs() < 0.001 &&
          _cachedMaxLanes == effectiveLanes &&
          _cachedStyleSignature == styleSignature) {
        return _cachedLayout;
      }

      final comments = pipe.mergedComments;
      final mergeCounts = <String, int>{};
      for (final c in comments) {
        final count = pipe.mergeCountFor(c.id);
        if (count > 1) {
          mergeCounts[c.id] = count;
        }
      }

      _cachedLayout = DanmakuLayoutEngine.layout(
        comments: comments,
        mergeCounts: mergeCounts,
        canvasWidth: size.width,
        canvasHeight: size.height,
        measureWidth: _measureTextWidth,
        displayAreaFraction: displayAreaFraction,
        maxVisibleLanes: effectiveLanes,
        maxScreenDanmaku: maxScreenDanmaku,
        baseFontSize: baseFontSize,
        laneHeight: baseFontSize * _lanePitch,
        topPadding: 0,
        bottomPadding: bottomPadding,
        horizontalGap: 12.0 * scale,
        scrollDuration: scrollDuration,
      );
      _cachedRevision = rev;
      _cachedWidth = w;
      _cachedHeight = h;
      _cachedArea = displayAreaFraction;
      _cachedMaxLanes = effectiveLanes;
      _cachedStyleSignature = styleSignature;
      _updateMaxItemLifetime(_cachedLayout);
      return _cachedLayout;
    }

    // Fallback for generic/fake DanmakuPipeline implementations (e.g. widget tests).
    final window = pipe.queryWindow(
      now,
      lookbehind: DanmakuLayoutEngine.defaultScrollDuration,
      lookahead: const Duration(milliseconds: 150),
    );
    final signature = window.isEmpty
        ? ''
        : '${window.length}:${window.first.id}:${window.last.id}';
    if (_cachedFallbackSignature == signature &&
        _cachedWidth == w &&
        _cachedHeight == h &&
        (_cachedArea - displayAreaFraction).abs() < 0.001 &&
        _cachedMaxLanes == maxVisibleLanes &&
        _cachedStyleSignature == styleSignature) {
      return _cachedLayout;
    }

    _cachedLayout = DanmakuLayoutEngine.layout(
      comments: window,
      canvasWidth: size.width,
      canvasHeight: size.height,
      measureWidth: _measureTextWidth,
      displayAreaFraction: displayAreaFraction,
      maxVisibleLanes: maxVisibleLanes,
      maxScreenDanmaku: maxScreenDanmaku,
      baseFontSize: baseFontSize,
      laneHeight: baseFontSize * _lanePitch,
      topPadding: 0,
      bottomPadding: bottomPadding,
      horizontalGap: 12.0 * scale,
      scrollDuration: scrollDuration,
    );
    _cachedFallbackSignature = signature;
    _cachedWidth = w;
    _cachedHeight = h;
    _cachedArea = displayAreaFraction;
    _cachedMaxLanes = maxVisibleLanes;
    _cachedStyleSignature = styleSignature;
    _updateMaxItemLifetime(_cachedLayout);
    return _cachedLayout;
  }

  void _updateMaxItemLifetime(List<DanmakuLayoutItem> items) {
    var maxLife = 0.0;
    for (final item in items) {
      final life = item.endTimeSec - item.startTimeSec;
      if (life > maxLife) maxLife = life;
    }
    _maxItemLifetimeSec = (maxLife + 2.0).clamp(8.0, 120.0);
  }

  double _measureTextWidth(String text, double fontSize) {
    final key =
        '$text|${fontSize.toStringAsFixed(1)}|$fontFamily|${bold ? 1 : 0}';
    return _widthCache.putIfAbsent(key, () {
      final tp = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: fontSize,
            fontFamily: fontFamily,
            fontFamilyFallback: _fontFamilyFallback,
            fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
            height: 1.2,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      return tp.width;
    });
  }

  static int _lowerBoundStart(List<DanmakuLayoutItem> list, double targetSec) {
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].startTimeSec < targetSec) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _paintComment(
    Canvas canvas,
    DanmakuLayoutItem item,
    _DanmakuSprite sprite,
    Offset offset,
  ) {
    if (item.comment.isSelf) {
      final textW = sprite.width - sprite.pad * 2;
      final textH = sprite.height - sprite.pad * 2;
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(offset.dx - 6, offset.dy - 2, textW + 12, textH + 4),
        const Radius.circular(6),
      );
      canvas.drawRRect(
        pill,
        Paint()
          ..color = const Color(0x6612B5F5)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRRect(
        pill,
        Paint()
          ..color = const Color(0xCC12B5F5)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    }
    // Sprites are rasterized at dpr resolution; draw them into their logical
    // bounds with group alpha via `_imagePaint` so the opaque fill stays bright
    // (libass `\alpha` semantics) without per-sprite saveLayer overhead.
    canvas.drawImageRect(
      sprite.image,
      Rect.fromLTWH(
        0,
        0,
        sprite.image.width.toDouble(),
        sprite.image.height.toDouble(),
      ),
      Rect.fromLTWH(
        offset.dx - sprite.pad,
        offset.dy - sprite.pad,
        sprite.width,
        sprite.height,
      ),
      _imagePaint,
    );
  }

  TextSpan _buildSpan(
    DanmakuLayoutItem item, {
    required TextStyle baseStyle,
    required TextStyle countStyle,
  }) {
    if (item.mergeCount <= 1) {
      return TextSpan(text: item.comment.text, style: baseStyle);
    }
    return TextSpan(
      style: baseStyle,
      children: <InlineSpan>[
        TextSpan(text: item.comment.text),
        TextSpan(text: 'x${item.mergeCount}', style: countStyle),
      ],
    );
  }

  _DanmakuSprite _obtainSprite(DanmakuLayoutItem item) {
    final key =
        '${item.displayText}|${item.comment.colorArgb}|${item.fontSize.toStringAsFixed(1)}|${item.mergeCount}|${dpr.toStringAsFixed(2)}|$fontFamily|${bold ? 1 : 0}|${strokeStyle.name}';
    final cached = _spriteCache.remove(key);
    if (cached != null) {
      _spriteCache[key] = cached;
      return cached;
    }

    final double outlineRadius;
    final double shadowOffset;
    switch (strokeStyle) {
      case DanmakuStrokeStyle.heavy:
        outlineRadius = (item.fontSize / 12).clamp(1.8, 3.6);
        shadowOffset = 0;
      case DanmakuStrokeStyle.outline:
        // 1.5x the classic thin outline for clearer edges on bright scenes.
        outlineRadius = math.max(1.2, item.fontSize / 44.0);
        shadowOffset = 0;
      case DanmakuStrokeStyle.shadow45:
        outlineRadius = 0;
        shadowOffset = math.max(1.4, item.fontSize * 0.05);
      case DanmakuStrokeStyle.none:
        outlineRadius = 0;
        shadowOffset = 0;
    }
    final pad = math.max(outlineRadius, shadowOffset) + 1.0;
    final weight = bold ? FontWeight.w700 : FontWeight.w400;

    final fillColor = Color(item.comment.colorArgb);
    final fillBase = TextStyle(
      color: fillColor,
      fontSize: item.fontSize,
      fontFamily: fontFamily,
      fontFamilyFallback: _fontFamilyFallback,
      fontWeight: weight,
      height: 1.2,
    );
    final fillCount = TextStyle(
      color: fillColor,
      fontSize: item.fontSize,
      fontFamily: fontFamily,
      fontFamilyFallback: _fontFamilyFallback,
      fontWeight: weight,
      fontStyle: FontStyle.italic,
      height: 1.2,
    );
    final fill = TextPainter(
      text: _buildSpan(item, baseStyle: fillBase, countStyle: fillCount),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    const outlineColor = Color(0xFF000000);
    final outline = TextPainter(
      text: _buildSpan(
        item,
        baseStyle: fillBase.copyWith(color: outlineColor),
        countStyle: fillCount.copyWith(color: outlineColor),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();

    final width = fill.width + pad * 2;
    final height = fill.height + pad * 2;

    final recorder = ui.PictureRecorder();
    final recording = Canvas(recorder);
    recording.scale(dpr);
    final base = Offset(pad, pad);
    switch (strokeStyle) {
      case DanmakuStrokeStyle.heavy:
        final diagonal = outlineRadius * 0.7071;
        outline.paint(recording, base + Offset(-outlineRadius, 0));
        outline.paint(recording, base + Offset(outlineRadius, 0));
        outline.paint(recording, base + Offset(0, -outlineRadius));
        outline.paint(recording, base + Offset(0, outlineRadius));
        outline.paint(recording, base + Offset(-diagonal, -diagonal));
        outline.paint(recording, base + Offset(diagonal, -diagonal));
        outline.paint(recording, base + Offset(-diagonal, diagonal));
        outline.paint(recording, base + Offset(diagonal, diagonal));
      case DanmakuStrokeStyle.outline:
        outline.paint(recording, base + Offset(-outlineRadius, 0));
        outline.paint(recording, base + Offset(outlineRadius, 0));
        outline.paint(recording, base + Offset(0, -outlineRadius));
        outline.paint(recording, base + Offset(0, outlineRadius));
      case DanmakuStrokeStyle.shadow45:
        outline.paint(recording, base + Offset(shadowOffset, shadowOffset));
      case DanmakuStrokeStyle.none:
        break;
    }
    fill.paint(recording, base);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(
      (width * dpr).ceil(),
      (height * dpr).ceil(),
    );
    picture.dispose();
    fill.dispose();
    outline.dispose();

    final sprite = _DanmakuSprite(
      key: key,
      image: image,
      width: width,
      height: height,
      pad: pad,
    );
    _spriteCache[key] = sprite;
    return sprite;
  }

  @override
  bool shouldRepaint(covariant _DanmakuPainter oldDelegate) {
    return oldDelegate.opacity != opacity ||
        oldDelegate.displayAreaFraction != displayAreaFraction ||
        oldDelegate.maxVisibleLanes != maxVisibleLanes ||
        oldDelegate.maxScreenDanmaku != maxScreenDanmaku ||
        oldDelegate.fontScale != fontScale ||
        oldDelegate.scrollSpeed != scrollSpeed ||
        oldDelegate.scaleWithScreen != scaleWithScreen ||
        oldDelegate.avoidSubtitles != avoidSubtitles ||
        oldDelegate.fontFamily != fontFamily ||
        oldDelegate.bold != bold ||
        oldDelegate.strokeStyle != strokeStyle ||
        oldDelegate.pipeline != pipeline;
  }
}

class _DanmakuSprite {
  const _DanmakuSprite({
    required this.key,
    required this.image,
    required this.width,
    required this.height,
    required this.pad,
  });

  final String key;
  final ui.Image image;
  final double width;
  final double height;
  final double pad;
}
