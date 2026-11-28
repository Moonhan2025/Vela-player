import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmaku_layout_engine.dart';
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

  @override
  State<DanmakuCanvasOverlay> createState() => _DanmakuCanvasOverlayState();
}

class _DanmakuCanvasOverlayState extends State<DanmakuCanvasOverlay> {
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
  );

  void _syncPainter() {
    final painter = _painter;
    if (!identical(painter.pipeline, widget.pipeline)) {
      painter.pipeline = widget.pipeline;
      painter.clearCaches();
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
  Widget build(BuildContext context) {
    if (!widget.visible) {
      return const SizedBox.shrink();
    }
    _syncPainter();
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

  void clearCaches() {
    _cachedLayout = const <DanmakuLayoutItem>[];
    _cachedRevision = -1;
    _fillCache.clear();
    _strokeCache.clear();
    _widthCache.clear();
  }

  static const String _fontFamily = 'Microsoft YaHei';

  // uosc_danmaku lays out ASS events on a fixed 1920x1080 canvas with
  // fontsize 66; mirror that reference so on-screen proportions match the
  // mpv.net classic renderer instead of using a fixed logical font size.
  static const double _referenceCanvasHeight = 1080.0;
  static const double _referenceFontSize = 66.0;

  // TextPainter caches keyed by text + color + fontSize + opacity.
  final Map<String, TextPainter> _strokeCache = <String, TextPainter>{};
  final Map<String, TextPainter> _fillCache = <String, TextPainter>{};
  final Map<String, double> _widthCache = <String, double>{};

  // Cached deterministic DanmakuArray layout.
  List<DanmakuLayoutItem> _cachedLayout = const <DanmakuLayoutItem>[];
  int _cachedRevision = -1;
  int _cachedWidth = -1;
  int _cachedHeight = -1;
  double _cachedArea = -1.0;
  int _cachedMaxLanes = -1;
  String _cachedFallbackSignature = '';
  String _cachedStyleSignature = '';

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final now = positionProvider();
    final nowSec = now.inMicroseconds / 1000000.0;
    final items = _ensureLayout(size, now);
    if (items.isEmpty) return;

    final maxLifetimeSec =
        DanmakuLayoutEngine.defaultScrollDuration.inMicroseconds / 1000000.0;
    final minStartSec = nowSec - maxLifetimeSec;

    // Binary search first item whose startTimeSec >= minStartSec, then walk
    // backwards slightly to catch fixed/long-duration overlap cleanly.
    var idx = _lowerBoundStart(items, minStartSec);
    if (idx > 0) idx--;

    for (var i = idx; i < items.length; i++) {
      final item = items[i];
      if (item.startTimeSec > nowSec) break;
      if (item.endTimeSec < nowSec) continue;

      final comment = item.comment;
      final elapsed = nowSec - item.startTimeSec;
      final double x;

      if (comment.mode == DanmakuMode.topFixed ||
          comment.mode == DanmakuMode.bottomFixed) {
        x = (size.width - item.width) * 0.5;
      } else if (comment.mode == DanmakuMode.reverseScrollLtr) {
        x = -item.width + elapsed * item.velocity;
      } else {
        x = size.width - elapsed * item.velocity;
      }

      if (x + item.width < -16 || x > size.width + 16) continue;

      final fill = _obtainFillPainter(item);
      final outline = _obtainOutlinePainter(item);
      _paintComment(canvas, item, fill, outline, Offset(x, item.y));
    }

    if (_fillCache.length > 1200) {
      _fillCache.clear();
      _strokeCache.clear();
    }
    if (_widthCache.length > 2400) {
      _widthCache.clear();
    }
  }

  List<DanmakuLayoutItem> _ensureLayout(Size size, Duration now) {
    final w = size.width.round();
    final h = size.height.round();
    final styleSignature =
        '${fontScale.toStringAsFixed(2)}|${scrollSpeed.toStringAsFixed(2)}|$scaleWithScreen|$avoidSubtitles';
    final referenceFont = scaleWithScreen
        ? _referenceFontSize * size.height / _referenceCanvasHeight
        : 26.0;
    final baseFontSize = math.max(10.0, referenceFont * fontScale);
    final scale = baseFontSize / _referenceFontSize;
    final scrollDuration = Duration(
      microseconds:
          math.max(1, (12.0 / math.max(0.1, scrollSpeed)) * 1000000).round(),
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
        laneHeight: baseFontSize,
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
      laneHeight: baseFontSize,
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
    return _cachedLayout;
  }

  double _measureTextWidth(String text, double fontSize) {
    final key = '$text|${fontSize.toStringAsFixed(1)}';
    return _widthCache.putIfAbsent(key, () {
      final tp = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: fontSize,
            fontFamily: _fontFamily,
            fontWeight: FontWeight.w700,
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
    TextPainter fill,
    TextPainter outline,
    Offset offset,
  ) {
    if (item.comment.isSelf) {
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(
          offset.dx - 8,
          offset.dy - 3,
          fill.width + 16,
          fill.height + 6,
        ),
        const Radius.circular(6),
      );
      canvas.drawRRect(
        pill,
        Paint()
          ..color = const Color(0x6600AEEC)
          ..style = PaintingStyle.fill,
      );
      canvas.drawRRect(
        pill,
        Paint()
          ..color = const Color(0xCC00AEEC)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    }
    // Four-direction offset fill instead of a stroked TextPainter: stroke text
    // re-rasterizes glyph paths every frame and collapses dense 4K overlays to
    // ~45 FPS, while offset glyph draws stay on the raster cache.
    final outlineRadius = math.max(0.8, item.fontSize / _referenceFontSize);
    outline.paint(canvas, offset + Offset(-outlineRadius, 0));
    outline.paint(canvas, offset + Offset(outlineRadius, 0));
    outline.paint(canvas, offset + Offset(0, -outlineRadius));
    outline.paint(canvas, offset + Offset(0, outlineRadius));
    fill.paint(canvas, offset);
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

  TextPainter _obtainFillPainter(DanmakuLayoutItem item) {
    final key =
        '${item.displayText}|${item.comment.colorArgb}|${item.fontSize.toStringAsFixed(1)}|${opacity.toStringAsFixed(2)}';
    return _fillCache.putIfAbsent(key, () {
      final baseColor = Color(item.comment.colorArgb).withValues(alpha: opacity);
      final baseStyle = TextStyle(
        color: baseColor,
        fontSize: item.fontSize,
        fontFamily: _fontFamily,
        fontWeight: FontWeight.w700,
        height: 1.2,
      );
      final countStyle = TextStyle(
        color: baseColor,
        fontSize: item.fontSize,
        fontFamily: _fontFamily,
        fontWeight: FontWeight.w700,
        fontStyle: FontStyle.italic,
        height: 1.2,
      );
      final tp = TextPainter(
        text: _buildSpan(item, baseStyle: baseStyle, countStyle: countStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      return tp;
    });
  }

  TextPainter _obtainOutlinePainter(DanmakuLayoutItem item) {
    final key =
        '${item.displayText}|${item.fontSize.toStringAsFixed(1)}|${opacity.toStringAsFixed(2)}';
    return _strokeCache.putIfAbsent(key, () {
      final outlineColor = Colors.black.withValues(alpha: opacity);
      final baseStyle = TextStyle(
        color: outlineColor,
        fontSize: item.fontSize,
        fontFamily: _fontFamily,
        fontWeight: FontWeight.w700,
        height: 1.2,
      );
      final countStyle = TextStyle(
        color: outlineColor,
        fontSize: item.fontSize,
        fontFamily: _fontFamily,
        fontWeight: FontWeight.w700,
        fontStyle: FontStyle.italic,
        height: 1.2,
      );
      final tp = TextPainter(
        text: _buildSpan(item, baseStyle: baseStyle, countStyle: countStyle),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      return tp;
    });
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
        oldDelegate.pipeline != pipeline;
  }
}
