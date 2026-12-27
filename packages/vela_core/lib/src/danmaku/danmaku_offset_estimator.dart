import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'danmaku_cross_source_aligner.dart';
import 'danmaku_deduplicator.dart';
import 'danmaku_pipeline.dart';
import 'danmaku_text_converter.dart';

typedef _Anchor = ({String key, int time, int shift});

@immutable
final class OffsetEstimate {
  const OffsetEstimate._(this.offsetSeconds, this.confidence, this.reason);

  const OffsetEstimate._rejected(String reason) : this._(0, 0, reason);

  /// Add to target timestamps to put them on the reference timeline.
  final double offsetSeconds;

  /// Joint evidence score in [0, 1], not a calibrated probability.
  final double confidence;
  final String? reason;

  /// A trusted zero is distinguishable from a refusal to shift the source.
  bool get accepted => reason == null;
}

/// Estimates one global translation. A competing density peak, conflicting
/// reactions or insufficient evidence leaves the target timeline untouched.
abstract final class DanmakuOffsetEstimator {
  static const _density = DanmakuAlignmentConfig(
    bucketMs: 1000,
    maxLagMs: 120000,
    minConfidence: 0.45,
  );

  static OffsetEstimate estimate({
    required List<DanmakuComment> reference,
    required List<DanmakuComment> target,
  }) {
    if (target.isEmpty) {
      return const OffsetEstimate._rejected('insufficientSamples');
    }
    final peak = DanmakuCrossSourceAligner.align(
      sourceId: target.first.sourceId,
      referenceTimestampsMs: [
        for (final item in reference) item.timestamp.inMilliseconds,
      ],
      targetTimestampsMs: [
        for (final item in target) item.timestamp.inMilliseconds,
      ],
      config: _density,
    );
    if (!peak.autoApplied) {
      return OffsetEstimate._rejected(peak.reason!);
    }

    // Compare like reactions within one density bucket. Sorted one-to-one
    // matches prevent a single burst voting for many shifts.
    final left = _events(reference);
    final right = _events(target);
    final pairs = <_Anchor>[];
    var possible = 0;
    for (final entry in left.entries) {
      final other = right[entry.key];
      if (other == null) continue;
      final times = entry.value;
      possible += math.min(times.length, other.length);
      var i = 0;
      var j = 0;
      while (i < times.length && j < other.length) {
        final shift = times[i] - other[j];
        final residual = shift - peak.appliedOffsetMs;
        if (residual.abs() <= _density.bucketMs) {
          pairs.add((key: entry.key, time: times[i], shift: shift));
          i++;
          j++;
        } else if (residual < 0) {
          i++;
        } else {
          j++;
        }
      }
    }
    if (pairs.length < 4) {
      return const OffsetEstimate._rejected('insufficientAnchors');
    }

    // Use the median reaction lag for sub-second precision. Keep the raw
    // differences until after the range check so clipping cannot create a
    // spurious peak at either endpoint.
    final shifts = [for (final pair in pairs) pair.shift]..sort();
    final median = _middle(shifts, 0, shifts.length);
    final limit = _density.maxLagMs;
    // A small overshoot can be jitter when the middle half of the samples
    // straddles an endpoint. One stray in-range reaction is insufficient.
    final quartile = shifts.length ~/ 4;
    if (median.abs() > limit &&
        (median.abs() > limit + 150 ||
            shifts[quartile] > limit ||
            shifts[shifts.length - 1 - quartile] < -limit)) {
      return const OffsetEstimate._rejected('outOfRange');
    }
    final inliers = pairs
        .where((pair) => (pair.shift - median).abs() <= 500)
        .toList();
    if (!_hasSupport(inliers)) {
      return const OffsetEstimate._rejected('insufficientDiversity');
    }
    final agreement = inliers.length / possible;
    final confidence = math.sqrt(agreement * peak.confidence);
    if (agreement < 0.6 || confidence < 0.6) {
      return const OffsetEstimate._rejected('anchorDisagreement');
    }
    if (_hasSecondOffset(left, right, median)) {
      return const OffsetEstimate._rejected('conflictingOffsets');
    }
    return OffsetEstimate._(
      median.clamp(-limit, limit) / 1000,
      confidence,
      null,
    );
  }

  static bool _hasSupport(List<_Anchor> pairs) {
    if (pairs.length < 4 || pairs.every((p) => p.key == pairs.first.key)) {
      return false;
    }
    pairs.sort((a, b) => a.time.compareTo(b.time));
    var moments = 1;
    var previous = pairs.first.time;
    for (final pair in pairs.skip(1)) {
      if (pair.time - previous >= 3000) {
        if (++moments == 4) return true;
        previous = pair.time;
      }
    }
    return false;
  }

  // A mid-episode edit can leave a clear majority peak while the other
  // segment still requires a different clock. Only compare occurrence ranks
  // for keys with equal counts. Two staggered grids avoid splitting a tight
  // group across a whole-second boundary. This evidence can only veto a move.
  static bool _hasSecondOffset(
    Map<String, List<int>> left,
    Map<String, List<int>> right,
    int median,
  ) {
    final groups = <int, List<_Anchor>>{};
    for (final entry in left.entries) {
      final other = right[entry.key];
      if (other == null || other.length != entry.value.length) continue;
      for (final (index, time) in entry.value.indexed) {
        final shift = time - other[index];
        if ((shift - median).abs() <= 1000) continue;
        final anchor = (key: entry.key, time: time, shift: shift);
        final bin = (shift / 500).floor();
        (groups[bin] ??= []).add(anchor);
        (groups[bin - 1] ??= []).add(anchor);
      }
    }
    return groups.values.any(_hasSupport);
  }

  static const _reactions = {
    '笑声': ['哈哈', '笑死', '笑疯', '233', '草草'],
    '高能': ['高能', '核能', '燃爆', '炸裂', '燃起来'],
    '泪目': ['泪目', '哭了', '破防'],
    '反转': ['反转', '逆转'],
  };

  static String _key(String text) {
    final normalized = DanmakuDeduplicator.normalizeNear(
      DanmakuTextConverter.convert(text, DanmakuScriptMode.toSimplified),
    );
    for (final reaction in _reactions.entries) {
      if (reaction.value.any(normalized.contains)) return reaction.key;
    }
    // Retain shared phrases outside the vocabulary, e.g. character names.
    return normalized;
  }

  /// Collapse repeated reactions within two seconds to their median time.
  /// Each source gets one vote per keyword burst regardless of audience size.
  static Map<String, List<int>> _events(List<DanmakuComment> source) {
    final events = <String, List<int>>{};
    for (final item in source) {
      final key = _key(item.text);
      if (key.length < 2) continue;
      (events[key] ??= []).add(item.timestamp.inMilliseconds);
    }
    for (final times in events.values) {
      times.sort();
      var count = 0;
      for (var start = 0; start < times.length;) {
        var end = start + 1;
        while (end < times.length && times[end] - times[start] <= 2000) {
          end++;
        }
        times[count++] = _middle(times, start, end);
        start = end;
      }
      times.length = count;
    }
    return events;
  }

  static int _middle(List<int> sorted, int start, int end) =>
      (sorted[(start + end - 1) ~/ 2] + sorted[(start + end) ~/ 2]) ~/ 2;
}
