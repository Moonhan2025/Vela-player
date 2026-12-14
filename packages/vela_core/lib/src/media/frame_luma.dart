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

@immutable
final class FrameQualityAssessment {
  const FrameQualityAssessment({
    required this.luma,
    required this.lumaVariance,
    required this.saturatedRatio,
    required this.darkRatio,
    required this.highlightRatio,
  });

  final FrameLumaMetrics luma;
  final double lumaVariance;
  final double saturatedRatio;
  final double darkRatio;
  final double highlightRatio;

  // Mostly black, with almost all remaining pixels in white glyphs.
  bool get isLikelyTextWarning => darkRatio >= .75 && highlightRatio > 0 &&
      darkRatio + highlightRatio >= .93 && saturatedRatio < .03;

  bool get isSuitableForHero => !luma.isNearBlack && lumaVariance >= 64 &&
      !isLikelyTextWarning;
}

/// Samples packed RGBA (alpha ignored). A fixed histogram avoids sorting a
/// high-resolution frame. The p95 value is rounded to the nearest luma level.
FrameQualityAssessment? evaluateHeroFrameRgba(
  List<int> bytes, {
  required int width,
  required int height,
  int sampleStep = 4,
}) {
  final pixels = bytes.length ~/ 4;
  if (width <= 0 || height <= 0 || sampleStep <= 0 || bytes.length % 4 != 0 ||
      pixels % width != 0 || pixels ~/ width != height) {
    return null;
  }
  final histogram = List<int>.filled(256, 0);
  var count = 0;
  var saturated = 0;
  var dark = 0;
  var bright = 0;
  var sum = 0.0;
  var squares = 0.0;
  for (var i = 0; i < pixels; i += sampleStep) {
    final r = bytes[i * 4].clamp(0, 255);
    final g = bytes[i * 4 + 1].clamp(0, 255);
    final b = bytes[i * 4 + 2].clamp(0, 255);
    final y = .299 * r + .587 * g + .114 * b;
    histogram[y.round()]++;
    sum += y;
    squares += y * y;
    count++;
    if (y < 24) dark++;
    if (y >= 175) bright++;
    if ((r - g).abs() >= 32 || (r - b).abs() >= 32 || (g - b).abs() >= 32) {
      saturated++;
    }
  }
  var rank = (count * .95).ceil();
  var p95 = 0;
  while (rank > histogram[p95]) {
    rank -= histogram[p95++];
  }
  final mean = sum / count;
  return FrameQualityAssessment(
    luma: FrameLumaMetrics(meanLuma: mean, p95Luma: p95.toDouble()),
    lumaVariance: (squares / count - mean * mean).clamp(0.0, double.infinity),
    saturatedRatio: saturated / count,
    darkRatio: dark / count,
    highlightRatio: bright / count,
  );
}
