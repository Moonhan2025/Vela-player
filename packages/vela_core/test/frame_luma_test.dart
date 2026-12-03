import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('classifies black and white frames and ignores the fourth byte', () {
    final black = evaluateRgb0FrameLuma([0, 0, 0, 255], width: 1, height: 1);
    const expected = FrameLumaMetrics(meanLuma: 0.0, p95Luma: 0.0);
    expect(black, expected);
    expect(black.hashCode, expected.hashCode);
    expect(black!.isNearBlack, isTrue);

    final white = evaluateRgb0FrameLuma([255, 255, 255, 0], width: 1, height: 1)!;
    expect(white.meanLuma, closeTo(255, 0.0001));
    expect(white.p95Luma, closeTo(255, 0.0001));
    expect(white.isNearBlack, isFalse);
    expect(const FrameLumaMetrics(meanLuma: 14, p95Luma: 1).isNearBlack, isFalse);
    expect(const FrameLumaMetrics(meanLuma: 1, p95Luma: 28).isNearBlack, isFalse);
  });

  test('samples on pixel boundaries and clamps individual RGB values', () {
    final metrics = evaluateRgb0FrameLuma(
      [-9, 300, 0, 7, 255, 255, 255, 0, 0, 0, 255, 0],
      width: 3, height: 1, sampleStep: 2,
    )!;
    expect(metrics.meanLuma, closeTo(255 * (0.587 + 0.114) / 2, 0.0001));
    expect(metrics.p95Luma, closeTo(255 * 0.587, 0.0001));
  });

  test('uses the nearest-rank 95th percentile', () {
    final metrics = evaluateRgb0FrameLuma(
      [for (var i = 0; i < 19; i++) ...[0, 0, 0, 0], 255, 255, 255, 0],
      width: 20, height: 1, sampleStep: 1,
    )!;
    expect(metrics.meanLuma, closeTo(255 / 20, 0.0001));
    expect(metrics.p95Luma, 0);
  });

  test('rejects invalid dimensions, stride and short or long buffers', () {
    const pixel = [0, 0, 0, 0];
    expect(evaluateRgb0FrameLuma(pixel, width: 0, height: 1), isNull);
    expect(evaluateRgb0FrameLuma(pixel, width: 1, height: -1), isNull);
    expect(evaluateRgb0FrameLuma(pixel, width: 1, height: 1, sampleStep: 0), isNull);
    expect(evaluateRgb0FrameLuma(pixel, width: 2, height: 1), isNull);
    expect(evaluateRgb0FrameLuma([...pixel, 0], width: 1, height: 1), isNull);
  });

  test('oversized frame dimensions cannot wrap the required byte length', () {
    expect(evaluateRgb0FrameLuma([], width: 1 << 62, height: 1), isNull);
  });

  test('cover retries stay ordered, clipped and unique', () {
    List<Duration> seconds(List<int> values) =>
        values.map((value) => Duration(seconds: value)).toList();

    final positions = buildCoverCaptureSamplePositions(
      const Duration(seconds: 15), mediaDuration: const Duration(seconds: 20),
    );
    expect(positions, seconds([15, 20, 2, 5]));
    expect(() => positions.add(Duration.zero), throwsUnsupportedError);
    expect(buildCoverCaptureSamplePositions(const Duration(seconds: -5)), seconds([0, 10, 40]));
    expect(buildCoverCaptureSamplePositions(
      const Duration(seconds: 1), mediaDuration: const Duration(seconds: -1),
    ), [Duration.zero]);
    expect(buildCoverCaptureSamplePositions(Duration.zero, mediaDuration: Duration.zero), [
      Duration.zero,
    ]);
  });
}
