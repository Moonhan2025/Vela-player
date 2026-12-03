import 'dart:math' as math;

import 'package:vela_core/vela_core.dart';

/// Positioned danmaku item. Times belong to the animation clock.
class DanmakuLayoutItem {
  const DanmakuLayoutItem({
    required this.comment,
    required this.mergeCount,
    required this.displayText,
    required this.startTimeSec,
    required this.endTimeSec,
    required this.y,
    required this.width,
    required this.height,
    required this.fontSize,
    required this.velocity,
  });

  final DanmakuComment comment;
  final int mergeCount;
  final String displayText;
  final double startTimeSec;
  final double endTimeSec;
  final double y;
  final double width;
  final double height;
  final double fontSize;
  final double velocity;
}

/// Advances through an immutable, timestamp-sorted timeline once during
/// ordinary playback. Seeks binary-search the earliest potentially live item.
class DanmakuLayoutEngine {
  DanmakuLayoutEngine({
    required this.comments,
    required this.canvasWidth,
    required this.canvasHeight,
    required this.measureWidth,
    this.mergeCountFor,
    this.hasFormattedBurst,
    this.displayAreaFraction = 0.55,
    this.maxVisibleLanes = 12,
    this.maxScreenDanmaku = 28,
    this.baseFontSize = 28,
    this.laneHeight = 34,
    this.lineHeightScale = 1.35,
    this.topPadding = 16,
    double bottomPadding = 32,
    double bottomSafeMarginPx = 0,
    this.horizontalGap = 24,
    this.scrollDuration = defaultScrollDuration,
    this.fixedDuration = defaultFixedDuration,
    this.followPlaybackSpeed = true,
  }) : bottomPadding = bottomSafeMarginPx == 0
           ? bottomPadding
           : math.max(bottomPadding, bottomSafeMarginPx);

  static const defaultScrollDuration = Duration(seconds: 12);
  static const defaultFixedDuration = Duration(seconds: 5);

  final List<DanmakuComment> comments;
  final double canvasWidth;
  final double canvasHeight;
  final double Function(String text, double fontSize) measureWidth;
  final int Function(String id)? mergeCountFor;
  final bool Function(String id)? hasFormattedBurst;
  final double displayAreaFraction;
  final int maxVisibleLanes;
  final int maxScreenDanmaku;
  final double baseFontSize;
  final double laneHeight;
  final double lineHeightScale;
  final double topPadding;
  final double bottomPadding;
  final double horizontalGap;
  final Duration scrollDuration;
  final Duration fixedDuration;
  final bool followPlaybackSpeed;

  final _active = <DanmakuLayoutItem>[];
  int _nextIndex = 0;
  int _prewarmIndex = 0;
  Duration? _lastPosition;
  double _animationTimeSec = 0;

  double get animationTimeSec => _animationTimeSec;
  double get maxItemLifetimeSec =>
      math.max(scrollDuration.inMicroseconds, fixedDuration.inMicroseconds) /
      Duration.microsecondsPerSecond;

  static double mergedFontSize(
    double baseSize,
    int mergeCount, {
    double growth = 8,
    double maxSize = 100,
  }) {
    if (mergeCount <= 1) return baseSize;
    final scaled = baseSize + (growth * math.log(mergeCount)).roundToDouble();
    return math.min(math.max(baseSize, maxSize), scaled);
  }

  static String formatMergedText(String rawText, int mergeCount) =>
      mergeCount <= 1 ? rawText : '${rawText}x$mergeCount';

  static bool rollingDanmakuCollides({
    required double previousStartTime,
    required double previousEndTime,
    required double previousLength,
    required double previousVelocity,
    required double startTime,
    required double velocity,
    double horizontalGap = 24,
    double safetyMarginSec = 0.05,
  }) {
    final effectiveLength = previousLength + horizontalGap;
    final deltaX = (startTime - previousStartTime) * previousVelocity - effectiveLength;
    if (deltaX < 0) return true;

    final deltaVelocity = velocity - previousVelocity;
    if (deltaVelocity <= 0) return false;
    final catchUpTime = deltaX / deltaVelocity;
    final remainingTime = previousEndTime - startTime;
    return catchUpTime < remainingTime + safetyMarginSec;
  }

  ({String text, double fontSize, int mergeCount}) describe(
    DanmakuComment comment,
  ) {
    final count = comment.isSelf ? 1 : (mergeCountFor?.call(comment.id) ?? 1);
    final selfScale =
        comment.isSelf ? (comment.fontSize / 25).clamp(0.5, 2.0) : 1.0;
    return (
      text: hasFormattedBurst?.call(comment.id) == true
          ? comment.text
          : formatMergedText(comment.text, count),
      fontSize: mergedFontSize(
        baseFontSize * selfScale,
        count,
        growth: baseFontSize * (8 / 66),
        maxSize: baseFontSize * (100 / 66),
      ),
      mergeCount: count,
    );
  }

  /// Valid until the next [advance] call. [rate] converts media-clock
  /// deltas to elapsed presentation time for constant-speed comments.
  List<DanmakuLayoutItem> advance(
    Duration position, {
    double rate = 1,
    bool seek = false,
    int maxCandidates = 48,
  }) {
    final previous = _lastPosition;
    final speed = followPlaybackSpeed || !rate.isFinite || rate <= 0 ? 1.0 : rate;
    final maxWindow = Duration(
      microseconds: (maxItemLifetimeSec * speed * Duration.microsecondsPerSecond).ceil(),
    );
    final delta = previous == null ? Duration.zero : position - previous;
    if (previous == null || seek || delta < Duration.zero || delta > maxWindow) {
      _active.clear();
      _nextIndex = _lowerBound(position - maxWindow);
      _prewarmIndex = _nextIndex;
      _animationTimeSec = _seconds(position) / speed;
    } else {
      _animationTimeSec += _seconds(delta) / speed;
    }
    _lastPosition = position;

    if (_nextIndex < comments.length &&
        comments[_nextIndex].timestamp < position - maxWindow) {
      _nextIndex = _lowerBound(position - maxWindow);
    }
    final end = math.min(comments.length, _nextIndex + maxCandidates);
    while (_nextIndex < end) {
      final comment = comments[_nextIndex];
      if (comment.timestamp > position) break;
      _nextIndex++;
      final start = _animationTimeSec - _seconds(position - comment.timestamp) / speed;
      _expire(start);
      _place(comment, start);
    }
    _expire(_animationTimeSec);
    return _active;
  }

  /// Entries ahead of the layout cursor, in deadline order.
  Iterable<DanmakuComment> upcoming(Duration until) sync* {
    _prewarmIndex = math.max(_prewarmIndex, _nextIndex);
    final position = _lastPosition;
    if (position != null && _prewarmIndex < comments.length &&
        comments[_prewarmIndex].timestamp <= position) {
      _prewarmIndex = _lowerBound(position + const Duration(microseconds: 1));
    }
    while (_prewarmIndex < comments.length) {
      final comment = comments[_prewarmIndex];
      if (comment.timestamp > until) break;
      _prewarmIndex++;
      yield comment;
    }
  }

  int _lowerBound(Duration time) {
    var low = 0;
    var high = comments.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (comments[mid].timestamp < time) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  static double _seconds(Duration duration) =>
      duration.inMicroseconds / Duration.microsecondsPerSecond;

  void _expire(double time) {
    _active.removeWhere((item) => item.endTimeSec <= time);
  }

  void _place(
    DanmakuComment comment,
    double start, {
    List<DanmakuLayoutItem>? output,
  }) {
    if (!comment.isSelf && maxScreenDanmaku > 0 && _active.length >= maxScreenDanmaku &&
        _active.where((item) => !item.comment.isSelf).length >= maxScreenDanmaku) {
      return;
    }
    final description = describe(comment);
    final height = math.max(laneHeight, description.fontSize * lineHeightScale);
    final bottom = comment.mode == DanmakuMode.bottomFixed;
    final fixed = bottom || comment.mode == DanmakuMode.topFixed;
    final drawableHeight = math.max(0.0, canvasHeight - topPadding - bottomPadding);
    final areaHeight = math.min(
      drawableHeight * displayAreaFraction.clamp(0.15, 1.0),
      maxVisibleLanes * laneHeight,
    );
    if (height > areaHeight || canvasWidth <= 0) return;

    final width = math.max(1.0, measureWidth(description.text, description.fontSize));
    final duration = _seconds(fixed ? fixedDuration : scrollDuration);
    final velocity = fixed ? 0.0 : (canvasWidth + width) / duration;
    final minY = bottom ? canvasHeight - bottomPadding - areaHeight : topPadding;
    final maxY = bottom ? canvasHeight - bottomPadding : topPadding + areaHeight;
    final firstY = bottom ? maxY - height : minY;
    double? y = firstY;
    while (y != null) {
      double? nextY;
      for (final item in _active) {
        if (y >= item.y + item.height || item.y >= y + height) continue;
        if (!fixed && item.comment.mode == comment.mode &&
            !rollingDanmakuCollides(
              previousStartTime: item.startTimeSec,
              previousEndTime: item.endTimeSec,
              previousLength: item.width,
              previousVelocity: item.velocity,
              startTime: start,
              velocity: velocity,
              horizontalGap: horizontalGap,
            )) {
          continue;
        }
        final adjacent = bottom ? item.y - height : item.y + item.height;
        nextY = nextY == null
            ? adjacent
            : (bottom ? math.min(nextY, adjacent) : math.max(nextY, adjacent));
      }
      if (nextY == null) break;
      y = nextY >= minY && nextY + height <= maxY ? nextY : null;
    }
    if (y == null && !comment.isSelf) return;

    final item = DanmakuLayoutItem(
      comment: comment,
      mergeCount: description.mergeCount,
      displayText: description.text,
      startTimeSec: start,
      endTimeSec: start + duration,
      y: y ?? firstY,
      width: width,
      height: height,
      fontSize: description.fontSize,
      velocity: velocity,
    );
    _active.add(item);
    output?.add(item);
  }

  /// Batch entry point for consumers that need the full schedule.
  static List<DanmakuLayoutItem> layout({
    required List<DanmakuComment> comments,
    required double canvasWidth,
    required double canvasHeight,
    required double Function(String text, double fontSize) measureWidth,
    Map<String, int> mergeCounts = const <String, int>{},
    double displayAreaFraction = 0.55,
    int maxVisibleLanes = 12,
    int maxScreenDanmaku = 28,
    double baseFontSize = 28,
    double laneHeight = 34,
    double topPadding = 16,
    double bottomPadding = 32,
    double horizontalGap = 24,
    Duration scrollDuration = defaultScrollDuration,
    Duration fixedDuration = defaultFixedDuration,
  }) {
    final engine = DanmakuLayoutEngine(
      comments: comments,
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      measureWidth: measureWidth,
      mergeCountFor: (id) => mergeCounts[id] ?? 1,
      displayAreaFraction: displayAreaFraction,
      maxVisibleLanes: maxVisibleLanes,
      maxScreenDanmaku: maxScreenDanmaku,
      baseFontSize: baseFontSize,
      laneHeight: laneHeight,
      topPadding: topPadding,
      bottomPadding: bottomPadding,
      horizontalGap: horizontalGap,
      scrollDuration: scrollDuration,
      fixedDuration: fixedDuration,
    );
    final output = <DanmakuLayoutItem>[];
    for (final comment in comments) {
      final start = _seconds(comment.timestamp);
      engine._expire(start);
      engine._place(comment, start, output: output);
    }
    return output;
  }
}
