import 'dart:math' as math;

import 'danmaku_burst_clusterer.dart';
import 'danmaku_pipeline.dart';

/// Opening marks audience reactions only and must not trigger a skip.
enum HighlightKind { opening, iconic, laughter, unclassified }

final _markers = {
  HighlightKind.opening: RegExp(r'\bop\b|片头|片頭', caseSensitive: false),
  HighlightKind.iconic: RegExp(r'名场面|名場面|高能|封神'),
  HighlightKind.laughter: RegExp(r'哈{2,}|笑死|爆笑|233+'),
};

/// Uses equal-duration density buckets, including zero-count intervals.
/// Median + 3 scaled median absolute deviations resists isolated spikes.
/// Require at least four comments and a three-comment uplift even at MAD=0.
/// The core extractor handles contiguous peaks, ties and ranked hotwords.
List<({DanmakuBurstPeak peak, HighlightKind kind})> detectHighlightPeaks({
  required List<DanmakuDensityBucket> buckets,
  List<DanmakuBurstItem> bursts = const [],
}) {
  if (buckets.isEmpty) return const [];
  final counts = buckets.map((b) => b.count).toList()..sort();
  final middle = (counts.length - 1) ~/ 2;
  final baseline = counts[middle];
  final deviations = counts.map((n) => (n - baseline).abs()).toList()..sort();
  final threshold = math.max(
    4,
    baseline + math.max(3, (4.4478 * deviations[middle]).ceil()),
  );
  final peaks = DanmakuBurstPeakExtractor.extractPeaks(
    buckets: buckets.where((b) => b.count >= threshold).toList(),
    bursts: bursts,
    minIntensity: 0,
  );
  return List.unmodifiable(peaks.map((p) => (peak: p, kind: _classify(p))));
}

HighlightKind _classify(DanmakuBurstPeak peak) {
  for (final word in peak.hotwords) {
    for (final marker in _markers.entries) {
      if (marker.value.hasMatch(word)) return marker.key;
    }
  }
  return HighlightKind.unclassified;
}
