import 'dart:math' as math;

import 'package:vela_core/vela_core.dart';

import 'danmaku_timeline_phase.dart';

/// Positioned danmaku item. Times belong to the animation clock.
class DanmakuLayoutItem {
  DanmakuLayoutItem({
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
  int _timelineIndex = -1;

  /// Painter-owned fast sprite cache reference to avoid per-frame key lookups.
  Object? cachedSprite;
  int cachedSpriteEpoch = 0;

  /// In-place painted bounds and frame sequence written by the painter only
  /// when the item actually renders with a non-null sprite inside the clip
  /// rect, avoiding per-frame Rect or hit-tree allocations.
  int lastPaintedFrame = -1;
  double paintedLeft = 0;
  double paintedTop = 0;
  double paintedRight = 0;
  double paintedBottom = 0;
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
           : math.max(bottomPadding, bottomSafeMarginPx),
       _scrollDurationSec = _seconds(scrollDuration),
       _fixedDurationSec = _seconds(fixedDuration) {
    final effectiveBottom = this.bottomPadding;
    final drawableHeight = math.max(0.0, canvasHeight - topPadding - effectiveBottom);
    _areaHeight = math.min(
      drawableHeight * displayAreaFraction.clamp(0.15, 1.0),
      maxVisibleLanes * laneHeight,
    );
    _maxItemLifetimeSec = math.max(_scrollDurationSec, _fixedDurationSec);
    _defaultMaxWindowUs =
        (_maxItemLifetimeSec * Duration.microsecondsPerSecond).ceil();
  }

  /// Default only. Bound simultaneous comments by usable lanes and glyphs
  /// per row. Collision checks and self-comment priority still apply.
  static int balancedLimit({
    required double width, required double height, required double font,
    required double lineHeight, required double area, required int lanes,
    required double top, required double bottom,
  }) {
    final available = math.max(0.0, height - top - bottom);
    final rows = (available * area / math.max(1.0, font * lineHeight)).floor();
    final capacity = math.min(rows, lanes) * width / math.max(1.0, font * 16);
    return capacity.round().clamp(4, 28);
  }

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

  final double _scrollDurationSec;
  final double _fixedDurationSec;
  late final double _areaHeight;
  late final double _maxItemLifetimeSec;
  late final int _defaultMaxWindowUs;

  final _active = <DanmakuLayoutItem>[];
  int _activeNonSelfCount = 0;
  double _minActiveEndTimeSec = double.infinity;
  int _nextIndex = 0;
  int _prewarmIndex = 0;
  late final _phase = DanmakuTimelinePhase.of(comments);
  late final _geometry = (canvasWidth, canvasHeight, _areaHeight, topPadding,
      bottomPadding, baseFontSize, lineHeightScale, laneHeight, horizontalGap,
      scrollDuration, fixedDuration, maxScreenDanmaku);
  int? _generation;
  Duration? _lastPosition;
  double _animationTimeSec = 0;

  double get animationTimeSec => _animationTimeSec;
  double get maxItemLifetimeSec => _maxItemLifetimeSec;

  /// Reverse-scans active items and returns the top-most (last-painted) item
  /// whose painted bounds in [frameSeq] contain `(x, y)`.
  ///
  /// Allocates nothing per frame; only called on pointer events.
  DanmakuLayoutItem? hitTestPainted(
    double x,
    double y, {
    required int frameSeq,
  }) {
    if (!x.isFinite || !y.isFinite || frameSeq < 0) return null;
    for (var i = _active.length - 1; i >= 0; i--) {
      final item = _active[i];
      if (item.lastPaintedFrame != frameSeq) continue;
      if (item.paintedRight <= item.paintedLeft ||
          item.paintedBottom <= item.paintedTop) {
        continue;
      }
      if (x >= item.paintedLeft &&
          x <= item.paintedRight &&
          y >= item.paintedTop &&
          y <= item.paintedBottom) {
        return item;
      }
    }
    return null;
  }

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

  @pragma('vm:prefer-inline')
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

  @pragma('vm:prefer-inline')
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
    final posUs = position.inMicroseconds;
    final clock = followPlaybackSpeed ? null : _phase;
    final generationChanged = _generation != null && _generation != _phase.generation;
    final hardSeek = previous != null && (seek || position < previous);
    if (hardSeek && !generationChanged) _phase.reset();
    _generation = _phase.generation;
    if (clock != null) {
      clock.lifetimeUs = _defaultMaxWindowUs;
      clock.observe(posUs, rate.isFinite && rate > 0 ? rate : 1.0);
    }
    final now = clock?.animationAt(posUs);
    final minWindowUs = now == null
        ? posUs - _defaultMaxWindowUs
        : clock!.windowStart(now - _defaultMaxWindowUs);
    final rebuild = previous == null || generationChanged || hardSeek ||
        previous.inMicroseconds < minWindowUs;
    // Preserve the original incremental media-clock arithmetic in follow mode.
    if (now != null) {
      _animationTimeSec = now / Duration.microsecondsPerSecond;
    } else if (rebuild) {
      _animationTimeSec = _seconds(position);
    } else {
      _animationTimeSec +=
          (posUs - previous.inMicroseconds) / Duration.microsecondsPerSecond;
    }
    double seconds(int us) => clock == null
        ? _animationTimeSec - (posUs - us) * (1.0 / Duration.microsecondsPerSecond)
        : clock.animationAt(us) / Duration.microsecondsPerSecond;
    final oldCursor = _nextIndex;
    final oldCount = _active.length;
    var budget = maxCandidates;
    if (rebuild) {
      _active.clear();
      _activeNonSelfCount = 0;
      _minActiveEndTimeSec = double.infinity;
      final saved = _phase.resume(followPlaybackSpeed, _geometry, posUs, budget);
      _nextIndex = _lowerBoundUs(minWindowUs);
      if (saved != null && saved.cursor >= _nextIndex) {
        // Restore only live rows. Keep the cursor past rejected candidates,
        // and never replay blockers excluded by the first post-seek window.
        var sameMetrics = true;
        for (var i = 0; i < saved.count; i++) {
          final placement = saved[i];
          final comment = comments[placement.index];
          final us = comment.timestamp.inMicroseconds;
          if (us < minWindowUs) continue;
          // A wider glyph can displace even unchanged rows after it.
          sameMetrics = _place(comment, seconds(us), index: placement.index,
              saved: sameMetrics ? placement : null);
          budget--;
        }
        _nextIndex = saved.cursor;
      }
      _prewarmIndex = _nextIndex;
    }
    _lastPosition = position;

    final totalComments = comments.length;
    if (_nextIndex < totalComments &&
        comments[_nextIndex].timestamp.inMicroseconds < minWindowUs) {
      _nextIndex = _lowerBoundUs(minWindowUs, startLow: _nextIndex);
    }
    final end = math.min(totalComments, _nextIndex + budget);
    while (_nextIndex < end) {
      final comment = comments[_nextIndex];
      final commentUs = comment.timestamp.inMicroseconds;
      if (commentUs > posUs) break;
      _nextIndex++;
      final start = seconds(commentUs);
      if (start >= _minActiveEndTimeSec) {
        _expire(start);
      }
      _place(comment, start, index: _nextIndex - 1);
    }
    if (_animationTimeSec >= _minActiveEndTimeSec) {
      _expire(_animationTimeSec);
    }
    if (rebuild || oldCursor != _nextIndex || oldCount != _active.length) {
      final snapshot = _phase.beginSave(
        followPlaybackSpeed, _geometry, posUs, _nextIndex, _active.length,
      );
      if (snapshot != null) {
        for (var i = 0; i < _active.length; i++) {
          final row = _active[i];
          snapshot.write(i, row._timelineIndex, row.width, row.y);
        }
      }
    }
    return _active;
  }

  /// Entries ahead of the layout cursor, in deadline order.
  Iterable<DanmakuComment> upcoming(Duration until) {
    if (_prewarmIndex < _nextIndex) _prewarmIndex = _nextIndex;
    final position = _lastPosition;
    final total = comments.length;
    if (position != null &&
        _prewarmIndex < total &&
        comments[_prewarmIndex].timestamp.inMicroseconds <=
            position.inMicroseconds) {
      _prewarmIndex = _lowerBoundUs(
        position.inMicroseconds + 1,
        startLow: _prewarmIndex,
      );
    }
    final untilUs = until.inMicroseconds;
    if (_prewarmIndex >= total ||
        comments[_prewarmIndex].timestamp.inMicroseconds > untilUs) {
      return const <DanmakuComment>[];
    }
    return _UpcomingCommentsIterable(this, untilUs);
  }

  int _lowerBoundUs(int timeUs, {int startLow = 0}) {
    var low = startLow;
    var high = comments.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (comments[mid].timestamp.inMicroseconds < timeUs) {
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
    final len = _active.length;
    if (len == 0 || time < _minActiveEndTimeSec) return;
    var write = 0;
    var nextMinEnd = double.infinity;
    var nonSelf = 0;
    for (var read = 0; read < len; read++) {
      final item = _active[read];
      final end = item.endTimeSec;
      if (end > time) {
        if (write != read) _active[write] = item;
        write++;
        if (end < nextMinEnd) nextMinEnd = end;
        if (!item.comment.isSelf) nonSelf++;
      }
    }
    _active.length = write;
    _minActiveEndTimeSec = nextMinEnd;
    _activeNonSelfCount = nonSelf;
  }

  @pragma('vm:prefer-inline')
  bool _place(
    DanmakuComment comment,
    double start, {
    int index = -1,
    LanePlacement? saved,
    List<DanmakuLayoutItem>? output,
  }) {
    if (!comment.isSelf &&
        maxScreenDanmaku > 0 &&
        _activeNonSelfCount >= maxScreenDanmaku) {
      return false;
    }
    final description = describe(comment);
    final height = math.max(laneHeight, description.fontSize * lineHeightScale);
    if (height > _areaHeight || canvasWidth <= 0) return false;

    final bottom = comment.mode == DanmakuMode.bottomFixed;
    final fixed = bottom || comment.mode == DanmakuMode.topFixed;
    final width = math.max(1.0, measureWidth(description.text, description.fontSize));
    final duration = fixed ? _fixedDurationSec : _scrollDurationSec;
    final velocity = fixed ? 0.0 : (canvasWidth + width) / duration;
    final reused = saved != null && saved.width == width;
    final y = reused
        ? saved.y
        : _findLane(comment, start, velocity, height, bottom, fixed);
    if (y == null) return false;

    final endTime = start + duration;
    final item = DanmakuLayoutItem(
      comment: comment,
      mergeCount: description.mergeCount,
      displayText: description.text,
      startTimeSec: start,
      endTimeSec: endTime,
      y: y,
      width: width,
      height: height,
      fontSize: description.fontSize,
      velocity: velocity,
    );
    item._timelineIndex = index;
    _active.add(item);
    if (endTime < _minActiveEndTimeSec) _minActiveEndTimeSec = endTime;
    if (!comment.isSelf) _activeNonSelfCount++;
    output?.add(item);
    return reused;
  }

  @pragma('vm:prefer-inline')
  double? _findLane(
    DanmakuComment comment,
    double start,
    double velocity,
    double height,
    bool bottom,
    bool fixed,
  ) {
    final minY = bottom ? canvasHeight - bottomPadding - _areaHeight : topPadding;
    final maxY = bottom ? canvasHeight - bottomPadding : topPadding + _areaHeight;
    final firstY = bottom ? maxY - height : minY;
    final activeLen = _active.length;
    var y = firstY;
    // Each blocker rules out every position up to its edge. Move there
    // immediately, then check every other item once around the active list.
    var i = 0;
    var remaining = activeLen;
    while (remaining-- > 0) {
      if (i == activeLen) i = 0;
      final item = _active[i++];
      if (y >= item.y + item.height || item.y >= y + height) continue;
      if (!fixed &&
          item.comment.mode == comment.mode &&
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
      final nextY = bottom ? item.y - height : item.y + item.height;
      if (nextY == y) continue;
      if (!(nextY >= minY && nextY + height <= maxY)) {
        return comment.isSelf ? firstY : null;
      }
      y = nextY;
      remaining = activeLen - 1;
    }
    return y;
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
    for (var i = 0; i < comments.length; i++) {
      final comment = comments[i];
      final start = _seconds(comment.timestamp);
      engine._expire(start);
      engine._place(comment, start, output: output);
    }
    return output;
  }
}

final class _UpcomingCommentsIterable extends Iterable<DanmakuComment> {
  const _UpcomingCommentsIterable(this._engine, this._untilUs);

  final DanmakuLayoutEngine _engine;
  final int _untilUs;

  @override
  Iterator<DanmakuComment> get iterator =>
      _UpcomingCommentsIterator(_engine, _untilUs);
}

final class _UpcomingCommentsIterator implements Iterator<DanmakuComment> {
  _UpcomingCommentsIterator(this._engine, this._untilUs);

  final DanmakuLayoutEngine _engine;
  final int _untilUs;
  DanmakuComment? _current;

  @override
  DanmakuComment get current => _current!;

  @override
  bool moveNext() {
    final idx = _engine._prewarmIndex;
    final comments = _engine.comments;
    if (idx >= comments.length) return false;
    final comment = comments[idx];
    if (comment.timestamp.inMicroseconds > _untilUs) return false;
    _engine._prewarmIndex = idx + 1;
    _current = comment;
    return true;
  }
}
