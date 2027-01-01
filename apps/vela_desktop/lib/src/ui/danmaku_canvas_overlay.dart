import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show BoxHitTestResult, PaintingContext, RenderProxyBox, RenderShaderMask;
import 'package:flutter/services.dart' show Clipboard, ClipboardData, HardwareKeyboard;
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart' show DanmakuRenderView, DanmakuCanvasLayout, DanmakuPaintItem;
import '../app/danmaku_session/search_index.dart' show DanmakuStrokeStyle, DanmakuHdrColorAdapter, defaultDanmakuHdrAdaptiveEnabled, defaultDanmakuInlineInteractionEnabled;
import '../config/index.dart' show StartupTimingRecorder;
import 'appearance_tokens_ext.dart';
import 'danmaku_inline_action_bar.dart';

/// Immutable snapshot of an inline-selected danmaku comment and its painted
/// logical bounds inside the stage overlay.
@immutable
class DanmakuInlineSelection {
  const DanmakuInlineSelection({
    required this.comment,
    required this.cleanText,
    required this.bounds,
    this.sourceLabel,
  });

  final DanmakuComment comment;
  final String cleanText;
  final Rect bounds;
  final String? sourceLabel;

  @override
  bool operator ==(Object other) =>
      other is DanmakuInlineSelection &&
      comment.id == other.comment.id &&
      comment.timestamp == other.comment.timestamp &&
      cleanText == other.cleanText &&
      bounds == other.bounds &&
      sourceLabel == other.sourceLabel;

  @override
  int get hashCode =>
      Object.hash(comment.id, comment.timestamp, cleanText, bounds, sourceLabel);
}

/// External controller allowing the shell (S-01 Esc ladder, focus loss, episode
/// switch, modal open) to inspect and dismiss inline danmaku selection without
/// rebuilding the video stage.
class DanmakuInlineSelectionController
    extends ValueNotifier<DanmakuInlineSelection?> {
  DanmakuInlineSelectionController([super.value]);

  DanmakuInlineSelection? get selection => value;

  bool get hasSelection => value != null;

  void select(DanmakuInlineSelection next) {
    if (value == next) return;
    value = next;
  }

  /// Clears the active inline selection. Returns `true` if a selection was
  /// active and dismissed.
  bool clearSelection() {
    if (value == null) return false;
    value = null;
    return true;
  }
}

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
    this.secondarySubtitleActive = false,
    this.fontFamily = 'Microsoft YaHei UI',
    this.bold = true,
    this.strokeStyle = DanmakuStrokeStyle.outline,
    this.topPadding = 54.0,
    this.topFadeHeight = 0.0,
    this.topFadeVisibleListenable,
    this.inlineInteractionEnabled = defaultDanmakuInlineInteractionEnabled,
    this.isPaused = false,
    this.isPausedListenable,
    this.isAltModifierPressed = false,
    this.isAltModifierListenable,
    this.displayHdrState = DisplayHdrState.unknown,
    this.hdrAdaptiveEnabled = defaultDanmakuHdrAdaptiveEnabled,
    this.hdrAdaptiveStrength = 0.0,
    this.selectionController,
    this.sourceLabelProvider,
    this.onBlockKeyword,
    this.onBlockSimilar,
    this.onCopyText,
    this.onSelectionChanged,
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
  final bool secondarySubtitleActive;
  final String fontFamily;
  final bool bold;
  final DanmakuStrokeStyle strokeStyle;
  final double topPadding;
  final double topFadeHeight;

  /// Allows chrome visibility to animate the mask independently of the painter.
  final ValueListenable<bool>? topFadeVisibleListenable;

  /// Enables pause-hover / Alt+hover inline danmaku selection & action bar.
  final bool inlineInteractionEnabled;

  /// Whether playback is currently paused (allows direct hover/click without Alt).
  final bool isPaused;
  final ValueListenable<bool>? isPausedListenable;

  /// Whether Alt is held during playback to enable inline interaction.
  final bool isAltModifierPressed;
  final ValueListenable<bool>? isAltModifierListenable;

  /// Active output display HDR state; adaptive linear-RGB dimming activates
  /// strictly when [DisplayHdrState.hdr] && [hdrAdaptiveEnabled] &&
  /// [hdrAdaptiveStrength] > 0.
  final DisplayHdrState displayHdrState;
  final bool hdrAdaptiveEnabled;
  final double hdrAdaptiveStrength;

  /// Optional controller for external selection observation & Esc dismissal.
  final DanmakuInlineSelectionController? selectionController;

  /// Optional override to resolve credible display source name for a comment.
  final String? Function(DanmakuComment comment)? sourceLabelProvider;

  /// Action callbacks receiving the clean text (`×N` stripped).
  final ValueChanged<String>? onBlockKeyword;
  final ValueChanged<String>? onBlockSimilar;
  final ValueChanged<String>? onCopyText;
  final ValueChanged<DanmakuInlineSelection?>? onSelectionChanged;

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
  int get paintFrameSeq;
  int get debugCacheEpoch;
  bool get debugHdrAdaptiveActive;
  DanmakuPaintItem? debugHitTest(Offset position);
}

class _DanmakuCanvasOverlayState extends State<DanmakuCanvasOverlay>
    implements DanmakuCanvasOverlayDebugHandle {
  final _repaint = ValueNotifier<int>(0);
  final _hoverPoint = ValueNotifier<Offset?>(null);
  final _isHovering = ValueNotifier<bool>(false);
  DanmakuInlineSelectionController? _ownedSelectionController;
  late _DanmakuPainter _painter;
  bool _keyboardAltPressed = false;
  DanmakuPaintItem? _pendingTapHit;
  Rect? _pendingTapBounds;
  bool _hadSelectionAtTapDown = false;
  DanmakuInlineSelection? _lastDispatchedSelection;

  DanmakuInlineSelectionController get _effectiveSelectionController =>
      widget.selectionController ??
      (_ownedSelectionController ??= DanmakuInlineSelectionController());

  bool get _effectivePaused =>
      widget.isPaused || (widget.isPausedListenable?.value ?? false);

  bool get _effectiveAltPressed =>
      widget.isAltModifierPressed ||
      (widget.isAltModifierListenable?.value ?? false) ||
      _keyboardAltPressed;

  bool get _isInteractiveModeActive =>
      widget.visible &&
      widget.inlineInteractionEnabled &&
      (_effectivePaused || _effectiveAltPressed);

  DanmakuRenderView? _renderView(DanmakuCanvasOverlay overlay) =>
      DanmakuRenderView.from(overlay.pipeline);

  void _createPainter() {
    _painter = _DanmakuPainter(
      Listenable.merge([widget.repaintListenable, _repaint]),
    );
  }

  @override
  void initState() {
    super.initState();
    _createPainter();
    _keyboardAltPressed = HardwareKeyboard.instance.isAltPressed;
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    _renderView(widget)?.timelineChanges.addListener(_clearAndRepaint);
    widget.isPausedListenable?.addListener(_handleInteractionModeChanged);
    widget.isAltModifierListenable?.addListener(_handleInteractionModeChanged);
    _effectiveSelectionController.addListener(_handleSelectionControllerChanged);
    _lastDispatchedSelection = _effectiveSelectionController.value;
  }

  @override
  void didUpdateWidget(covariant DanmakuCanvasOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.pipeline, oldWidget.pipeline)) {
      _renderView(oldWidget)?.timelineChanges.removeListener(_clearAndRepaint);
      _renderView(widget)?.timelineChanges.addListener(_clearAndRepaint);
      _effectiveSelectionController.clearSelection();
      _clearHover();
      _clearAndRepaint();
    }
    if (!identical(widget.repaintListenable, oldWidget.repaintListenable)) {
      _painter.clear();
      _createPainter();
    }
    if (!identical(widget.isPausedListenable, oldWidget.isPausedListenable)) {
      oldWidget.isPausedListenable?.removeListener(_handleInteractionModeChanged);
      widget.isPausedListenable?.addListener(_handleInteractionModeChanged);
    }
    if (!identical(
      widget.isAltModifierListenable,
      oldWidget.isAltModifierListenable,
    )) {
      oldWidget.isAltModifierListenable?.removeListener(
        _handleInteractionModeChanged,
      );
      widget.isAltModifierListenable?.addListener(_handleInteractionModeChanged);
    }
    if (!identical(widget.selectionController, oldWidget.selectionController)) {
      final prevController =
          oldWidget.selectionController ?? _ownedSelectionController;
      prevController?.removeListener(_handleSelectionControllerChanged);
      _effectiveSelectionController.addListener(
        _handleSelectionControllerChanged,
      );
      _lastDispatchedSelection = _effectiveSelectionController.value;
    }
    if ((widget.visible != oldWidget.visible && !widget.visible) ||
        (widget.inlineInteractionEnabled != oldWidget.inlineInteractionEnabled &&
            !widget.inlineInteractionEnabled)) {
      _effectiveSelectionController.clearSelection();
      _clearHover();
      if (!widget.visible) _painter.clear();
    } else if (!_isInteractiveModeActive) {
      _clearHover();
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    final altPressed = HardwareKeyboard.instance.isAltPressed;
    if (altPressed != _keyboardAltPressed) {
      _keyboardAltPressed = altPressed;
      if (!_isInteractiveModeActive) {
        _clearHover();
      }
    }
    return false;
  }

  void _handleInteractionModeChanged() {
    if (!_isInteractiveModeActive) {
      _clearHover();
    }
  }

  void _handleSelectionControllerChanged() {
    final current = _effectiveSelectionController.value;
    if (current != _lastDispatchedSelection) {
      _lastDispatchedSelection = current;
      widget.onSelectionChanged?.call(current);
    }
  }

  void _clearHover() {
    _hoverPoint.value = null;
    _isHovering.value = false;
  }

  void _clearAndRepaint() {
    _painter.invalidateTimeline(widget);
    _repaint.value++;
  }

  bool _shouldInterceptHitTest(Offset position) {
    if (!widget.visible || !widget.inlineInteractionEnabled) return false;
    if (_effectiveSelectionController.hasSelection) return true;
    if (!_isInteractiveModeActive) return false;
    return _painter.hitTestPainted(position.dx, position.dy) != null;
  }

  void _handlePointerHover(PointerEvent event) {
    final point = event.localPosition;
    if (!_isInteractiveModeActive || _painter.hitTestPainted(point.dx, point.dy) == null) {
      _clearHover();
      return;
    }
    _hoverPoint.value = point;
    _isHovering.value = true;
  }

  void _handlePointerExit(PointerEvent event) {
    _clearHover();
  }

  void _handleTapDown(TapDownDetails details) {
    _hadSelectionAtTapDown = _effectiveSelectionController.hasSelection;
    _pendingTapHit = null;
    _pendingTapBounds = null;
    if (!_isInteractiveModeActive) return;
    final hit = _painter.hitTestPainted(
      details.localPosition.dx,
      details.localPosition.dy,
    );
    if (hit != null) {
      _pendingTapHit = hit;
      _pendingTapBounds = Rect.fromLTRB(
        hit.paintedLeft,
        hit.paintedTop,
        hit.paintedRight,
        hit.paintedBottom,
      );
    }
  }

  void _handleTap() {
    if (!widget.inlineInteractionEnabled) return;
    final hit = _pendingTapHit;
    final bounds = _pendingTapBounds;
    final hadSelection = _hadSelectionAtTapDown;
    _pendingTapHit = null;
    _pendingTapBounds = null;
    _hadSelectionAtTapDown = false;

    if (hadSelection) {
      if (_isInteractiveModeActive && hit != null && bounds != null) {
        final currentId = _effectiveSelectionController.selection?.comment.id;
        if (currentId != hit.comment.id) {
          _selectHit(hit, bounds);
          return;
        }
      }
      _effectiveSelectionController.clearSelection();
      return;
    }

    if (_isInteractiveModeActive && hit != null && bounds != null) {
      _selectHit(hit, bounds);
    }
  }

  void _handleTapCancel() {
    _pendingTapHit = null;
    _pendingTapBounds = null;
    _hadSelectionAtTapDown = false;
  }

  void _selectHit(DanmakuPaintItem hit, Rect bounds) {
    final cleanText = stripDanmakuMergeSuffix(hit.comment.text);
    final selection = DanmakuInlineSelection(
      comment: hit.comment,
      cleanText: cleanText,
      bounds: bounds,
      sourceLabel: _resolveSourceLabel(hit.comment),
    );
    _clearHover();
    _effectiveSelectionController.select(selection);
  }

  String? _resolveSourceLabel(DanmakuComment comment) {
    final override = widget.sourceLabelProvider?.call(comment)?.trim();
    if (override != null) {
      return override.isEmpty ? null : override;
    }
    final pipe = _renderView(widget);
    if (pipe != null) {
      for (final source in pipe.currentSources) {
        if (source.sourceId != comment.sourceId) continue;
        final label = source.label.trim();
        final provider = source.providerName.trim();
        if (provider == 'danmu_api') {
          return label.isNotEmpty && label != 'danmu_api' ? label : null;
        }
        if (label.isNotEmpty) return label;
        if (provider.isNotEmpty) return provider;
        return null;
      }
    }
    return null;
  }

  void _handleActionBlockKeyword(DanmakuInlineSelection selection) {
    widget.onBlockKeyword?.call(selection.cleanText);
    _effectiveSelectionController.clearSelection();
  }

  void _handleActionBlockSimilar(DanmakuInlineSelection selection) {
    widget.onBlockSimilar?.call(selection.cleanText);
    _effectiveSelectionController.clearSelection();
  }

  void _handleActionCopy(DanmakuInlineSelection selection) {
    unawaited(Clipboard.setData(ClipboardData(text: selection.cleanText)));
    widget.onCopyText?.call(selection.cleanText);
    _effectiveSelectionController.clearSelection();
  }

  @override
  int get spriteCacheLength => _painter.spriteCount;
  @override
  List<String> get spriteCacheKeys => _painter.debugSpriteKeys();
  @override
  List<ui.Image> get cachedImages => _painter.debugCachedImages();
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
  int get paintFrameSeq => _painter.paintFrameSeq;
  @override
  int get debugCacheEpoch => _painter.cacheEpoch;
  @override
  bool get debugHdrAdaptiveActive => _painter.hdrAdaptiveActive;
  @override
  DanmakuPaintItem? debugHitTest(Offset position) =>
      _painter.hitTestPainted(position.dx, position.dy);

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _renderView(widget)?.timelineChanges.removeListener(_clearAndRepaint);
    widget.isPausedListenable?.removeListener(_handleInteractionModeChanged);
    widget.isAltModifierListenable?.removeListener(_handleInteractionModeChanged);
    _effectiveSelectionController.removeListener(
      _handleSelectionControllerChanged,
    );
    _ownedSelectionController?.dispose();
    _hoverPoint.dispose();
    _isHovering.dispose();
    _painter.clear();
    _repaint.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    final dpr = MediaQuery.devicePixelRatioOf(context);
    if (_painter.configure(widget, dpr)) _repaint.value++;

    Widget canvasLayer = RepaintBoundary(
      child: CustomPaint(painter: _painter, size: Size.infinite),
    );
    final fadeHeight = widget.topFadeHeight;
    if (fadeHeight > 0 && fadeHeight.isFinite) {
      final visibility = widget.topFadeVisibleListenable;
      if (visibility == null) {
        canvasLayer = _topFadeMask(fadeHeight, canvasLayer);
      } else {
        final duration = VelaAppearanceScope.of(context).effectiveDuration(
          const Duration(milliseconds: 220),
        );
        canvasLayer = ValueListenableBuilder<bool>(
          valueListenable: visibility,
          child: canvasLayer,
          builder: (context, visible, child) => TweenAnimationBuilder<double>(
            tween: Tween(end: visible ? fadeHeight : 0.0),
            duration: duration,
            curve: Curves.easeOutCubic,
            child: child,
            builder: (context, height, child) => _topFadeMask(height, child!),
          ),
        );
      }
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        _DanmakuHitTestRegion(
          shouldHitTest: _shouldInterceptHitTest,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: _handleTapDown,
            onTap: _handleTap,
            onTapCancel: _handleTapCancel,
            child: ValueListenableBuilder<bool>(
              valueListenable: _isHovering,
              child: canvasLayer,
              builder: (context, hovering, child) => MouseRegion(
                opaque: false,
                cursor: hovering ? SystemMouseCursors.click : MouseCursor.defer,
                onHover: _handlePointerHover,
                onExit: _handlePointerExit,
                child: child,
              ),
            ),
          ),
        ),
        RepaintBoundary(
          child: _InlineSelectionOverlay(
            hoverPoint: _hoverPoint,
            painter: _painter,
            selectionListenable: _effectiveSelectionController,
            onBlockKeyword: _handleActionBlockKeyword,
            onBlockSimilar: _handleActionBlockSimilar,
            onCopy: _handleActionCopy,
          ),
        ),
      ],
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

// Re-read the painted hit on the same frame, even with a stationary mouse.
class _HoverPainter extends CustomPainter {
  _HoverPainter(this.canvasPainter, this.point, this.accent) : super(repaint: canvasPainter);

  final _DanmakuPainter canvasPainter;
  final Offset point;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final hit = canvasPainter.hitTestPainted(point.dx, point.dy);
    if (hit == null) return;
    final bounds = Rect.fromLTRB(
      hit.paintedLeft, hit.paintedTop, hit.paintedRight, hit.paintedBottom,
    ).inflate(1.5);
    final rect = RRect.fromRectAndRadius(bounds, const Radius.circular(4));
    final paint = Paint()..color = accent.withValues(alpha: 0.06);
    canvas.drawRRect(rect, paint);
    paint
      ..color = accent.withValues(alpha: 0.55)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    canvas.drawRRect(rect.deflate(0.5), paint);
  }

  @override
  bool shouldRepaint(_HoverPainter oldDelegate) =>
      point != oldDelegate.point || accent != oldDelegate.accent ||
      canvasPainter != oldDelegate.canvasPainter;
}

class _InlineSelectionOverlay extends StatelessWidget {
  const _InlineSelectionOverlay({
    required this.hoverPoint,
    required this.painter,
    required this.selectionListenable,
    required this.onBlockKeyword,
    required this.onBlockSimilar,
    required this.onCopy,
  });

  final ValueListenable<Offset?> hoverPoint;
  final _DanmakuPainter painter;
  final ValueListenable<DanmakuInlineSelection?> selectionListenable;
  final ValueChanged<DanmakuInlineSelection> onBlockKeyword;
  final ValueChanged<DanmakuInlineSelection> onBlockSimilar;
  final ValueChanged<DanmakuInlineSelection> onCopy;

  @override
  Widget build(BuildContext context) {
    final accent = VelaAppearanceScope.of(context).accentColor;
    return ValueListenableBuilder<DanmakuInlineSelection?>(
      valueListenable: selectionListenable,
      builder: (context, selection, _) {
        if (selection == null) {
          return IgnorePointer(
            child: ValueListenableBuilder<Offset?>(
              valueListenable: hoverPoint,
              builder: (context, point, _) => point == null
                  ? const SizedBox.shrink()
                  : CustomPaint(
                      key: const ValueKey('danmaku-inline-hover-box'),
                      painter: _HoverPainter(painter, point, accent),
                    ),
            ),
          );
        }

        return Stack(
          fit: StackFit.expand,
          children: <Widget>[
            IgnorePointer(
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Positioned.fromRect(
                    rect: selection.bounds.inflate(2.0),
                    child: DecoratedBox(
                      key: const ValueKey<String>(
                        'danmaku-inline-selection-box',
                      ),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(
                          color: accent,
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            CustomSingleChildLayout(
              delegate: _InlineActionBarLayoutDelegate(
                anchor: selection.bounds,
              ),
              child: DanmakuInlineActionBar(
                timestamp: selection.comment.timestamp,
                sourceLabel: selection.sourceLabel,
                onBlockKeyword: () => onBlockKeyword(selection),
                onBlockSimilar: () => onBlockSimilar(selection),
                onCopy: () => onCopy(selection),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _InlineActionBarLayoutDelegate extends SingleChildLayoutDelegate {
  const _InlineActionBarLayoutDelegate({required this.anchor});

  final Rect anchor;

  static const double _gap = 8.0;
  static const double _margin = 12.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = math.max(0.0, constraints.maxWidth - 2 * _margin);
    final maxH = math.max(0.0, constraints.maxHeight - 2 * _margin);
    return BoxConstraints(maxWidth: maxW, maxHeight: maxH);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = size.width >= childSize.width + 2 * _margin ? _margin : 0.0;
    final maxX = math.max(minX, size.width - childSize.width - minX);
    final dx = (anchor.center.dx - childSize.width / 2).clamp(minX, maxX);

    final minY = size.height >= childSize.height + 2 * _margin ? _margin : 0.0;
    final maxY = math.max(minY, size.height - childSize.height - minY);
    final belowY = anchor.bottom + _gap;
    final aboveY = anchor.top - _gap - childSize.height;

    final double dy;
    if (belowY + childSize.height <= size.height - minY) {
      dy = belowY.clamp(minY, maxY);
    } else if (aboveY >= minY) {
      dy = aboveY.clamp(minY, maxY);
    } else {
      dy = belowY.clamp(minY, maxY);
    }
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(covariant _InlineActionBarLayoutDelegate oldDelegate) =>
      oldDelegate.anchor != anchor;
}

class _DanmakuHitTestRegion extends SingleChildRenderObjectWidget {
  const _DanmakuHitTestRegion({
    required this.shouldHitTest,
    required super.child,
  });

  final bool Function(Offset position) shouldHitTest;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderDanmakuHitTestRegion(shouldHitTest: shouldHitTest);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderDanmakuHitTestRegion renderObject,
  ) {
    renderObject.shouldHitTest = shouldHitTest;
  }
}

class _RenderDanmakuHitTestRegion extends RenderProxyBox {
  _RenderDanmakuHitTestRegion({required this.shouldHitTest});

  bool Function(Offset position) shouldHitTest;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!size.contains(position)) return false;
    if (!shouldHitTest(position)) return false;
    return super.hitTest(result, position: position);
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
  static const _baseSelfFillColor = Color(0x6612B5F5);
  static const _baseSelfStrokeColor = Color(0xCC12B5F5);
  static final _selfFillPaint = Paint()..color = _baseSelfFillColor;
  static final _selfStrokePaint = Paint()
    ..color = _baseSelfStrokeColor
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.2;

  final _sprites = <(String, int, double), _DanmakuSprite>{};
  _DanmakuSprite? _lruHead;
  _DanmakuSprite? _lruTail;
  int _cacheEpoch = 1;
  int _paintFrameSeq = 0;

  final _widths = <(String, double), double>{};
  final _imagePaint = Paint()..filterQuality = FilterQuality.low;
  double? _lastImageOpacity;
  Size? _lastClipSize;
  Rect _lastClipRect = Rect.zero;
  int spriteBytes = 0;
  int rasterizedLastFrame = 0;

  int get spriteCount => _sprites.length;
  int get cacheEpoch => _cacheEpoch;
  int get paintFrameSeq => _paintFrameSeq;
  bool get hdrAdaptiveActive => _style?.hdrAdaptiveActive ?? false;

  List<String> debugSpriteKeys() {
    final keys = <String>[];
    var cur = _lruHead;
    while (cur != null) {
      keys.add('${cur.text}|${cur.argb}|${cur.fontSize}');
      cur = cur.next;
    }
    return List.unmodifiable(keys);
  }

  List<ui.Image> debugCachedImages() {
    final images = <ui.Image>[];
    var cur = _lruHead;
    while (cur != null) {
      images.add(cur.image);
      cur = cur.next;
    }
    return List.unmodifiable(images);
  }

  DanmakuCanvasLayout? layout;
  Size? _layoutSize;
  int? _lastSeek;
  double? firstActiveItemY;
  late DanmakuCanvasOverlay _widget;
  ({
    double area,
    int lanes,
    int active,
    double font,
    bool scaled,
    bool avoidSubs,
    bool avoidTop,
    String family,
    int weight,
    DanmakuStrokeStyle stroke,
    double strokeWidth,
    bool white,
    double dpr,
    double scrollSpeed,
    double topPadding,
    double bottomSafeMarginPx,
    bool hdrAdaptiveActive,
    int hdrStrengthQuantized,
    (double, double, bool) timing,
  })? _style;
  double? _opacity;
  Paint? _hdrSelfFillPaint;
  Paint? _hdrSelfStrokePaint;

  Color _adaptColor(Color value) => DanmakuHdrColorAdapter.adaptColor(
    value, displayHdrState: _widget.displayHdrState,
    hdrAdaptiveEnabled: _widget.hdrAdaptiveEnabled,
    hdrAdaptiveStrength: _widget.hdrAdaptiveStrength,
  );

  int _adaptArgb(int value) => DanmakuHdrColorAdapter.adaptArgb(
    value, displayHdrState: _widget.displayHdrState,
    hdrAdaptiveEnabled: _widget.hdrAdaptiveEnabled,
    hdrAdaptiveStrength: _widget.hdrAdaptiveStrength,
  );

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
    final vela = DanmakuRenderView.from(widget.pipeline);
    final config = vela?.filterConfig ?? DanmakuFilterConfig.defaults;
    final legacy = vela?.presentationStyle;
    final avoidSubs = legacy?.avoidSubtitles ?? widget.avoidSubtitles;
    final configured = legacy != null || vela?.hasPresentationPreferences == true;
    final hdrAdaptiveActive = DanmakuHdrColorAdapter.isAdaptiveActive(
      displayHdrState: widget.displayHdrState,
      hdrAdaptiveEnabled: widget.hdrAdaptiveEnabled,
      hdrAdaptiveStrength: widget.hdrAdaptiveStrength,
    );
    final hdrStrengthQuantized = DanmakuHdrColorAdapter.quantizeStrength(
      displayHdrState: widget.displayHdrState,
      hdrAdaptiveEnabled: widget.hdrAdaptiveEnabled,
      hdrAdaptiveStrength: widget.hdrAdaptiveStrength,
    );
    final style = (
      area: configured ? config.displayArea : widget.displayAreaFraction,
      lanes: configured ? config.maxVisibleLanes : widget.maxVisibleLanes,
      active: widget.maxScreenDanmaku,
      font: configured ? config.fontScale : widget.fontScale,
      scaled: legacy?.scaleWithScreen ?? widget.scaleWithScreen,
      avoidSubs: avoidSubs,
      avoidTop: avoidSubs && widget.secondarySubtitleActive,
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
      hdrAdaptiveActive: hdrAdaptiveActive,
      hdrStrengthQuantized: hdrStrengthQuantized,
      timing: (config.durationSeconds, config.lineHeightScale, config.followPlaybackSpeed),
    );
    final opacity = configured ? config.opacity : widget.opacity;
    final changed = _style != style || _opacity != opacity;
    // Opacity and seek notifications keep the same publication and sprites.
    final replaced = invalidate && (vela == null || layout == null ||
        !identical(layout!.comments.firstOrNull, vela.mergedComments.firstOrNull));
    if (replaced || _style != style) clear();

    if (hdrAdaptiveActive) {
      if (_style != style || _hdrSelfFillPaint == null) {
        _hdrSelfFillPaint = Paint()..color = _adaptColor(_baseSelfFillColor);
        _hdrSelfStrokePaint = Paint()
          ..color = _adaptColor(_baseSelfStrokeColor)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.2;
      }
    } else {
      _hdrSelfFillPaint = null;
      _hdrSelfStrokePaint = null;
    }

    _style = style;
    _opacity = opacity;
    return changed;
  }

  void clear() {
    _cacheEpoch++;
    layout = null;
    _layoutSize = null;
    _widths.clear();
    var cur = _lruHead;
    while (cur != null) {
      final next = cur.next;
      cur.disposed = true;
      cur.prev = null;
      cur.next = null;
      cur.image.dispose();
      cur = next;
    }
    _lruHead = null;
    _lruTail = null;
    _sprites.clear();
    spriteBytes = 0;
  }

  DanmakuPaintItem? hitTestPainted(double x, double y) {
    final engine = layout;
    if (engine == null || _paintFrameSeq <= 0) return null;
    return engine.hitTestPainted(x, y, frameSeq: _paintFrameSeq);
  }

  void _appendSpriteToTail(_DanmakuSprite sprite) {
    final tail = _lruTail;
    sprite.prev = tail;
    sprite.next = null;
    if (tail != null) {
      tail.next = sprite;
    } else {
      _lruHead = sprite;
    }
    _lruTail = sprite;
  }

  void _touchSprite(_DanmakuSprite sprite) {
    if (identical(sprite, _lruTail)) return;
    final prev = sprite.prev;
    final next = sprite.next;
    if (prev != null) {
      prev.next = next;
    } else {
      _lruHead = next;
    }
    if (next != null) {
      next.prev = prev;
    }
    _appendSpriteToTail(sprite);
  }

  _DanmakuSprite? _popLruHead() {
    final head = _lruHead;
    if (head == null) return null;
    final next = head.next;
    _lruHead = next;
    if (next != null) {
      next.prev = null;
    } else {
      _lruTail = null;
    }
    head.prev = null;
    head.next = null;
    return head;
  }

  DanmakuCanvasLayout _ensureLayout(
    Size size,
    Duration now,
    DanmakuRenderView? pipeline,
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
    final referenceFont = style.scaled ? 40 * size.height / 1080 : 34.0;
    final baseFont = math.max(10.0, referenceFont * style.font);
    final bottom = style.avoidSubs ? math.max(40.0, size.height * 0.15) : 0.0;
    final top = style.avoidTop ? math.max(style.topPadding, bottom) : style.topPadding;
    var area = style.area;
    if (top > style.topPadding) {
      // Round only a partial row lost to the new reserve. Never exceed
      // the old row count, the configured lane cap or the free space.
      final free = size.height - top - math.max(style.bottomSafeMarginPx, bottom);
      final row = baseFont * config.lineHeightScale;
      if (free > 0 && row > 0) {
        final previous = ((free + top - style.topPadding) * area / row).floor();
        final limit = math.min(style.lanes, math.min(previous, (free / row).floor()));
        final rows = math.min(limit, (free * area / row).round());
        area = math.max(area, rows * row / free);
      }
    }
    _layoutSize = size;
    return layout = DanmakuCanvasLayout(
      comments: comments,
      canvasWidth: size.width,
      canvasHeight: size.height,
      measureWidth: _measureTextWidth,
      timeline: pipeline,
      displayAreaFraction: area,
      maxVisibleLanes: style.lanes,
      maxScreenDanmaku: style.active == 28
          ? DanmakuCanvasLayout.balancedLimit(
              width: size.width, height: size.height, font: baseFont,
              lineHeight: config.lineHeightScale, area: area,
              top: top, lanes: style.lanes,
              bottom: math.max(config.bottomSafeMarginPx, bottom),
            )
          : style.active,
      baseFontSize: baseFont,
      lineHeightScale: config.lineHeightScale,
      topPadding: top,
      bottomPadding: bottom,
      bottomSafeMarginPx: style.bottomSafeMarginPx,
      horizontalGap: baseFont * (12 / 40),
      scrollDuration: scroll,
      fixedDuration: fixed,
      followPlaybackSpeed: config.followPlaybackSpeed,
    );
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;

    final frameSeq = ++_paintFrameSeq;
    final now = _widget.positionProvider();
    final pipeline = DanmakuRenderView.from(_widget.pipeline);
    final previousLayout = layout;
    final engine = _ensureLayout(size, now, pipeline);
    final seek = pipeline?.seekRevision;
    final rate = pipeline?.playbackRate ?? 1;
    final layoutRebuilt =
        previousLayout != null && !identical(engine, previousLayout);
    final items = engine.advance(
      now,
      seek: _lastSeek != seek,
      rate: rate,
      maxCandidates: layoutRebuilt ? 200 : 48,
    );
    _lastSeek = seek;
    firstActiveItemY = items.isEmpty ? null : items[0].y;
    rasterizedLastFrame = 0;
    final prewarmUntil = now + _prewarm * rate;

    final clampedOpacity = _opacity!.clamp(0.0, 1.0);
    if (_lastImageOpacity != clampedOpacity) {
      _lastImageOpacity = clampedOpacity;
      _imagePaint.color = Colors.white.withValues(alpha: clampedOpacity);
    }
    if (_lastClipSize != size) {
      _lastClipSize = size;
      _lastClipRect = Offset.zero & size;
    }

    canvas.save();
    canvas.clipRect(_lastClipRect);
    final animTime = engine.animationTimeSec;
    final canvasWidth = size.width;
    final epoch = _cacheEpoch;
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final elapsed = animTime - item.startTimeSec;
      final x = switch (item.comment.mode) {
        DanmakuMode.topFixed || DanmakuMode.bottomFixed =>
          (canvasWidth - item.width) / 2,
        DanmakuMode.reverseScrollLtr => -item.width + elapsed * item.velocity,
        _ => canvasWidth - elapsed * item.velocity,
      };
      final cachedObj = item.cachedSprite;
      _DanmakuSprite? sprite;
      if (item.cachedSpriteEpoch == epoch &&
          cachedObj is _DanmakuSprite &&
          !cachedObj.disposed) {
        sprite = cachedObj;
        _touchSprite(sprite);
      } else {
        sprite = _obtainSprite(
          item.displayText,
          item.fontSize,
          item.comment.colorArgb,
        );
        if (sprite != null) {
          item.cacheSprite(sprite, epoch);
        }
      }
      if (sprite == null) continue;

      final spriteLeft = x - sprite.pad;
      final spriteTop = item.y - sprite.pad;
      final rawLeft = item.comment.isSelf
          ? math.min(spriteLeft, x - 6.0)
          : spriteLeft;
      final rawTop = item.comment.isSelf
          ? math.min(spriteTop, item.y - 2.0)
          : spriteTop;
      final rawRight = item.comment.isSelf
          ? math.max(spriteLeft + sprite.logicalWidth, x + item.width + 6.0)
          : spriteLeft + sprite.logicalWidth;
      final rawBottom = item.comment.isSelf
          ? math.max(
              spriteTop + sprite.logicalHeight,
              item.y + sprite.textHeight + 2.0,
            )
          : spriteTop + sprite.logicalHeight;

      final clippedLeft = math.max(_lastClipRect.left, rawLeft);
      final clippedTop = math.max(_lastClipRect.top, rawTop);
      final clippedRight = math.min(_lastClipRect.right, rawRight);
      final clippedBottom = math.min(_lastClipRect.bottom, rawBottom);
      if (clippedRight <= clippedLeft || clippedBottom <= clippedTop) {
        continue;
      }

      _paintComment(canvas, item, sprite, x, item.y);
      final timing = StartupTimingRecorder.instance;
      if (timing.awaitingFirstPaint && clampedOpacity > 0 &&
          x < canvasWidth && x + item.width > 0) {
        timing.awaitingFirstPaint = false;
        timing.milestone('firstPaint', mediaMs: now.inMilliseconds);
      }
      item.recordPaint(frameSeq, clippedLeft, clippedTop, clippedRight, clippedBottom);
    }
    canvas.restore();

    _prewarmSprites(engine, prewarmUntil, _rasterQuota);
  }

  void _prewarmSprites(DanmakuCanvasLayout engine, Duration until, int limit) {
    if (rasterizedLastFrame >= limit) return;
    var count = 0;
    final maxSteps = 2 * _rasterQuota;
    for (final comment in engine.upcoming(until)) {
      final description = engine.describe(comment);
      _obtainSprite(description.text, description.fontSize, comment.colorArgb);
      if (rasterizedLastFrame >= limit || ++count >= maxSteps) break;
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
    final rawArgb = style.white ? 0xFFFFFFFF : (colorArgb & 0xFFFFFFFF);
    final argb = style.hdrAdaptiveActive ? _adaptArgb(rawArgb) : rawArgb;
    final key = (text, argb, fontSize);
    final cached = _sprites[key];
    if (cached != null) {
      _touchSprite(cached);
      return cached;
    }
    if (rasterizedLastFrame >= _rasterQuota) return null;

    final color = (style.white && !style.hdrAdaptiveActive)
        ? Colors.white
        : Color(argb);
    final fill = _textPainter(text, fontSize, color: color);
    final widthKey = (text, fontSize);
    if (!_widths.containsKey(widthKey)) {
      _rememberWidth(widthKey, fill.width);
    }
    final pad = _padding;
    final widthPx = ((fill.width + 2 * pad) * style.dpr).ceil();
    final heightPx = ((fill.height + 2 * pad) * style.dpr).ceil();
    final bytes = widthPx * heightPx * 4;
    if (bytes > _maxRasterBytes) {
      fill.dispose();
      return null;
    }
    while (spriteBytes + bytes > _maxRasterBytes) {
      final victim = _popLruHead()!;
      _sprites.remove((victim.text, victim.argb, victim.fontSize));
      spriteBytes -= victim.bytes;
      victim.disposed = true;
      victim.image.dispose();
    }

    final recorder = ui.PictureRecorder();
    final recording = Canvas(recorder)..scale(style.dpr);
    final origin = Offset(pad, pad);
    if (style.stroke != DanmakuStrokeStyle.none) {
      final shadow = style.stroke == DanmakuStrokeStyle.shadow45;
      final outlineArgb = style.hdrAdaptiveActive ? _adaptArgb(0xFF000000) : 0xFF000000;
      final outlineColor = style.hdrAdaptiveActive
          ? Color(outlineArgb)
          : Colors.black;
      final outline = _textPainter(
        text,
        fontSize,
        foreground: Paint()
          ..color = outlineColor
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
      final sprite = _DanmakuSprite(
        image,
        style.dpr,
        pad,
        fill.height,
        text,
        argb,
        fontSize,
      );
      _sprites[key] = sprite;
      _appendSpriteToTail(sprite);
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
    DanmakuPaintItem item,
    _DanmakuSprite sprite,
    double dx,
    double dy,
  ) {
    if (item.comment.isSelf) {
      final pill = RRect.fromRectAndRadius(
        Rect.fromLTWH(dx - 6, dy - 2, item.width + 12, sprite.textHeight + 4),
        const Radius.circular(6),
      );
      canvas.drawRRect(pill, _hdrSelfFillPaint ?? _selfFillPaint);
      canvas.drawRRect(pill, _hdrSelfStrokePaint ?? _selfStrokePaint);
    }
    canvas.drawImageRect(
      sprite.image,
      sprite.srcRect,
      Rect.fromLTWH(
        dx - sprite.pad,
        dy - sprite.pad,
        sprite.logicalWidth,
        sprite.logicalHeight,
      ),
      _imagePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _DanmakuPainter oldDelegate) => true;
}

class _DanmakuSprite {
  _DanmakuSprite(
    this.image,
    this.dpr,
    this.pad,
    this.textHeight,
    this.text,
    this.argb,
    this.fontSize,
  ) : bytes = image.width * image.height * 4,
      logicalWidth = image.width / dpr,
      logicalHeight = image.height / dpr,
      srcRect = Rect.fromLTWH(
        0,
        0,
        image.width.toDouble(),
        image.height.toDouble(),
      );

  final ui.Image image;
  final double dpr;
  final double pad;
  final double textHeight;
  final String text;
  final int argb;
  final double fontSize;
  final int bytes;
  final double logicalWidth;
  final double logicalHeight;
  final Rect srcRect;

  _DanmakuSprite? prev;
  _DanmakuSprite? next;
  bool disposed = false;
}
