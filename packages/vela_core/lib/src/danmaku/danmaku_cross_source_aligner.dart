import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../json_fields.dart';

@immutable
class DanmakuAlignmentConfig {
  const DanmakuAlignmentConfig({
    this.bucketMs = 2000,
    this.maxLagMs = 30000,
    this.minConfidence = 0.65,
    this.minSourceCount = 20,
  });

  final int bucketMs;
  final int maxLagMs;
  final double minConfidence;
  final int minSourceCount;

  DanmakuAlignmentConfig copyWith({
    int? bucketMs,
    int? maxLagMs,
    double? minConfidence,
    int? minSourceCount,
  }) => DanmakuAlignmentConfig(
    bucketMs: bucketMs ?? this.bucketMs,
    maxLagMs: maxLagMs ?? this.maxLagMs,
    minConfidence: minConfidence ?? this.minConfidence,
    minSourceCount: minSourceCount ?? this.minSourceCount,
  );

  Map<String, Object?> toJson() => {
    'bucketMs': bucketMs,
    'maxLagMs': maxLagMs,
    'minConfidence': minConfidence,
    'minSourceCount': minSourceCount,
  };

  factory DanmakuAlignmentConfig.fromJson(Map<String, Object?> json) {
    const defaults = DanmakuAlignmentConfig();
    return DanmakuAlignmentConfig(
      bucketMs: jsonInt(json['bucketMs'], minimum: 1) ?? defaults.bucketMs,
      maxLagMs: jsonInt(json['maxLagMs'], minimum: 0) ?? defaults.maxLagMs,
      minConfidence: jsonDouble(json['minConfidence'], 0.0, 1.0) ??
          defaults.minConfidence,
      minSourceCount: jsonInt(json['minSourceCount'], minimum: 1) ??
          defaults.minSourceCount,
    );
  }
}

@immutable
class DanmakuAlignmentResult {
  const DanmakuAlignmentResult({
    required this.sourceId,
    required this.suggestedOffsetMs,
    required this.appliedOffsetMs,
    required this.confidence,
    required this.autoApplied,
    required this.manualOverride,
    this.reason,
  });

  final String sourceId;
  final int suggestedOffsetMs;
  final int appliedOffsetMs;
  final double confidence;
  final bool autoApplied;
  final bool manualOverride;
  final String? reason;

  DanmakuAlignmentResult copyWith({
    String? sourceId,
    int? suggestedOffsetMs,
    int? appliedOffsetMs,
    double? confidence,
    bool? autoApplied,
    bool? manualOverride,
    Object? reason = keepNullable,
  }) => DanmakuAlignmentResult(
    sourceId: sourceId ?? this.sourceId,
    suggestedOffsetMs: suggestedOffsetMs ?? this.suggestedOffsetMs,
    appliedOffsetMs: appliedOffsetMs ?? this.appliedOffsetMs,
    confidence: confidence ?? this.confidence,
    autoApplied: autoApplied ?? this.autoApplied,
    manualOverride: manualOverride ?? this.manualOverride,
    reason: copyNullable(reason, this.reason),
  );

  Map<String, Object?> toJson() => {
    'sourceId': sourceId,
    'suggestedOffsetMs': suggestedOffsetMs,
    'appliedOffsetMs': appliedOffsetMs,
    'confidence': confidence,
    'autoApplied': autoApplied,
    'manualOverride': manualOverride,
    'reason': reason,
  };

  factory DanmakuAlignmentResult.fromJson(Map<String, Object?> json) =>
      DanmakuAlignmentResult(
        sourceId: jsonString(json['sourceId']) ?? '',
        suggestedOffsetMs: jsonInt(json['suggestedOffsetMs']) ?? 0,
        appliedOffsetMs: jsonInt(json['appliedOffsetMs']) ?? 0,
        confidence: jsonDouble(json['confidence'], 0.0, 1.0) ?? 0.0,
        autoApplied: jsonBool(json['autoApplied']) ?? false,
        manualOverride: jsonBool(json['manualOverride']) ?? false,
        reason: jsonString(json['reason']),
      );
}

abstract final class DanmakuCrossSourceAligner {
  static const _peakMargin = 0.05;
  static const _scoreEpsilon = 1e-9;

  /// Finds an offset to **add** to each target timestamp. Manual offsets take
  /// precedence even when the automatic estimate is unavailable.
  static DanmakuAlignmentResult align({
    required String sourceId,
    required List<int> referenceTimestampsMs,
    required List<int> targetTimestampsMs,
    int? manualOffsetMs,
    DanmakuAlignmentConfig config = const DanmakuAlignmentConfig(),
  }) {
    DanmakuAlignmentResult result({
      int offset = 0,
      double confidence = 0.0,
      String? reason,
    }) => DanmakuAlignmentResult(
      sourceId: sourceId,
      suggestedOffsetMs: offset,
      appliedOffsetMs: manualOffsetMs ?? (reason == null ? offset : 0),
      confidence: confidence,
      autoApplied: manualOffsetMs == null && reason == null,
      manualOverride: manualOffsetMs != null,
      reason: manualOffsetMs != null ? 'manualOverride' : reason,
    );

    if (config.bucketMs < 1 || config.maxLagMs < 0 ||
        config.minSourceCount < 1 || !config.minConfidence.isFinite ||
        config.minConfidence < 0 || config.minConfidence > 1) {
      return result(reason: 'invalidConfig');
    }
    if (referenceTimestampsMs.length < config.minSourceCount ||
        targetTimestampsMs.length < config.minSourceCount) {
      return result(reason: 'insufficientSamples');
    }

    var width = config.bucketMs;
    final maxLag = config.maxLagMs;
    final reference = _DensityWaveform(referenceTimestampsMs, width);
    final target = _DensityWaveform(targetTimestampsMs, width);
    if (!reference.hasVariation || !target.hasVariation) {
      return result(reason: 'noDensityVariation');
    }

    // Scan shifts on the coarse grid. Off-grid endpoints are also candidates.
    // Skip shifts whose occupied ranges cannot overlap at all.
    final limits = maxLag ~/ width;
    final first = math.max(-limits, reference.first - target.last);
    final last = math.min(limits, reference.last - target.first);
    final scores = <int, double>{};
    final gridSize = last.toDouble() - first + 1;
    final pairs = reference.counts.length.toDouble() * target.counts.length;
    if (gridSize <= pairs) {
      for (var lag = first; lag <= last; lag++) {
        scores[lag * width] = reference.correlation(target, lag);
        if (lag == last) break;
      }
    } else {
      // On a sparse timeline with a wide search range, visit only lags that
      // can align occupied buckets. All other lags score zero.
      for (final referenceBucket in reference.counts.keys) {
        for (final targetBucket in target.counts.keys) {
          final lag = referenceBucket - targetBucket;
          if (lag < first || lag > last) continue;
          scores.putIfAbsent(lag * width, () => reference.correlation(target, lag));
        }
      }
    }
    if (maxLag % width != 0) {
      for (final offset in [-maxLag, maxLag]) {
        scores[offset] = reference.correlation(
          _DensityWaveform(targetTimestampsMs, width, offset: offset),
          0,
        );
      }
    }
    var peak = _bestPeak(scores, center: 0);
    if (peak.value == 0 || peak.value < config.minConfidence) {
      return result(
        offset: peak.key,
        confidence: peak.value,
        reason: 'lowConfidence',
      );
    }
    if (scores.entries.any((entry) =>
        (entry.key - peak.key).abs() > width &&
        entry.value >= peak.value - _peakMargin)) {
      return result(
        offset: peak.key,
        confidence: peak.value,
        reason: 'ambiguousPeak',
      );
    }

    // If both ends of the timeline move by the same amount, that shift is
    // a useful sub-bucket candidate. Verify it against the entire waveform
    // at 1 ms resolution before preferring it to the coarse peak.
    final exactShift = referenceTimestampsMs.reduce(math.min) -
        targetTimestampsMs.reduce(math.min);
    if (exactShift != peak.key && exactShift.abs() <= maxLag &&
        exactShift == referenceTimestampsMs.reduce(math.max) -
            targetTimestampsMs.reduce(math.max)) {
      final exactScore = _DensityWaveform(referenceTimestampsMs, 1).correlation(
        _DensityWaveform(targetTimestampsMs, 1),
        exactShift,
      );
      if (exactScore >= 1 - _scoreEpsilon) {
        return result(offset: exactShift, confidence: exactScore);
      }
    }

    // Refine within the winning coarse bucket only while finer density data
    // supports it. Preserve the coarse result for time-jittered sources.
    while (width > 1 && maxLag > 0) {
      final radius = width;
      width = math.max(1, width ~/ 4);
      final finerReference = _DensityWaveform(referenceTimestampsMs, width);
      final center = peak.key;
      final from = math.max(-maxLag, center - radius);
      final to = math.min(maxLag, center + radius);
      final offsets = <int>{from, to, center};
      for (var offset = center - width; offset > from; offset -= width) {
        offsets.add(offset);
      }
      for (var offset = center + width; offset < to; offset += width) {
        offsets.add(offset);
      }
      final refined = _bestPeak({
        for (final offset in offsets)
          offset: finerReference.correlation(
            _DensityWaveform(targetTimestampsMs, width, offset: offset),
            0,
          ),
      }, center: center);
      if (refined.value + _scoreEpsilon < peak.value) break;
      peak = refined;
    }
    return result(offset: peak.key, confidence: peak.value);
  }

  static MapEntry<int, double> _bestPeak(
    Map<int, double> scores, {
    required int center,
  }) {
    var best = MapEntry(center, 0.0);
    for (final entry in scores.entries) {
      final distance = (entry.key - center).abs();
      final bestDistance = (best.key - center).abs();
      if (entry.value > best.value + _scoreEpsilon ||
          ((entry.value - best.value).abs() <= _scoreEpsilon &&
              (distance < bestDistance ||
                  (distance == bestDistance && entry.key < best.key)))) {
        best = entry;
      }
    }
    return best;
  }
}

// Sparse counts avoid allocating a dense array across a long media timeline.
class _DensityWaveform {
  _DensityWaveform(List<int> timestamps, int width, {int offset = 0})
    : total = timestamps.length {
    for (final timestamp in timestamps) {
      final shifted = timestamp + offset;
      final bucket = (shifted ~/ width) -
          (shifted < 0 && shifted % width != 0 ? 1 : 0);
      counts.update(bucket, (count) => count + 1, ifAbsent: () => 1);
      first = math.min(first, bucket);
      last = math.max(last, bucket);
    }
    for (final count in counts.values) {
      sumSquares += count.toDouble() * count;
    }
  }

  final int total;
  final counts = <int, int>{};
  int first = 0x7fffffffffffffff;
  int last = -0x8000000000000000;
  double sumSquares = 0.0;

  bool get hasVariation => counts.length >= 2 &&
      sumSquares > total.toDouble() * total / (last.toDouble() - first + 1);

  double correlation(_DensityWaveform target, int lag) {
    // Zero-pad both waveforms over the union so extreme lags cannot win by
    // leaving a tiny overlap. Center by each mean to remove baseline chatter.
    final span = math.max(last, target.last + lag).toDouble() -
        math.min(first, target.first + lag) + 1;
    final referenceVariance = sumSquares - total.toDouble() * total / span;
    final targetVariance =
        target.sumSquares - target.total.toDouble() * target.total / span;
    if (referenceVariance <= 0 || targetVariance <= 0) return 0.0;

    var overlap = 0;
    var dot = 0.0;
    for (final entry in target.counts.entries) {
      final referenceCount = counts[entry.key + lag];
      if (referenceCount == null) continue;
      dot += referenceCount.toDouble() * entry.value;
      overlap++;
    }
    if (overlap < 2) return 0.0;
    final covariance = dot - total.toDouble() * target.total / span;
    return (covariance / math.sqrt(referenceVariance * targetVariance))
        .clamp(0.0, 1.0);
  }
}
