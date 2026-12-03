import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show PaintingContext, RenderShaderMask;
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmaku_layout_engine.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import 'appearance_tokens_ext.dart';

/// Repaints the transparent danmaku layer independently of the video stage.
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
    this.topPadding = 54.0,
    this.topFadeHeight = 0.0,
    this.topFadeVisibleListenable,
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
  final double topPadding;
  final double topFadeHeight;

  /// Allows chrome visibility to animate the mask independently of the painter.
  final ValueListenable<bool>? topFadeVisibleListenable;

  @override
  State<DanmakuCanvasOverlay> createState() => _DanmakuCanvasOverlayState();
}

@visibleForTesting
abstract interface class DanmakuCanvasOverlayDebugHandle {
  int get spriteCacheLength;
  List<String> get spriteCacheKeys;
  List<ui.Image> get cachedImages;
  int get rasterCacheBytes;
  int get rasterizedLastFrame;
  double get maxItemLifetimeSec;
  double? get activeTopPadding;
  double? get firstActiveItemY;
}

class _DanmakuCanvasOverlayState extends State<DanmakuCanvasOverlay>
    implements DanmakuCanvasOverlayDebugHandle {
  final _repaint = ValueNotifier<int>(0);
  late _DanmakuPainter _painter;

  VelaDanmakuPipeline? _velaPipeline(DanmakuCanvasOverlay overlay) {
    final pipeline = overlay.pipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline : null;
  }

  void _createPainter() {
    _painter = _DanmakuPainter(Listenable.merge([widget.repaintListenable, _repaint]));
  }

  @override
  void initState() {
    super.initState();
    _createPainter();
    _velaPipeline(widget)?.timelineChanges.addListener(_clearAndRepaint);
  }

  @override
  void didUpdateWidget(covariant DanmakuCanvasOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.pipeline, oldWidget.pipeline)) {
      _velaPipeline(oldWidget)?.timelineChanges.removeListener(_clearAndRepaint);
      _velaPipeline(widget)?.timelineChanges.addListener(_clearAndRepaint);
      _clearAndRepaint();
    }
    if (!identical(widget.repaintListenable, oldWidget.repaintListenable)) {
      _painter.clear();
      _createPainter();
    }
    if (widget.visible != oldWidget.visible && !widget.visible) _painter.clear();
  }

  void _clearAndRepaint() {
    _painter.invalidateTimeline(widget);
    _repaint.value++;
  }

  @override
  int get spriteCacheLength => _painter.sprites.length;

  @override
  List<String> get spriteCacheKeys => List.unmodifiable(_painter.sprites.keys);

  @override
  List<ui.Image> get cachedImages =>
      List.unmodifiable(_painter.sprites.values.map((sprite) => sprite.image));

  @override
  int get rasterCacheBytes => _painter.spriteBytes;

  @override
  int get rasterizedLastFrame => _painter.rasterizedLastFrame;

  @override
  double get maxItemLifetimeSec => _painter.layout?.maxItemLifetimeSec ?? 0;

  @override
  double? get activeTopPadding => _painter.layout?.topPadding;

  @override
  double? get firstActiveItemY => _painter.firstActiveItemY;

  @override
  void dispose() {
    _velaPipeline(widget)?.timelineChanges.removeListener(_clearAndRepaint);
    _painter.clear();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (_painter.configure(widget, dpr)) _repaint.value++;
    final canvas = RepaintBoundary(
      child: CustomPaint(painter: _painter, size: Size.infinite),
    );
    final fadeHeight = widget.topFadeHeight;
    if (fadeHeight <= 0 || !fadeHeight.isFinite) return canvas;
    final visibility = widget.topFadeVisibleListenable;
    if (visibility == null) return _topFadeMask(fadeHeight, canvas);
    final duration = VelaAppearanceScope.of(context).effectiveDuration(
      const Duration(milliseconds: 220),
    );
    return ValueListenableBuilder<bool>(
      valueListenable: visibility,
      child: canvas,
      builder: (context, visible, child) => TweenAnimationBuilder<double>(
        tween: Tween(end: visible ? fadeHeight : 0.0),
        duration: duration,
        curve: Curves.easeOutCubic,
        child: child,
        builder: (context, height, child) => _topFadeMask(height, child!),
      ),
    );
  }

  Widget _topFadeMask(double fadeHeight, Widget canvas) {
    return _DanmakuTopFadeMask(
      enabled: fadeHeight > 0,
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) {
        final height = math.min(fadeHeight, bounds.height);
        if (height <= 0) {
          return ui.Gradient.linear(
            Offset.zero,
            const Offset(0, 1),
            const [Colors.white, Colors.white],
          );
        }
        // The title strip covers the first two thirds. Fade through the skirt
        // and clamp to opaque below it so the remaining lanes paint unchanged.
        return ui.Gradient.linear(
          bounds.topLeft,
          bounds.topLeft + Offset(0, height),
          const [
            Color(0x00FFFFFF),
            Color(0x00FFFFFF),
            Color(0x40FFFFFF),
            Color(0xBFFFFFFF),
            Colors.white,
          ],
          const [0, 2 / 3, 0.78, 0.89, 1],
        );
      },
      child: canvas,
    );
  }
}

// Keep the same render tree as the OSD fades out, then release the shader
// layer so full-screen danmaku can composite directly during playback.
class _DanmakuTopFadeMask extends ShaderMask {
  const _DanmakuTopFadeMask({
    required this.enabled,
    required super.shaderCallback,
    required super.blendMode,
    required super.child,
  });

  final bool enabled;

  @override
  RenderShaderMask createRenderObject(BuildContext context) =>
      _RenderDanmakuTopFadeMask(this);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderDanmakuTopFadeMask renderObject,
  ) {
    super.updateRenderObject(context, renderObject);
    renderObject.enabled = enabled;
  }
}

class _RenderDanmakuTopFadeMask extends RenderShaderMask {
  _RenderDanmakuTopFadeMask(_DanmakuTopFadeMask mask)
    : _enabled = mask.enabled,
      super(shaderCallback: mask.shaderCallback, blendMode: mask.blendMode);

  bool _enabled;

  set enabled(bool enabled) {
    if (_enabled == enabled) return;
    _enabled = enabled;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (_enabled) {
      super.paint(context, offset);
    } else {
      layer = null;
      final canvas = child;
      if (canvas != null) context.paintChild(canvas, offset);
    }
  }
}

class _DanmakuPainter extends CustomPainter {
  _DanmakuPainter(Listenable repaint) : super(repaint: repaint);

  static const _maxRasterBytes = 24 * 1024 * 1024;
  static const _rasterQuota = 10;
  static const _prewarm = Duration(milliseconds: 150);
  static const _fontFallback = ['Microsoft YaHei UI', 'sans-serif'];

  final sprites = <String, _DanmakuSprite>{};
  final _widths = <(String, double), double>{};
  final _imagePaint = Paint()..filterQuality = FilterQuality.low;
  int spriteBytes = 0;
  int rasterizedLastFrame = 0;

  DanmakuLayoutEngine? layout;
  Size? _layoutSize;
  int? _lastSeek;
  double? firstActiveItemY;
  late DanmakuCanvasOverlay _widget;
  ({double area, int lanes, int active, double font, bool scaled, bool avoidSubs,
    String family, int weight, DanmakuStrokeStyle stroke, double strokeWidth,
    bool white, double dpr, double scrollSpeed, double topPadding,
    double bottomSafeMarginPx})? _style;
  double? _opacity;

  void invalidateTimeline(DanmakuCanvasOverlay widget) {
    final dpr = _style?.dpr;
    if (dpr != null) configure(widget, dpr, invalidate: true);
  }

  bool configure(
    DanmakuCanvasOverlay widget,
    double dpr, {
    bool invalidate = false,
  }) {
    _widget = widget;
    final pipeline = widget.pipeline;
    final vela = pipeline is VelaDanmakuPipeline ? pipeline : null;
    final config = vela?.filterConfig ?? DanmakuFilterConfig.defaults;
    final legacy = vela?.presentationStyle;
    final configured = legacy != null || vela?.hasPresentationPreferences == true;
    final style = (
      area: configured ? config.displayArea : widget.displayAreaFraction,
      lanes: configured ? config.maxVisibleLanes : widget.maxVisibleLanes,
      active: widget.maxScreenDanmaku,
      font: configured ? config.fontScale : widget.fontScale,
      scaled: legacy?.scaleWithScreen ?? widget.scaleWithScreen,
      avoidSubs: legacy?.avoidSubtitles ?? widget.avoidSubtitles,
      family: legacy?.fontFamily ?? widget.fontFamily,
      weight: configured ? config.fontWeightIndex : (widget.bold ? 2 : 0),
      stroke: config.strokeEnabled
          ? legacy?.strokeStyle ?? widget.strokeStyle
          : DanmakuStrokeStyle.none,
      strokeWidth: config.strokeWidth,
      white: config.monochromeWhite,
      dpr: dpr,
      scrollSpeed: legacy?.scrollSpeed ?? widget.scrollSpeed,
      topPadding: widget.topPadding,
      bottomSafeMarginPx: config.bottomSafeMarginPx,
    );
    final opacity = configured ? config.opacity : widget.opacity;
    final changed = _style != style || _opacity != opacity;
    if (invalidate || _style != style) clear();
    _style = style;
    _opacity = opacity;
    return changed;
  }

  void clear() {
    layout = null;
    _layoutSize = null;
    _widths.clear();
    for (final sprite in sprites.values) {
      sprite.image.dispose();
    }
    sprites.clear();
    spriteBytes = 0;
  }

  DanmakuLayoutEngine _ensureLayout(
    Size size,
    Duration now,
    VelaDanmakuPipeline? pipeline,
  ) {
    final config = pipeline?.filterConfig ?? DanmakuFilterConfig.defaults;
    final style = _style!;
    final scroll = Duration(
      microseconds: (config.durationSeconds / style.scrollSpeed * 1000000).round(),
    );
    final fixed = Duration(microseconds: (config.durationSeconds * 1000000).round());
    final currentLayout = layout;
    if (pipeline != null && currentLayout != null && _layoutSize == size) {
      return currentLayout;
    }
    final comments = pipeline?.mergedComments ?? _widget.pipeline.queryWindow(
      now,
      lookbehind: scroll > fixed ? scroll : fixed,
      lookahead: _prewarm,
    );
    if (currentLayout != null && _layoutSize == size &&
        listEquals(currentLayout.comments, comments)) {
      return currentLayout;
    }
    final referenceFont = style.scaled ? 38 * size.height / 1080 : 32.0;
    final baseFont = math.max(10.0, referenceFont * style.font);
    _layoutSize = size;
    return layout = DanmakuLayoutEngine(
      comments: comments,
      canvasWidth: size.width,
      canvasHeight: size.height,
      measureWidth: _measureTextWidth,
      mergeCountFor: pipeline?.mergeCountFor,
      hasFormattedBurst: pipeline?.hasFormattedBurst,
      displayAreaFraction: style.area,
      maxVisibleLanes: style.lanes,
      maxScreenDanmaku: style.active,
      baseFontSize: baseFont,
      laneHeight: baseFont * config.lineHeightScale,
      lineHeightScale: config.lineHeightScale,
      topPadding: style.topPadding,
      bottomPadding: style.avoidSubs
          ? math.max(40.0, size.height * 0.15)
          : 0,
      bottomSafeMarginPx: style.bottomSafeMarginPx,
      horizontalGap: baseFont * (12 / 38),
      scrollDuration: scroll,
      fixedDuration: fixed,
      followPlaybackSpeed: config.followPlaybackSpeed,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final now = _widget.positionProvider();
    final pipe = _widget.pipeline;
    final pipeline = pipe is VelaDanmakuPipeline ? pipe : null;
    final engine = _ensureLayout(size, now, pipeline);
    final seek = pipeline?.seekRevision;
    final items = engine.advance(
      now,
      seek: _lastSeek != seek,
      rate: pipeline?.playbackRate ?? 1,
    );
    _lastSeek = seek;
    firstActiveItemY = items.isEmpty ? null : items.first.y;
    rasterizedLastFrame = 0;
    final rate = pipeline?.playbackRate ?? 1;
    final prewarmUntil = now + _prewarm * rate;
    _prewarmSprites(engine, prewarmUntil, items.isEmpty ? _rasterQuota : 3);

    _imagePaint.color = Colors.white.withValues(alpha: _opacity!.clamp(0, 1));
    canvas.save();
    canvas.clipRect(Offset.zero & size);
    for (final item in items) {
      final elapsed = engine.animationTimeSec - item.startTimeSec;
      final x = switch (item.comment.mode) {
        DanmakuMode.topFixed || DanmakuMode.bottomFixed => (size.width - item.width) / 2,
        DanmakuMode.reverseScrollLtr => -item.width + elapsed * item.velocity,
        _ => size.width - elapsed * item.velocity,
      };
      final sprite = _obtainSprite(item.displayText, item.fontSize, item.comment.colorArgb);
      if (sprite == null) continue;
      _paintComment(canvas, item, sprite, Offset(x, item.y));
    }
    canvas.restore();

    _prewarmSprites(engine, prewarmUntil, _rasterQuota);
  }

  void _prewarmSprites(DanmakuLayoutEngine engine, Duration until, int limit) {
    if (rasterizedLastFrame >= limit) return;
    for (final comment in engine.upcoming(until).take(2 * _rasterQuota)) {
      final description = engine.describe(comment);
      _obtainSprite(description.text, description.fontSize, comment.colorArgb);
      if (rasterizedLastFrame >= limit) break;
    }
  }

  TextPainter _textPainter(
    String text,
    double fontSize, {
    Color? color,
    Paint? foreground,
  }) {
    final style = _style!;
    return TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          foreground: foreground,
          fontSize: fontSize,
          fontFamily: style.family,
          fontFamilyFallback: _fontFallback,
          fontWeight: const [FontWeight.w400, FontWeight.w500, FontWeight.w700][style.weight],
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(1, 4090 / style.dpr - 2 * _padding));
  }

  double get _padding => _style!.stroke == DanmakuStrokeStyle.none
      ? 2
      : _style!.strokeWidth * 1.5 + 2;

  double _measureTextWidth(String text, double fontSize) {
    final key = (text, fontSize);
    final cached = _widths[key];
    if (cached != null) return cached;
    final painter = _textPainter(text, fontSize);
    final width = painter.width;
    painter.dispose();
    _rememberWidth(key, width);
    return width;
  }

  void _rememberWidth((String, double) key, double width) {
    if (_widths.length >= 2400) _widths.remove(_widths.keys.first);
    _widths[key] = width;
  }

  _DanmakuSprite? _obtainSprite(String text, double fontSize, int colorArgb) {
    final style = _style!;
    final color = style.white ? Colors.white : Color(colorArgb);
    final key = '$text|${color.toARGB32()}|$fontSize';
    final cached = sprites.remove(key);
    if (cached != null) {
      sprites[key] = cached;
      return cached;
    }
    if (rasterizedLastFrame >= _rasterQuota) return null;

    final fill = _textPainter(text, fontSize, color: color);
    _rememberWidth((text, fontSize), fill.width);
    final pad = _padding;
    final widthPx = ((fill.width + 2 * pad) * style.dpr).ceil();
    final heightPx = ((fill.height + 2 * pad) * style.dpr).ceil();
    final bytes = widthPx * heightPx * 4;
    if (bytes > _maxRasterBytes) {
      fill.dispose();
      return null;
    }
    while (spriteBytes + bytes > _maxRasterBytes) {
      final victim = sprites.remove(sprites.keys.first)!;
      spriteBytes -= victim.bytes;
      victim.image.dispose();
    }

    final recorder = ui.PictureRecorder();
    final recording = Canvas(recorder)..scale(style.dpr);
    final origin = Offset(pad, pad);
    if (style.stroke != DanmakuStrokeStyle.none) {
      final shadow = style.stroke == DanmakuStrokeStyle.shadow45;
      final outline = _textPainter(
        text,
        fontSize,
        foreground: Paint()
          ..color = Colors.black
          ..style = shadow ? PaintingStyle.fill : PaintingStyle.stroke
          ..strokeJoin = StrokeJoin.round
          ..strokeWidth = style.strokeWidth,
      );
      outline.paint(
        recording,
        shadow ? origin + Offset(style.strokeWidth, style.strokeWidth) : origin,
      );
      outline.dispose();
    }
    fill.paint(recording, origin);
    final picture = recorder.endRecording();
    try {
      final image = picture.toImageSync(widthPx, heightPx);
      final sprite = _DanmakuSprite(image, style.dpr, pad, fill.height);
      sprites[key] = sprite;
      spriteBytes += sprite.bytes;
      rasterizedLastFrame++;
      return sprite;
    } finally {
      picture.dispose();
      fill.dispose();
    }
  }

  void _paintComment(
    Canvas canvas,
    DanmakuLayoutItem item,
    _DanmakuSprite sprite,
    Offset offset,
  ) {
    if (item.comment.isSelf) {
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(offset.dx - 6, offset.dy - 2, item.width + 12, sprite.textHeight + 4),
        const Radius.circular(6),
      );
      canvas.drawRRect(pill, Paint()..color = const Color(0x6612B5F5));
      canvas.drawRRect(
        pill,
        Paint()
          ..color = const Color(0xCC12B5F5)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2,
      );
    }
    final width = sprite.image.width.toDouble();
    final height = sprite.image.height.toDouble();
    canvas.drawImageRect(
      sprite.image,
      Rect.fromLTWH(0, 0, width, height),
      Rect.fromLTWH(
        offset.dx - sprite.pad,
        offset.dy - sprite.pad,
        width / sprite.dpr,
        height / sprite.dpr,
      ),
      _imagePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _DanmakuPainter oldDelegate) => true;
}

class _DanmakuSprite {
  const _DanmakuSprite(this.image, this.dpr, this.pad, this.textHeight);

  final ui.Image image;
  final double dpr;
  final double pad;
  final double textHeight;

  int get bytes => image.width * image.height * 4;
}
