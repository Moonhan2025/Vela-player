import 'package:meta/meta.dart';

import '../danmaku/danmaku_pipeline.dart';
import '../json_fields.dart';
import '../playback/subtitle_presentation.dart';

/// Sparse overrides keyed by canonical series ID in the repository.
/// Null fields inherit the corresponding global preference.
@immutable
final class SeriesPreference {
  const SeriesPreference({
    this.audioLanguage,
    this.subtitleLanguage,
    this.subtitleDelayMs,
    this.subtitleScale,
    this.danmakuEnabled,
    this.danmakuFilter,
    this.slotRef,
  });

  final String? audioLanguage;
  final String? subtitleLanguage;
  final int? subtitleDelayMs;
  final double? subtitleScale;
  final bool? danmakuEnabled;
  final DanmakuFilterConfig? danmakuFilter;

  /// Opaque ID, including custom IDs. Legacy built-ins use decimal strings.
  final String? slotRef;

  Map<String, Object?> toJson() => {
    'audioLanguage': ?audioLanguage,
    'subtitleLanguage': ?subtitleLanguage,
    'subtitleDelayMs': ?subtitleDelayMs,
    'subtitleScale': ?subtitleScale,
    'danmakuEnabled': ?danmakuEnabled,
    'danmakuFilter': ?danmakuFilter?.toJson(),
    'slotRef': ?slotRef,
  };

  factory SeriesPreference.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return const SeriesPreference();
    String? text(Object? value) {
      final trimmed = jsonString(value)?.trim();
      return trimmed == null || trimmed.isEmpty ? null : trimmed;
    }

    final slot = raw['slotRef'] ?? raw['lastSlot'];
    final filter = raw['danmakuFilter'];
    return SeriesPreference(
      audioLanguage: text(raw['audioLanguage']),
      subtitleLanguage: text(raw['subtitleLanguage']),
      subtitleDelayMs: jsonInt(raw['subtitleDelayMs']),
      subtitleScale: jsonDouble(
        raw['subtitleScale'],
        SubtitlePresentationConfig.minScale,
        SubtitlePresentationConfig.maxScale,
      ),
      danmakuEnabled: jsonBool(raw['danmakuEnabled']),
      danmakuFilter: filter is Map<String, Object?>
          ? DanmakuFilterConfig.fromJson(filter)
          : null,
      slotRef: slot is int && slot >= 0 ? slot.toString() : text(slot),
    );
  }
}
