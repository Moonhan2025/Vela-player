import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'danmaku_deduplicator.dart';
import 'danmaku_pipeline.dart';

@immutable
class DanmakuBurstClusterConfig {
  const DanmakuBurstClusterConfig({
    this.enabled = true,
    this.windowMs = 4000,
    this.minClusterSize = 3,
    this.maxDisplayMultiplier = 999,
  });

  final bool enabled;
  final int windowMs;
  final int minClusterSize;
  final int maxDisplayMultiplier;

  DanmakuBurstClusterConfig copyWith({
    bool? enabled,
    int? windowMs,
    int? minClusterSize,
    int? maxDisplayMultiplier,
  }) => DanmakuBurstClusterConfig(
    enabled: enabled ?? this.enabled,
    windowMs: windowMs ?? this.windowMs,
    minClusterSize: minClusterSize ?? this.minClusterSize,
    maxDisplayMultiplier: maxDisplayMultiplier ?? this.maxDisplayMultiplier,
  );

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'windowMs': windowMs,
    'minClusterSize': minClusterSize,
    'maxDisplayMultiplier': maxDisplayMultiplier,
  };

  factory DanmakuBurstClusterConfig.fromJson(Map<String, Object?> json) {
    const defaults = DanmakuBurstClusterConfig();
    return DanmakuBurstClusterConfig(
      enabled: jsonBool(json['enabled']) ?? defaults.enabled,
      windowMs: jsonInt(json['windowMs'], minimum: 0) ?? defaults.windowMs,
      minClusterSize: jsonInt(json['minClusterSize'], minimum: 2) ??
          defaults.minClusterSize,
      maxDisplayMultiplier:
          jsonInt(json['maxDisplayMultiplier'], minimum: 1) ??
              defaults.maxDisplayMultiplier,
    );
  }
}

@immutable
class DanmakuBurstSourceEntry {
  const DanmakuBurstSourceEntry({
    required this.id,
    required this.text,
    required this.timestampMs,
  });

  final String id;
  final String text;
  final int timestampMs;

  DanmakuBurstSourceEntry copyWith({String? id, String? text, int? timestampMs}) =>
      DanmakuBurstSourceEntry(
        id: id ?? this.id,
        text: text ?? this.text,
        timestampMs: timestampMs ?? this.timestampMs,
      );

  Map<String, Object?> toJson() => {
    'id': id,
    'text': text,
    'timestampMs': timestampMs,
  };

  factory DanmakuBurstSourceEntry.fromJson(Map<String, Object?> json) =>
      DanmakuBurstSourceEntry(
        id: jsonString(json['id']) ?? '',
        text: jsonString(json['text']) ?? '',
        timestampMs: jsonInt(json['timestampMs']) ?? 0,
      );
}

@immutable
class DanmakuBurstItem {
  const DanmakuBurstItem({
    required this.displayText,
    required this.representativeTimestampMs,
    required this.repeatCount,
    required this.sourceItemIds,
  });

  final String displayText;
  final int representativeTimestampMs;
  final int repeatCount;

  /// IDs in timeline order. Pass an immutable list when constructing directly.
  final List<String> sourceItemIds;

  DanmakuBurstItem copyWith({
    String? displayText,
    int? representativeTimestampMs,
    int? repeatCount,
    List<String>? sourceItemIds,
  }) => DanmakuBurstItem(
    displayText: displayText ?? this.displayText,
    representativeTimestampMs:
        representativeTimestampMs ?? this.representativeTimestampMs,
    repeatCount: repeatCount ?? this.repeatCount,
    sourceItemIds: List<String>.unmodifiable(sourceItemIds ?? this.sourceItemIds),
  );

  Map<String, Object?> toJson() => {
    'displayText': displayText,
    'representativeTimestampMs': representativeTimestampMs,
    'repeatCount': repeatCount,
    'sourceItemIds': List<String>.of(sourceItemIds),
  };

  factory DanmakuBurstItem.fromJson(Map<String, Object?> json) => DanmakuBurstItem(
    displayText: jsonString(json['displayText']) ?? '',
    representativeTimestampMs: jsonInt(json['representativeTimestampMs']) ?? 0,
    repeatCount: jsonInt(json['repeatCount'], minimum: 1) ?? 1,
    sourceItemIds: jsonStrings(json['sourceItemIds']),
  );
}

abstract final class DanmakuBurstClusterer {
  static String normalizeForBurst(String rawText) {
    final normalized = DanmakuDeduplicator.normalizeNear(rawText);
    return normalized == '草草' ? '草' : normalized;
  }

  /// A burst spans at most [DanmakuBurstClusterConfig.windowMs], measured
  /// from its first comment. Below-threshold comments retain their own text.
  /// Results sort by timestamp, ID, then text. Disabled mode retains input order.
  static List<DanmakuBurstItem> cluster({
    required List<DanmakuBurstSourceEntry> items,
    DanmakuBurstClusterConfig config = const DanmakuBurstClusterConfig(),
  }) {
    if (!config.enabled) {
      return List<DanmakuBurstItem>.unmodifiable(items.map(_single));
    }

    final timeline = List<DanmakuBurstSourceEntry>.of(items)..sort((a, b) {
      final timeOrder = a.timestampMs.compareTo(b.timestampMs);
      if (timeOrder != 0) return timeOrder;
      final idOrder = a.id.compareTo(b.id);
      return idOrder == 0 ? a.text.compareTo(b.text) : idOrder;
    });
    final window = config.windowMs < 0 ? 0 : config.windowMs;
    final minimum = config.minClusterSize < 2 ? 2 : config.minClusterSize;
    final cap = config.maxDisplayMultiplier < 1 ? 1 : config.maxDisplayMultiplier;
    final output = List<DanmakuBurstItem?>.filled(timeline.length, null);

    void emit(List<int> group) {
      if (group.length < minimum) {
        for (final index in group) {
          output[index] = _single(timeline[index]);
        }
        return;
      }
      final index = group.first;
      final representative = timeline[index];
      final multiplier = group.length <= cap ? group.length : cap;
      output[index] = DanmakuBurstItem(
        displayText: '${representative.text} ×$multiplier',
        representativeTimestampMs: representative.timestampMs,
        repeatCount: group.length,
        sourceItemIds: List<String>.unmodifiable(
          group.map((index) => timeline[index].id),
        ),
      );
    }

    final groups = <String, List<int>>{};
    for (var i = 0; i < timeline.length; i++) {
      final item = timeline[i];
      final key = normalizeForBurst(item.text);
      if (key.isEmpty) {
        output[i] = _single(item);
        continue;
      }
      final group = groups[key];
      if (group == null) {
        groups[key] = [i];
      } else if (item.timestampMs - timeline[group.first].timestampMs > window) {
        emit(group);
        groups[key] = [i];
      } else {
        group.add(i);
      }
    }
    groups.values.forEach(emit);
    return List<DanmakuBurstItem>.unmodifiable(output.whereType<DanmakuBurstItem>());
  }

  static DanmakuBurstItem _single(DanmakuBurstSourceEntry entry) =>
      DanmakuBurstItem(
        displayText: entry.text,
        representativeTimestampMs: entry.timestampMs,
        repeatCount: 1,
        sourceItemIds: List<String>.unmodifiable([entry.id]),
      );
}

@immutable
final class DanmakuBurstPeak {
  /// Pass an immutable hotword list when constructing directly.
  const DanmakuBurstPeak({
    required this.bucketIndex,
    required this.startMs,
    required this.endMs,
    required this.peakTimestampMs,
    required this.normalizedIntensity,
    required this.hotwords,
  });

  final int bucketIndex;
  final int startMs;
  final int endMs;
  final int peakTimestampMs;
  final double normalizedIntensity;
  final List<String> hotwords;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuBurstPeak &&
          bucketIndex == other.bucketIndex &&
          startMs == other.startMs &&
          endMs == other.endMs &&
          peakTimestampMs == other.peakTimestampMs &&
          normalizedIntensity == other.normalizedIntensity &&
          hotwords.length == other.hotwords.length &&
          Iterable<int>.generate(hotwords.length).every(
            (index) => hotwords[index] == other.hotwords[index],
          );

  @override
  int get hashCode => Object.hash(
    bucketIndex, startMs, endMs, peakTimestampMs, normalizedIntensity,
    Object.hashAll(hotwords),
  );
}

abstract final class DanmakuBurstPeakExtractor {
  static final RegExp _displayMultiplier = RegExp(r' ×\d+$');

  static List<DanmakuBurstPeak> extractPeaks({
    required List<DanmakuDensityBucket> buckets,
    required List<DanmakuBurstItem> bursts,
    double minIntensity = 0.45,
    int maxHotwordsPerPeak = 3,
  }) {
    if (buckets.isEmpty || !minIntensity.isFinite) return const [];
    final sortedBuckets = buckets.toList()
      ..sort((a, b) => a.bucketIndex.compareTo(b.bucketIndex));
    final rankedBursts = bursts.where((burst) => burst.repeatCount > 1).toList()
      ..sort((a, b) {
        final count = b.repeatCount.compareTo(a.repeatCount);
        if (count != 0) return count;
        final time = a.representativeTimestampMs.compareTo(
          b.representativeTimestampMs,
        );
        return time != 0 ? time : a.displayText.compareTo(b.displayText);
      });
    final peaks = <DanmakuBurstPeak>[];
    DanmakuDensityBucket? first;
    DanmakuDensityBucket? last;
    DanmakuDensityBucket? strongest;

    void emitPeak() {
      final bucket = strongest;
      if (bucket == null) return;
      final start = first!.start.inMilliseconds;
      final end = last!.end.inMilliseconds;
      final hotwords = <String, String>{};
      for (final burst in rankedBursts) {
        if (hotwords.length >= maxHotwordsPerPeak) break;
        final time = burst.representativeTimestampMs;
        if (time >= start && time <= end) {
          final word = burst.displayText.replaceFirst(_displayMultiplier, '');
          hotwords.putIfAbsent(word, () => burst.displayText);
        }
      }
      peaks.add(DanmakuBurstPeak(
        bucketIndex: bucket.bucketIndex,
        startMs: start,
        endMs: end,
        peakTimestampMs: bucket.start.inMilliseconds +
            (bucket.end - bucket.start).inMilliseconds ~/ 2,
        normalizedIntensity: bucket.normalizedIntensity,
        hotwords: List<String>.unmodifiable(hotwords.values),
      ));
      first = last = strongest = null;
    }

    for (final bucket in sortedBuckets) {
      final intensity = bucket.normalizedIntensity;
      if (bucket.count <= 0 || !intensity.isFinite ||
          intensity < minIntensity) {
        emitPeak();
        continue;
      }
      if (last != null && bucket.bucketIndex != last!.bucketIndex + 1) emitPeak();
      first ??= bucket;
      last = bucket;
      if (strongest == null || intensity > strongest!.normalizedIntensity) {
        strongest = bucket;
      }
    }
    emitPeak();
    return List<DanmakuBurstPeak>.unmodifiable(peaks);
  }

  static DanmakuBurstPeak? findPeakNearFraction({
    required List<DanmakuBurstPeak> peaks,
    required Duration mediaDuration,
    required double fraction,
    double toleranceFraction = 0.03,
  }) {
    if (mediaDuration <= Duration.zero ||
        !fraction.isFinite || fraction < 0 || fraction > 1 ||
        !toleranceFraction.isFinite || toleranceFraction < 0) {
      return null;
    }
    // Compare at Duration precision so a fraction exactly on the edge qualifies.
    final durationUs = mediaDuration.inMicroseconds;
    final cursorUs = (fraction * durationUs).roundToDouble();
    var closestDistance = (toleranceFraction * durationUs).roundToDouble();
    DanmakuBurstPeak? closest;
    for (final peak in peaks) {
      final peakUs =
          peak.peakTimestampMs.toDouble() * Duration.microsecondsPerMillisecond;
      final distance = (peakUs - cursorUs).abs();
      if (distance > closestDistance) continue;
      if (distance == closestDistance && closest != null &&
          peak.peakTimestampMs >= closest.peakTimestampMs) {
        continue;
      }
      closest = peak;
      closestDistance = distance;
    }
    return closest;
  }

  static Duration? findNextPeakTimestamp({
    required List<DanmakuBurstPeak> peaks,
    required Duration currentPosition,
    Duration minJumpDelta = const Duration(seconds: 2),
  }) {
    final earliest = currentPosition + minJumpDelta;
    Duration? next;
    for (final peak in peaks) {
      final timestamp = Duration(milliseconds: peak.peakTimestampMs);
      if (timestamp > currentPosition && timestamp >= earliest &&
          (next == null || timestamp < next)) {
        next = timestamp;
      }
    }
    return next;
  }
}
