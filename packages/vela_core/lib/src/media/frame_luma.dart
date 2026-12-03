import 'package:meta/meta.dart';

@immutable
final class FrameLumaMetrics {
  const FrameLumaMetrics({required this.meanLuma, required this.p95Luma});

  final double meanLuma;
  final double p95Luma;

  bool get isNearBlack => meanLuma < 14.0 && p95Luma < 28.0;

  @override
  bool operator ==(Object other) =>
      other is FrameLumaMetrics &&
      meanLuma == other.meanLuma &&
      p95Luma == other.p95Luma;

  @override
  int get hashCode => Object.hash(meanLuma, p95Luma);
}

/// Samples every [sampleStep]th pixel and reports BT.601 luma and nearest-rank p95.
FrameLumaMetrics? evaluateRgb0FrameLuma(
  List<int> bytes, {
  required int width,
  required int height,
  int sampleStep = 4,
}) {
  final pixelCount = bytes.length ~/ 4;
  // Validate by division so overflowing dimensions cannot match a short buffer.
  if (width <= 0 ||
      height <= 0 ||
      sampleStep <= 0 ||
      bytes.length % 4 != 0 ||
      pixelCount % width != 0 ||
      pixelCount ~/ width != height) {
    return null;
  }

  final samples = <double>[];
  var total = 0.0;
  for (var pixel = 0; pixel < pixelCount; pixel += sampleStep) {
    final offset = pixel * 4;
    final luma = 0.299 * bytes[offset].clamp(0, 255) +
        0.587 * bytes[offset + 1].clamp(0, 255) +
        0.114 * bytes[offset + 2].clamp(0, 255);
    samples.add(luma);
    total += luma;
  }
  samples.sort();
  return FrameLumaMetrics(
    meanLuma: total / samples.length,
    p95Luma: samples[(samples.length * 0.95).ceil() - 1],
  );
}

/// Returns the first cover capture position and ordered retry positions.
List<Duration> buildCoverCaptureSamplePositions(
  Duration initialPosition, {
  Duration? mediaDuration,
}) {
  if (mediaDuration != null && mediaDuration <= Duration.zero) {
    return const [Duration.zero];
  }
  final candidates = <Duration>[
    initialPosition,
    initialPosition + const Duration(seconds: 5),
    initialPosition + const Duration(seconds: 15),
    initialPosition + const Duration(seconds: 45),
    if (mediaDuration != null) ...[mediaDuration * 0.10, mediaDuration * 0.25],
  ];
  return List<Duration>.unmodifiable({
    for (final candidate in candidates)
      if (candidate < Duration.zero)
        Duration.zero
      else if (mediaDuration != null && candidate > mediaDuration)
        mediaDuration
      else
        candidate,
  });
}
