import 'dart:math';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

List<DanmakuDensityBucket> _buckets(List<int> counts) {
  final top = counts.fold(1, max);
  return List.generate(
    counts.length,
    (i) => DanmakuDensityBucket(
      bucketIndex: i,
      start: Duration(seconds: i),
      end: Duration(seconds: i + 1),
      count: counts[i],
      normalizedIntensity: counts[i] / top,
    ),
  );
}

DanmakuBurstItem _burst(int second, String text) => DanmakuBurstItem(
  displayText: text,
  representativeTimestampMs: second * 1000 + 500,
  repeatCount: 4,
  sourceItemIds: const ['a', 'b', 'c', 'd'],
);

void main() {
  test('empty, flat, low-support and noisy baselines have no peaks', () {
    for (final counts in <List<int>>[
      [],
      [0],
      [12, 12, 12, 12],
      [0, 1, 0, 3, 0, 0],
      [9, 11, 10, 9, 14, 10, 11],
    ]) {
      expect(
        detectHighlightPeaks(buckets: _buckets(counts)),
        isEmpty,
        reason: '$counts',
      );
    }
  });

  test('adjacent plateau uses first maximum and ends at the valley', () {
    final peaks = detectHighlightPeaks(
      buckets: _buckets([1, 1, 8, 10, 10, 1, 9, 1, 1]).reversed.toList(),
    );
    expect(peaks.map((p) => p.peak.bucketIndex), [3, 6]);
    final first = peaks.first;
    expect(first.peak.startMs, 2000);
    expect(first.peak.endMs, 5000);
    expect(first.peak.peakTimestampMs, 3500);
    expect(first.kind, HighlightKind.unclassified);
    expect(peaks.clear, throwsUnsupportedError);
  });

  test('sparse timeline retains supported peaks at both edges', () {
    final peaks = detectHighlightPeaks(buckets: _buckets([4, 0, 0, 0, 0, 100]));
    expect(peaks.map((p) => p.peak.bucketIndex), [0, 5]);
    expect(peaks.first.peak.normalizedIntensity, closeTo(0.04, 1e-9));
  });

  test('same count is a peak only relative to its baseline', () {
    expect(
      detectHighlightPeaks(buckets: _buckets([4, 4, 12, 4, 4])),
      hasLength(1),
    );
    expect(
      detectHighlightPeaks(buckets: _buckets([11, 11, 12, 11, 11])),
      isEmpty,
    );
  });

  test('ranked core hotwords distinguish OP, iconic and laughter markers', () {
    final peaks = detectHighlightPeaks(
      buckets: _buckets([1, 12, 1, 8, 1, 13, 1]),
      bursts: [_burst(1, 'op ×4'), _burst(3, '名场面'), _burst(5, '哈哈哈')],
    );
    expect(peaks.map((p) => p.kind), [
      HighlightKind.opening,
      HighlightKind.iconic,
      HighlightKind.laughter,
    ]);
  });

  test('even samples use lower median for counts and deviations', () {
    final peaks = detectHighlightPeaks(buckets: _buckets([0, 0, 4, 5]));
    expect(peaks.single.peak.startMs, 2000);
    expect(peaks.single.peak.bucketIndex, 3);
  });

  test('MAD of one requires a five-comment uplift', () {
    final peaks = detectHighlightPeaks(
      buckets: _buckets([9, 10, 14, 9, 10, 15, 11]),
    );
    expect(peaks.single.peak.bucketIndex, 5);
  });

  test('embedded OP does not imply opening', () {
    final peaks = detectHighlightPeaks(
      buckets: _buckets([0, 4, 0, 5, 0]),
      bursts: [_burst(1, 'STOP'), _burst(3, '片頭')],
    );
    expect(peaks.map((p) => p.kind), [
      HighlightKind.unclassified,
      HighlightKind.opening,
    ]);
  });
}
