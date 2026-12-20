import 'package:vela_core/vela_core.dart';

import '../work_detail_view.dart';

/// Applies remote AniZip episode stills onto main-episode chapters.
///
/// Supports cross-season Bangumi cumulative episode numbers (e.g., 26–37)
/// mapped against AniZip's per-season relative episode numbers (1–12) by
/// falling back through `episodeNumber` -> `seasonEpisodeNumber` -> 1-based
/// main-episode index within each season.
List<WorkSeasonViewData> applyStreamEpisodeStills(
  List<WorkSeasonViewData> seasons,
  Map<int, String>? stills,
) {
  if (stills == null || stills.isEmpty) return seasons;
  var changed = false;
  final mappedSeasons = <WorkSeasonViewData>[];
  for (final season in seasons) {
    var seasonChanged = false;
    var mainEpisodeIndex = 0;
    final mappedChapters = <WorkChapterViewData>[];
    for (final chapter in season.chapters) {
      String? stillUrl;
      if (chapter.kind == WorkChapterKind.main) {
        mainEpisodeIndex++;
        final epNum = chapter.episodeNumber;
        final seasonEpNum = chapter.seasonEpisodeNumber;
        stillUrl =
            (epNum != null ? stills[epNum] : null) ??
            (seasonEpNum != null ? stills[seasonEpNum] : null) ??
            stills[mainEpisodeIndex];
      }
      if (stillUrl != null &&
          stillUrl.isNotEmpty &&
          (chapter.stillUrl == null || chapter.stillUrl!.isEmpty)) {
        seasonChanged = true;
        changed = true;
        mappedChapters.add(
          WorkChapterViewData(
            chapterKey: chapter.chapterKey,
            title: chapter.title,
            episodeNumber: chapter.episodeNumber,
            seasonEpisodeNumber: chapter.seasonEpisodeNumber,
            kind: chapter.kind,
            durationLabel: chapter.durationLabel,
            stillUrl: stillUrl,
            thumbnailFile: chapter.thumbnailFile,
            progress: chapter.progress,
            completed: chapter.completed,
            isCurrent: chapter.isCurrent,
            preferredSourceId: chapter.preferredSourceId,
            preferredRouteId: chapter.preferredRouteId,
            sources: chapter.sources,
          ),
        );
      } else {
        mappedChapters.add(chapter);
      }
    }
    mappedSeasons.add(
      seasonChanged
          ? WorkSeasonViewData(
              seasonKey: season.seasonKey,
              label: season.label,
              chapters: mappedChapters,
            )
          : season,
    );
  }
  return changed ? mappedSeasons : seasons;
}

int inferStreamSeason(
  BangumiSubjectCandidate subject,
  WorkDetailViewModel model, {
  WorkChapterViewData? chapter,
}) {
  if (chapter != null) {
    final seasonKey = model.seasonKeyOfChapter(chapter.chapterKey);
    if (seasonKey != null) {
      final season = model.seasonByKey(seasonKey);
      if (season != null) {
        final parsed = parseStreamSeasonText(
          '${season.label} ${season.seasonKey}',
        );
        if (parsed != null) return parsed;
      }
      if (model.seasons.length > 1) {
        final index = model.seasons.indexWhere(
          (item) => item.seasonKey == seasonKey,
        );
        if (index >= 0) return index + 1;
      }
    }
  }
  final corpus = <String>[
    subject.nameCn,
    subject.name,
    ...subject.aliases,
    model.title,
    if (model.originalTitle != null) model.originalTitle!,
  ].where((value) => value.trim().isNotEmpty).join(' ');
  final parsed = parseStreamSeasonText(corpus);
  if (parsed != null) return parsed;
  if (chapter != null &&
      chapter.seasonEpisodeNumber != null &&
      chapter.episodeNumber != null &&
      chapter.seasonEpisodeNumber! > 0 &&
      chapter.seasonEpisodeNumber != chapter.episodeNumber) {
    return 2;
  }
  return 1;
}

int? parseStreamSeasonText(String corpus) {
  if (corpus.trim().isEmpty) return null;
  final patterns = <RegExp>[
    RegExp(r'第\s*([0-9零〇一二两兩三四五六七八九十百]+)\s*[季期]'),
    RegExp(r'(?<![0-9])([0-9]{1,2})\s*期'),
    RegExp(r'\bS(?:eason)?\s*0*(\d{1,2})\b', caseSensitive: false),
    RegExp(r'\b(\d{1,2})(?:st|nd|rd|th)\s+Season\b', caseSensitive: false),
    RegExp(
      r'(?<![a-z0-9])part\s*[._-]?\s*([0-9]{1,2})(?![0-9])',
      caseSensitive: false,
    ),
  ];
  for (final pattern in patterns) {
    final match = pattern.firstMatch(corpus);
    if (match == null) continue;
    final parsed = _parseStreamSeasonToken(match.group(1) ?? '');
    if (parsed != null && parsed > 0) return parsed;
  }
  if (RegExp(
    r'(?:(?<![a-z])ii(?![a-z])|[Ⅱⅱ])',
    caseSensitive: false,
  ).hasMatch(corpus)) {
    return 2;
  }
  return null;
}

int? _parseStreamSeasonToken(String raw) {
  final token = raw.trim();
  if (token.isEmpty) return null;
  final direct = int.tryParse(token);
  if (direct != null) return direct;
  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  var total = 0;
  var current = 0;
  var seen = false;
  for (final rune in token.runes) {
    final char = String.fromCharCode(rune);
    final digit = digits[char];
    if (digit != null) {
      current = digit;
      seen = true;
      continue;
    }
    if (char == '十') {
      final tens = current == 0 ? 1 : current;
      total += tens * 10;
      current = 0;
      seen = true;
      continue;
    }
    if (char == '百') {
      final hundreds = current == 0 ? 1 : current;
      total += hundreds * 100;
      current = 0;
      seen = true;
      continue;
    }
    return null;
  }
  if (!seen) return null;
  return total + current;
}
