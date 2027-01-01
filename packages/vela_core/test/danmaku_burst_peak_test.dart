import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

DanmakuDensityBucket _bucket(int index, double intensity, {int count = 5}) =>
    DanmakuDensityBucket(
      bucketIndex: index,
      start: Duration(seconds: index),
      end: Duration(seconds: index + 1),
      count: count,
      normalizedIntensity: intensity,
    );

DanmakuBurstItem _burst(String text, int time, int count) => DanmakuBurstItem(
  displayText: text,
  representativeTimestampMs: time,
  repeatCount: count,
  sourceItemIds: const [],
);

void main() {
  test('groups consecutive busy buckets and ranks distinct hotwords in range', () {
    final peaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(0, 0.5), _bucket(1, 0.9), _bucket(2, 1.0, count: 0),
        _bucket(3, 0.8), _bucket(4, 0.2)],
      bursts: [
        _burst('first', 1800, 18),
        _burst('first', 1500, 10),
        _burst('second', 0, 12),
        _burst('boundary', 2000, 7),
        _burst('fourth', 20, 3),
        _burst('singleton', 5, 1),
        _burst('out of range', 2001, 30),
      ],
    );
    const expected = DanmakuBurstPeak(
      bucketIndex: 1, startMs: 0, endMs: 2000, peakTimestampMs: 1500,
      normalizedIntensity: 0.9, hotwords: ['first', 'second', 'boundary'],
    );
    expect(peaks, hasLength(2));
    expect(peaks.first, expected);
    expect(peaks.first.hashCode, expected.hashCode);
    expect(peaks.last.peakTimestampMs, 3500);
    expect(peaks.last.hotwords, isEmpty);
    expect(() => peaks.clear(), throwsUnsupportedError);
    expect(() => peaks.first.hotwords.clear(), throwsUnsupportedError);
  });

  test('supports unordered buckets, missing buckets and a zero hotword limit', () {
    final peaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(2, 1.0), _bucket(0, 1.0)],
      bursts: [_burst('repeat', 20, 5)],
      maxHotwordsPerPeak: 0,
    );
    expect(peaks.map((peak) => peak.bucketIndex), [0, 2]);
    expect(peaks.first.hotwords, isEmpty);
    expect(DanmakuBurstPeakExtractor.extractPeaks(buckets: [], bursts: []), isEmpty);
  });

  test('ignores nonfinite density instead of merging across invalid buckets', () {
    final peaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(0, 0.8), _bucket(1, double.nan), _bucket(2, 0.9),
        _bucket(3, double.infinity)],
      bursts: [],
    );
    expect(peaks.map((peak) => (peak.bucketIndex, peak.startMs, peak.endMs)),
        [(0, 0, 1000), (2, 2000, 3000)]);
  });

  test('keeps the strongest display text when a hotword repeats with another count', () {
    final peak = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(0, 0.8)],
      bursts: [_burst('前方高能 ×5', 300, 5), _burst('前方高能 ×18', 500, 18)],
    ).single;
    expect(peak.hotwords, ['前方高能 ×18']);
  });

  test('finds the closest peak within tolerance and checks duration and fractions', () {
    final peaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(0, 0.6), _bucket(9, 0.7)],
      bursts: [],
    );
    DanmakuBurstPeak? at(double fraction, {Duration duration = const Duration(seconds: 10)}) =>
        DanmakuBurstPeakExtractor.findPeakNearFraction(
          peaks: peaks, mediaDuration: duration, fraction: fraction,
          toleranceFraction: 0.05,
        );

    expect(at(0), peaks.first);
    expect(at(1), peaks.last);
    expect(at(0.5), isNull);
    expect(at(-0.1), isNull);
    expect(at(double.nan), isNull);
    expect(at(0, duration: Duration.zero), isNull);
    expect(DanmakuBurstPeakExtractor.findPeakNearFraction(
      peaks: [], mediaDuration: const Duration(seconds: 10), fraction: 0.5,
    ), isNull);
  });

  test('jumps to the earliest suitable future peak independent of list order', () {
    final peaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: [_bucket(0, 0.6), _bucket(2, 0.7), _bucket(5, 1.0)],
      bursts: [],
    ).reversed.toList();
    Duration? after(int ms) => DanmakuBurstPeakExtractor.findNextPeakTimestamp(
      peaks: peaks, currentPosition: Duration(milliseconds: ms),
    );
    expect(after(500), const Duration(milliseconds: 2500));
    expect(after(501), const Duration(milliseconds: 5500));
    expect(after(3501), isNull);
    expect(DanmakuBurstPeakExtractor.findNextPeakTimestamp(
      peaks: [], currentPosition: Duration.zero,
    ), isNull);
  });

  test('includes a peak exactly on the fractional tolerance boundary', () {
    const peak = DanmakuBurstPeak(
      bucketIndex: 0, startMs: 0, endMs: 304, peakTimestampMs: 152,
      normalizedIntensity: 1.0, hotwords: [],
    );
    expect(DanmakuBurstPeakExtractor.findPeakNearFraction(
      peaks: [peak],
      mediaDuration: const Duration(milliseconds: 1060),
      fraction: 99 / 1060,
      toleranceFraction: 0.05,
    ), peak);
  });
}
