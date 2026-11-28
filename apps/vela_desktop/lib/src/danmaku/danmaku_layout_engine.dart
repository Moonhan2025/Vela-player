import 'dart:math' as math;

import 'package:vela_core/vela_core.dart';

/// Positioned danmaku item produced deterministically by [DanmakuLayoutEngine]
/// so comments never jump lanes mid-flight or collide in dense scenes.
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

class _ActiveLaneEntry {
  const _ActiveLaneEntry({
    required this.y,
    required this.height,
    required this.startTime,
    required this.endTime,
    required this.length,
    required this.velocity,
  });

  final double y;
  final double height;
  final double startTime;
  final double endTime;
  final double length;
  final double velocity;
}

class _PendingItem {
  _PendingItem({
    required this.comment,
    required this.mergeCount,
    required this.displayText,
    required this.startTime,
    required this.endTime,
    required this.fontSize,
    required this.width,
  });

  final DanmakuComment comment;
  final int mergeCount;
  final String displayText;
  final double startTime;
  final double endTime;
  final double fontSize;
  final double width;
  bool dropped = false;
}

/// Deterministic danmaku layout engine ported from Stage 0 `uosc_danmaku`'s
/// `DanmakuArray` (`modules/parse.lua`).
///
/// Enforces:
/// 1) Logarithmic font scaling and `xN` suffix formatting for merged repeats.
/// 2) Per-screen active comment limit ([maxScreenDanmaku]) preserving `isSelf`.
/// 3) Velocity-aware catch-up collision checks (`rollingDanmakuCollides`).
/// 4) Strict [maxVisibleLanes] and [displayAreaFraction] bounds.
class DanmakuLayoutEngine {
  const DanmakuLayoutEngine._();

  static const Duration defaultScrollDuration = Duration(seconds: 14);
  static const Duration defaultFixedDuration = Duration(seconds: 5);

  /// Stage 0 logarithmic font growth for merged duplicate comments.
  static double mergedFontSize(
    double baseSize,
    int mergeCount, {
    double growth = 8.0,
    double maxSize = 100.0,
  }) {
    if (mergeCount <= 1) return baseSize;
    final scaled = baseSize + (growth * math.log(mergeCount)).roundToDouble();
    return math.min(math.max(baseSize, maxSize), scaled);
  }

  /// Formats display text with an `xN` suffix when duplicates were merged,
  /// matching `uosc_danmaku`'s ASS text (no separating space).
  static String formatMergedText(String rawText, int mergeCount) {
    if (mergeCount <= 1) return rawText;
    return '${rawText}x$mergeCount';
  }

  /// Velocity-aware collision test ported from `rolling_danmaku_collides`.
  ///
  /// Returns `true` if placing a new comment with [startTime] and [velocity]
  /// on the same lane as [previous] would overlap at entry or catch up before
  /// [previous] clears the opposite edge of the screen.
  static bool rollingDanmakuCollides({
    required double previousStartTime,
    required double previousEndTime,
    required double previousLength,
    required double previousVelocity,
    required double startTime,
    required double velocity,
    double horizontalGap = 24.0,
    double safetyMarginSec = 0.05,
  }) {
    final effectiveLength = previousLength + horizontalGap;
    final deltaX = (startTime - previousStartTime) * previousVelocity - effectiveLength;
    if (deltaX < 0) {
      return true;
    }

    final deltaVelocity = velocity - previousVelocity;
    if (deltaVelocity <= 0) {
      return false;
    }

    final catchUpTime = deltaX / deltaVelocity;
    final remainingTime = previousEndTime - startTime;
    return catchUpTime < remainingTime + safetyMarginSec;
  }

  static List<DanmakuLayoutItem> layout({
    required List<DanmakuComment> comments,
    required double canvasWidth,
    required double canvasHeight,
    required double Function(String text, double fontSize) measureWidth,
    Map<String, int> mergeCounts = const <String, int>{},
    double displayAreaFraction = 0.55,
    int maxVisibleLanes = 12,
    int maxScreenDanmaku = 28,
    double baseFontSize = 26.0,
    double laneHeight = 34.0,
    double topPadding = 16.0,
    double bottomPadding = 32.0,
    double horizontalGap = 24.0,
    Duration scrollDuration = defaultScrollDuration,
    Duration fixedDuration = defaultFixedDuration,
  }) {
    if (comments.isEmpty || canvasWidth <= 0 || canvasHeight <= 0) {
      return const <DanmakuLayoutItem>[];
    }

    final scrollSec = math.max(1.0, scrollDuration.inMicroseconds / 1000000.0);
    final fixedSec = math.max(0.5, fixedDuration.inMicroseconds / 1000000.0);
    // Constant scroll speed: longer comments keep travelling for longer
    // instead of speeding up to finish in the same time window.
    final scrollVelocity = canvasWidth / scrollSec;

    // 1. Build pending items with merged `xN` labels & logarithmic font sizes.
    // uosc_danmaku grows merged fonts by 8pt per log(n) at a 66pt base, max 100.
    final mergeGrowth = baseFontSize * (8.0 / 66.0);
    final mergeMaxSize = baseFontSize * (100.0 / 66.0);
    final pending = <_PendingItem>[];
    for (final c in comments) {
      final count = c.isSelf ? 1 : (mergeCounts[c.id] ?? 1);
      final startSec = c.timestamp.inMicroseconds / 1000000.0;
      final isFixed = c.mode == DanmakuMode.topFixed ||
          c.mode == DanmakuMode.bottomFixed;
      final selfScale =
          c.isSelf ? (c.fontSize / 25.0).clamp(0.5, 2.0) : 1.0;
      final fs = mergedFontSize(
        baseFontSize * selfScale,
        count,
        growth: mergeGrowth,
        maxSize: mergeMaxSize,
      );
      final displayText = formatMergedText(c.text, count);
      final width = math.max(1.0, measureWidth(displayText, fs));
      final endSec = isFixed
          ? startSec + fixedSec
          : startSec + (canvasWidth + width) / scrollVelocity;
      pending.add(
        _PendingItem(
          comment: c,
          mergeCount: count,
          displayText: displayText,
          startTime: startSec,
          endTime: endSec,
          fontSize: fs,
          width: width,
        ),
      );
    }

    // 2. Enforce maxScreenDanmaku cap (Stage 0 `limit_danmaku`), never dropping `isSelf`.
    if (maxScreenDanmaku > 0 && pending.length > maxScreenDanmaku) {
      final activeWindow = <_PendingItem>[];
      for (final item in pending) {
        activeWindow.removeWhere((w) => w.endTime <= item.startTime);
        if (item.comment.isSelf) {
          activeWindow.add(item);
          continue;
        }
        final nonSelfCount =
            activeWindow.where((w) => !w.comment.isSelf).length;
        if (nonSelfCount < maxScreenDanmaku) {
          activeWindow.add(item);
          continue;
        }

        _PendingItem? latestEnding;
        var latestIdx = -1;
        for (var i = 0; i < activeWindow.length; i++) {
          final candidate = activeWindow[i];
          if (candidate.comment.isSelf) continue;
          if (latestEnding == null ||
              candidate.endTime > latestEnding.endTime) {
            latestEnding = candidate;
            latestIdx = i;
          }
        }
        if (latestEnding != null && latestEnding.endTime > item.endTime) {
          latestEnding.dropped = true;
          activeWindow[latestIdx] = item;
        } else {
          item.dropped = true;
        }
      }
    }

    // 3. Enforce both `displayAreaFraction` and `maxVisibleLanes`.
    final clampedArea = displayAreaFraction.clamp(0.25, 1.0);
    final areaHeight = math.max(laneHeight, canvasHeight * clampedArea);
    final effectiveLaneCap = math.max(1, maxVisibleLanes);
    final allowedScrollLanes = math.min(
      effectiveLaneCap,
      math.max(1, ((areaHeight - topPadding) / laneHeight).floor()),
    );
    final maxRollBottom = topPadding + allowedScrollLanes * laneHeight;

    final maxFixedLanes = math.min(
      math.max(2, (effectiveLaneCap / 2).ceil()),
      math.max(1, ((canvasHeight * 0.30) / laneHeight).floor()),
    );
    final maxTopFixedBottom = topPadding + maxFixedLanes * laneHeight;
    final minBottomFixedTop =
        math.max(topPadding, canvasHeight - bottomPadding - maxFixedLanes * laneHeight);

    final rtlEntries = <_ActiveLaneEntry>[];
    final ltrEntries = <_ActiveLaneEntry>[];
    final topFixedEntries = <_ActiveLaneEntry>[];
    final bottomFixedEntries = <_ActiveLaneEntry>[];

    final laidOut = <DanmakuLayoutItem>[];

    for (final item in pending) {
      if (item.dropped) continue;
      final c = item.comment;
      final width = item.width;
      // Lanes reserve the pitch plus extra room for merged (larger) fonts.
      final itemHeight = math.max(laneHeight, item.fontSize * 1.5);

      if (c.mode == DanmakuMode.topFixed) {
        topFixedEntries.removeWhere((e) => e.endTime <= item.startTime);
        var y = _findTopY(
          topFixedEntries,
          startY: topPadding,
          maxBottom: maxTopFixedBottom,
          height: itemHeight,
          collides: (_) => true,
        );
        if (y == null && c.isSelf) {
          y = topPadding;
        }
        if (y == null) continue;
        topFixedEntries.add(
          _ActiveLaneEntry(
            y: y,
            height: itemHeight,
            startTime: item.startTime,
            endTime: item.endTime,
            length: width,
            velocity: 0,
          ),
        );
        // Fixed comments hold their lane for their whole lifetime; scrolling
        // comments must not be scheduled across them.
        final fixedBlocker = _ActiveLaneEntry(
          y: y,
          height: itemHeight,
          startTime: item.startTime,
          endTime: item.endTime,
          length: width,
          velocity: 0,
        );
        rtlEntries.add(fixedBlocker);
        ltrEntries.add(fixedBlocker);
        laidOut.add(
          DanmakuLayoutItem(
            comment: c,
            mergeCount: item.mergeCount,
            displayText: item.displayText,
            startTimeSec: item.startTime,
            endTimeSec: item.endTime,
            y: y,
            width: width,
            height: itemHeight,
            fontSize: item.fontSize,
            velocity: 0,
          ),
        );
      } else if (c.mode == DanmakuMode.bottomFixed) {
        bottomFixedEntries.removeWhere((e) => e.endTime <= item.startTime);
        final bottomLimit = canvasHeight - bottomPadding;
        var y = _findBottomY(
          bottomFixedEntries,
          bottomEdge: bottomLimit,
          minTop: minBottomFixedTop,
          height: itemHeight,
        );
        if (y == null && c.isSelf) {
          y = math.max(topPadding, bottomLimit - itemHeight);
        }
        if (y == null) continue;
        bottomFixedEntries.add(
          _ActiveLaneEntry(
            y: y,
            height: itemHeight,
            startTime: item.startTime,
            endTime: item.endTime,
            length: width,
            velocity: 0,
          ),
        );
        laidOut.add(
          DanmakuLayoutItem(
            comment: c,
            mergeCount: item.mergeCount,
            displayText: item.displayText,
            startTimeSec: item.startTime,
            endTimeSec: item.endTime,
            y: y,
            width: width,
            height: itemHeight,
            fontSize: item.fontSize,
            velocity: 0,
          ),
        );
      } else if (c.mode == DanmakuMode.reverseScrollLtr) {
        ltrEntries.removeWhere((e) => e.endTime <= item.startTime);
        final velocity = scrollVelocity;
        var y = _findTopY(
          ltrEntries,
          startY: topPadding,
          maxBottom: maxRollBottom,
          height: itemHeight,
          collides: (prev) => rollingDanmakuCollides(
            previousStartTime: prev.startTime,
            previousEndTime: prev.endTime,
            previousLength: prev.length,
            previousVelocity: prev.velocity,
            startTime: item.startTime,
            velocity: velocity,
            horizontalGap: horizontalGap,
          ),
        );
        if (y == null && c.isSelf) {
          y = topPadding;
        }
        if (y == null) continue;
        ltrEntries.add(
          _ActiveLaneEntry(
            y: y,
            height: itemHeight,
            startTime: item.startTime,
            endTime: item.endTime,
            length: width,
            velocity: velocity,
          ),
        );
        laidOut.add(
          DanmakuLayoutItem(
            comment: c,
            mergeCount: item.mergeCount,
            displayText: item.displayText,
            startTimeSec: item.startTime,
            endTimeSec: item.endTime,
            y: y,
            width: width,
            height: itemHeight,
            fontSize: item.fontSize,
            velocity: velocity,
          ),
        );
      } else {
        rtlEntries.removeWhere((e) => e.endTime <= item.startTime);
        final velocity = scrollVelocity;
        var y = _findTopY(
          rtlEntries,
          startY: topPadding,
          maxBottom: maxRollBottom,
          height: itemHeight,
          collides: (prev) => rollingDanmakuCollides(
            previousStartTime: prev.startTime,
            previousEndTime: prev.endTime,
            previousLength: prev.length,
            previousVelocity: prev.velocity,
            startTime: item.startTime,
            velocity: velocity,
            horizontalGap: horizontalGap,
          ),
        );
        if (y == null && c.isSelf) {
          y = topPadding;
        }
        if (y == null) continue;
        rtlEntries.add(
          _ActiveLaneEntry(
            y: y,
            height: itemHeight,
            startTime: item.startTime,
            endTime: item.endTime,
            length: width,
            velocity: velocity,
          ),
        );
        laidOut.add(
          DanmakuLayoutItem(
            comment: c,
            mergeCount: item.mergeCount,
            displayText: item.displayText,
            startTimeSec: item.startTime,
            endTimeSec: item.endTime,
            y: y,
            width: width,
            height: itemHeight,
            fontSize: item.fontSize,
            velocity: velocity,
          ),
        );
      }
    }

    return laidOut;
  }

  static bool _yIntersects(double y1, double h1, double y2, double h2) {
    return y1 < y2 + h2 - 0.5 && y2 < y1 + h1 - 0.5;
  }

  static double? _findTopY(
    List<_ActiveLaneEntry> active, {
    required double startY,
    required double maxBottom,
    required double height,
    required bool Function(_ActiveLaneEntry entry) collides,
  }) {
    var y = startY;
    while (y + height <= maxBottom + 0.5) {
      double? nextY;
      for (final entry in active) {
        if (_yIntersects(y, height, entry.y, entry.height) && collides(entry)) {
          final below = entry.y + entry.height;
          nextY = nextY == null ? below : math.max(nextY, below);
        }
      }
      if (nextY == null) return y;
      if (nextY <= y) {
        y += height;
      } else {
        y = nextY;
      }
    }
    return null;
  }

  static double? _findBottomY(
    List<_ActiveLaneEntry> active, {
    required double bottomEdge,
    required double minTop,
    required double height,
  }) {
    var y = bottomEdge - height;
    while (y >= minTop - 0.5) {
      double? nextY;
      for (final entry in active) {
        if (_yIntersects(y, height, entry.y, entry.height)) {
          final above = entry.y - height;
          nextY = nextY == null ? above : math.min(nextY, above);
        }
      }
      if (nextY == null) return y;
      if (nextY >= y) {
        y -= height;
      } else {
        y = nextY;
      }
    }
    return null;
  }
}
