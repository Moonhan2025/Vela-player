import 'dart:collection';

import 'package:flutter/foundation.dart' show Listenable;
import 'package:vela_core/vela_core.dart';

import '../danmaku_session/index.dart' as render
    show DanmakuPresentationStyle, VelaDanmakuPipeline, DanmakuLayoutEngine, DanmakuLayoutItem;

// The painter owns layout and sprite caches. The timeline stays read-only.
extension type DanmakuRenderView._(render.VelaDanmakuPipeline _pipeline) {
  static DanmakuRenderView? from(DanmakuPipeline pipeline) =>
      pipeline is render.VelaDanmakuPipeline ? DanmakuRenderView._(pipeline) : null;

  Listenable get timelineChanges => _pipeline.timelineChanges;
  DanmakuFilterConfig get filterConfig => _pipeline.filterConfig;
  render.DanmakuPresentationStyle? get presentationStyle => _pipeline.presentationStyle;
  bool get hasPresentationPreferences => _pipeline.hasPresentationPreferences;
  List<DanmakuSourceInfo> get currentSources => _pipeline.currentSources;
  List<DanmakuComment> get mergedComments => UnmodifiableListView(_pipeline.mergedComments);
  int get seekRevision => _pipeline.seekRevision;
  double get playbackRate => _pipeline.playbackRate;
  int mergeCountFor(String id) => _pipeline.mergeCountFor(id);
  bool hasFormattedBurst(String id) => _pipeline.hasFormattedBurst(id);
}

/// Keep the active list and items in place. No copies or new per-item
/// objects on the paint path, and no access to the pipeline's writers.
extension type DanmakuCanvasLayout._(render.DanmakuLayoutEngine _layout) {
  factory DanmakuCanvasLayout({
    required List<DanmakuComment> comments,
    required double canvasWidth,
    required double canvasHeight,
    required double Function(String, double) measureWidth,
    required DanmakuRenderView? timeline,
    required double displayAreaFraction,
    required int maxVisibleLanes,
    required int maxScreenDanmaku,
    required double baseFontSize,
    required double lineHeightScale,
    required double topPadding,
    required double bottomPadding,
    required double bottomSafeMarginPx,
    required double horizontalGap,
    required Duration scrollDuration,
    required Duration fixedDuration,
    required bool followPlaybackSpeed,
  }) => DanmakuCanvasLayout._(render.DanmakuLayoutEngine(
    comments: comments,
    canvasWidth: canvasWidth,
    canvasHeight: canvasHeight,
    measureWidth: measureWidth,
    mergeCountFor: timeline?.mergeCountFor,
    hasFormattedBurst: timeline?.hasFormattedBurst,
    displayAreaFraction: displayAreaFraction,
    maxVisibleLanes: maxVisibleLanes,
    maxScreenDanmaku: maxScreenDanmaku,
    baseFontSize: baseFontSize,
    laneHeight: baseFontSize * lineHeightScale,
    lineHeightScale: lineHeightScale,
    topPadding: topPadding,
    bottomPadding: bottomPadding,
    bottomSafeMarginPx: bottomSafeMarginPx,
    horizontalGap: horizontalGap,
    scrollDuration: scrollDuration,
    fixedDuration: fixedDuration,
    followPlaybackSpeed: followPlaybackSpeed,
  ));

  static const balancedLimit = render.DanmakuLayoutEngine.balancedLimit;
  List<DanmakuComment> get comments => _layout.comments;
  double get topPadding => _layout.topPadding;
  double get animationTimeSec => _layout.animationTimeSec;
  double get maxItemLifetimeSec => _layout.maxItemLifetimeSec;
  Iterable<DanmakuComment> upcoming(Duration until) => _layout.upcoming(until);
  ({String text, double fontSize, int mergeCount}) describe(DanmakuComment comment) => _layout.describe(comment);

  DanmakuPaintFrame advance(Duration now, {required bool seek, required double rate, required int maxCandidates}) =>
      DanmakuPaintFrame._(_layout.advance(now, seek: seek, rate: rate, maxCandidates: maxCandidates));

  DanmakuPaintItem? hitTestPainted(double x, double y, {required int frameSeq}) {
    final item = _layout.hitTestPainted(x, y, frameSeq: frameSeq);
    return item == null ? null : DanmakuPaintItem._(item);
  }
}

extension type DanmakuPaintFrame._(List<render.DanmakuLayoutItem> _items) {
  bool get isEmpty => _items.isEmpty;
  int get length => _items.length;
  DanmakuPaintItem operator [](int index) => DanmakuPaintItem._(_items[index]);
}

extension type DanmakuPaintItem._(render.DanmakuLayoutItem _item) {
  DanmakuComment get comment => _item.comment;
  String get displayText => _item.displayText;
  double get startTimeSec => _item.startTimeSec;
  double get y => _item.y;
  double get velocity => _item.velocity;
  double get width => _item.width;
  double get fontSize => _item.fontSize;
  double get paintedLeft => _item.paintedLeft;
  double get paintedTop => _item.paintedTop;
  double get paintedRight => _item.paintedRight;
  double get paintedBottom => _item.paintedBottom;

  Object? get cachedSprite => _item.cachedSprite;
  int get cachedSpriteEpoch => _item.cachedSpriteEpoch;
  void cacheSprite(Object sprite, int epoch) {
    _item.cachedSprite = sprite;
    _item.cachedSpriteEpoch = epoch;
  }

  void recordPaint(int frame, double left, double top, double right, double bottom) {
    _item.lastPaintedFrame = frame;
    _item.paintedLeft = left;
    _item.paintedTop = top;
    _item.paintedRight = right;
    _item.paintedBottom = bottom;
  }
}
