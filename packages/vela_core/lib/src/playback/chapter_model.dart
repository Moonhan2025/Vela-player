import 'dart:convert';

import 'package:meta/meta.dart';

enum ChapterSegmentKind {
  regular,
  opening,
  ending;

  String get skipButtonLabel => switch (this) {
    regular => '',
    opening => '跳过片头',
    ending => '跳过片尾',
  };
}

@immutable
final class MediaChapter {
  const MediaChapter({
    required this.index,
    required this.title,
    required this.start,
    this.end,
    this.kind = ChapterSegmentKind.regular,
  });

  /// Index in the original mpv chapter list, even after sorting.
  final int index;
  final String title;
  final Duration start;
  final Duration? end;
  final ChapterSegmentKind kind;

  @override
  bool operator ==(Object other) =>
      other is MediaChapter &&
      index == other.index &&
      title == other.title &&
      start == other.start &&
      end == other.end &&
      kind == other.kind;

  @override
  int get hashCode => Object.hash(index, title, start, end, kind);
}

@immutable
final class ChapterSkipSuggestion {
  const ChapterSkipSuggestion({
    required this.chapter,
    required this.targetPosition,
  });

  final MediaChapter chapter;
  final Duration targetPosition;

  String get label => chapter.kind.skipButtonLabel;
}

const _maximumSkipDuration = Duration(seconds: 240);
final _nonSkippableTitle = RegExp(
  r'^\s*open\s*$|\b(?:episodes?|preview|next|part[\s-]*[ab])\b|予告|预告|預告',
  caseSensitive: false,
);
final _openingTitle = RegExp(
  r'\b(?:op\d*|opening|intro)\b|片[头頭]|オープニング',
  caseSensitive: false,
);
final _endingTitle = RegExp(
  r'\b(?:ed\d*|ending|outro|credits)\b|片尾|エンディング',
  caseSensitive: false,
);

ChapterSegmentKind classifyChapterSegment({
  required String title,
  required Duration start,
  Duration? end,
  Duration? mediaDuration,
}) {
  final boundary = end ?? mediaDuration;
  if (start.isNegative || boundary == null || boundary <= start) {
    return ChapterSegmentKind.regular;
  }
  if (boundary - start > _maximumSkipDuration) {
    return ChapterSegmentKind.regular;
  }

  final normalized = title.replaceAll('_', ' ');
  if (_nonSkippableTitle.hasMatch(normalized)) return ChapterSegmentKind.regular;
  if (_endingTitle.hasMatch(normalized)) return ChapterSegmentKind.ending;
  if (end != null && _openingTitle.hasMatch(normalized)) {
    return ChapterSegmentKind.opening;
  }
  return ChapterSegmentKind.regular;
}

List<MediaChapter> parseMpvChapterList(
  String? rawJson, {
  Duration? mediaDuration,
}) {
  if (rawJson == null) return const <MediaChapter>[];
  final Object? decoded;
  try {
    decoded = jsonDecode(rawJson);
  } on FormatException {
    return const <MediaChapter>[];
  }
  if (decoded is! List<Object?>) return const <MediaChapter>[];

  final parsed = <MediaChapter>[];
  for (var index = 0; index < decoded.length; index++) {
    final entry = decoded[index];
    if (entry is! Map<Object?, Object?>) continue;
    final start = _readMpvTime(entry['time']);
    if (start == null) continue;
    final title = entry['title'];
    parsed.add(MediaChapter(
      index: index,
      title: title is String ? title.trim() : '',
      start: start,
      end: _readMpvTime(entry['end']),
    ));
  }
  parsed.sort((a, b) {
    final timeOrder = a.start.compareTo(b.start);
    return timeOrder == 0 ? a.index.compareTo(b.index) : timeOrder;
  });

  final mediaEnd = mediaDuration != null && mediaDuration > Duration.zero
      ? mediaDuration
      : null;
  final chapters = <MediaChapter>[];
  for (var index = 0; index < parsed.length; index++) {
    final chapter = parsed[index];
    final nextStart =
        index + 1 < parsed.length ? parsed[index + 1].start : null;
    final explicitEnd = chapter.end;
    var end = nextStart;
    if (explicitEnd != null &&
        explicitEnd > chapter.start &&
        (nextStart == null || explicitEnd < nextStart)) {
      end = explicitEnd;
    }
    if (end != null && mediaEnd != null && end > mediaEnd) end = mediaEnd;
    chapters.add(MediaChapter(
      index: chapter.index,
      title: chapter.title,
      start: chapter.start,
      end: end ?? mediaEnd,
      // A media-end fallback alone can identify an ED, since a title like
      // "Opening" on the only chapter could otherwise skip the whole file.
      kind: classifyChapterSegment(
        title: chapter.title,
        start: chapter.start,
        end: end,
        mediaDuration: mediaEnd,
      ),
    ));
  }
  return List<MediaChapter>.unmodifiable(chapters);
}

Duration? _readMpvTime(Object? raw) {
  if (raw is! num || !raw.isFinite || raw < 0) return null;
  final microseconds = raw.toDouble() * Duration.microsecondsPerSecond;
  // Duration uses signed 64-bit microseconds. Reject values that would
  // saturate on rounding, including positive infinity from multiplication.
  if (microseconds >= 9223372036854775808.0) return null;
  return Duration(microseconds: microseconds.round());
}

/// Finds the chapter active on the half-open interval [start, end).
MediaChapter? findActiveChapter(
  List<MediaChapter> chapters,
  Duration position,
) {
  MediaChapter? latest;
  for (final chapter in chapters) {
    if (chapter.start > position) continue;
    if (latest == null || chapter.start >= latest.start) latest = chapter;
  }
  final end = latest?.end;
  return end != null && position >= end ? null : latest;
}

ChapterSkipSuggestion? findActiveSkipSuggestion({
  required List<MediaChapter> chapters,
  required Duration position,
  Duration? mediaDuration,
  Set<int> dismissedChapterIndices = const <int>{},
}) {
  final chapter = findActiveChapter(chapters, position);
  if (chapter == null ||
      chapter.kind == ChapterSegmentKind.regular ||
      dismissedChapterIndices.contains(chapter.index)) {
    return null;
  }
  final target = chapter.end ?? mediaDuration;
  if (target == null || target <= position) return null;
  return ChapterSkipSuggestion(chapter: chapter, targetPosition: target);
}
