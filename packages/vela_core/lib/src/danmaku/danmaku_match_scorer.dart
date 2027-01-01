import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../json_fields.dart';
import '../media/media_display_info.dart';
import '../text/text_similarity.dart';
import 'danmaku_text_converter.dart';

@immutable
class DanmakuMatchScoreInput {
  const DanmakuMatchScoreInput({
    required this.queryTitle,
    required this.candidateTitle,
    this.queryAliases = const <String>[],
    this.queryEpisode,
    this.candidateEpisode,
    this.mediaDurationMs,
    this.candidateDurationMs,
    this.sourceReliability = 0.7,
    this.hasHashMatch = false,
  });

  final String queryTitle;
  final String candidateTitle;
  final List<String> queryAliases;
  final int? queryEpisode;
  final int? candidateEpisode;
  final int? mediaDurationMs;
  final int? candidateDurationMs;
  final double sourceReliability;
  final bool hasHashMatch;

  DanmakuMatchScoreInput copyWith({
    String? queryTitle,
    String? candidateTitle,
    List<String>? queryAliases,
    Object? queryEpisode = keepNullable,
    Object? candidateEpisode = keepNullable,
    Object? mediaDurationMs = keepNullable,
    Object? candidateDurationMs = keepNullable,
    double? sourceReliability,
    bool? hasHashMatch,
  }) => DanmakuMatchScoreInput(
    queryTitle: queryTitle ?? this.queryTitle,
    candidateTitle: candidateTitle ?? this.candidateTitle,
    queryAliases: queryAliases ?? this.queryAliases,
    queryEpisode: copyNullable(queryEpisode, this.queryEpisode),
    candidateEpisode: copyNullable(candidateEpisode, this.candidateEpisode),
    mediaDurationMs: copyNullable(mediaDurationMs, this.mediaDurationMs),
    candidateDurationMs: copyNullable(candidateDurationMs, this.candidateDurationMs),
    sourceReliability: sourceReliability ?? this.sourceReliability,
    hasHashMatch: hasHashMatch ?? this.hasHashMatch,
  );

  Map<String, Object?> toJson() => {
    'queryTitle': queryTitle,
    'candidateTitle': candidateTitle,
    if (queryAliases.isNotEmpty) 'queryAliases': queryAliases,
    'queryEpisode': queryEpisode,
    'candidateEpisode': candidateEpisode,
    'mediaDurationMs': mediaDurationMs,
    'candidateDurationMs': candidateDurationMs,
    'sourceReliability': sourceReliability,
    'hasHashMatch': hasHashMatch,
  };

  factory DanmakuMatchScoreInput.fromJson(Map<String, Object?> json) {
    final rawAliases = json['queryAliases'];
    final queryAliases = rawAliases is List
        ? List<String>.unmodifiable(
            rawAliases
                .whereType<String>()
                .map((s) => s.trim())
                .where((s) => s.isNotEmpty),
          )
        : const <String>[];
    return DanmakuMatchScoreInput(
      queryTitle: jsonString(json['queryTitle']) ?? '',
      candidateTitle: jsonString(json['candidateTitle']) ?? '',
      queryAliases: queryAliases,
      queryEpisode: _validEpisode(jsonInt(json['queryEpisode'])),
      candidateEpisode: _validEpisode(jsonInt(json['candidateEpisode'])),
      mediaDurationMs: _positiveDuration(jsonInt(json['mediaDurationMs'])),
      candidateDurationMs:
          _positiveDuration(jsonInt(json['candidateDurationMs'])),
      sourceReliability: jsonDouble(json['sourceReliability'], 0.0, 1.0) ?? 0.7,
      hasHashMatch: jsonBool(json['hasHashMatch']) ?? false,
    );
  }
}

@immutable
class DanmakuMatchScore {
  const DanmakuMatchScore({
    required this.totalScore,
    required this.titleScore,
    required this.episodeScore,
    required this.durationScore,
    required this.sourceScore,
    required this.isHighConfidence,
    required this.explanation,
  });

  final double totalScore;
  final double titleScore;
  final double episodeScore;
  final double durationScore;
  final double sourceScore;
  final bool isHighConfidence;
  final String explanation;

  DanmakuMatchScore copyWith({
    double? totalScore,
    double? titleScore,
    double? episodeScore,
    double? durationScore,
    double? sourceScore,
    bool? isHighConfidence,
    String? explanation,
  }) => DanmakuMatchScore(
    totalScore: totalScore ?? this.totalScore,
    titleScore: titleScore ?? this.titleScore,
    episodeScore: episodeScore ?? this.episodeScore,
    durationScore: durationScore ?? this.durationScore,
    sourceScore: sourceScore ?? this.sourceScore,
    isHighConfidence: isHighConfidence ?? this.isHighConfidence,
    explanation: explanation ?? this.explanation,
  );

  Map<String, Object?> toJson() => {
    'totalScore': totalScore,
    'titleScore': titleScore,
    'episodeScore': episodeScore,
    'durationScore': durationScore,
    'sourceScore': sourceScore,
    'isHighConfidence': isHighConfidence,
    'explanation': explanation,
  };

  factory DanmakuMatchScore.fromJson(Map<String, Object?> json) =>
      DanmakuMatchScore(
        totalScore: jsonDouble(json['totalScore'], 0.0, 1.0) ?? 0.0,
        titleScore: jsonDouble(json['titleScore'], 0.0, 1.0) ?? 0.0,
        episodeScore: jsonDouble(json['episodeScore'], 0.0, 1.0) ?? 0.0,
        durationScore: jsonDouble(json['durationScore'], 0.0, 1.0) ?? 0.0,
        sourceScore: jsonDouble(json['sourceScore'], 0.0, 1.0) ?? 0.0,
        isHighConfidence: jsonBool(json['isHighConfidence']) ?? false,
        explanation: jsonString(json['explanation']) ?? '',
      );
}

int? _validEpisode(int? episode) => episode != null && episode >= 0 ? episode : null;

int? _positiveDuration(int? duration) => duration != null && duration > 0 ? duration : null;

abstract final class DanmakuMatchScorer {
  static final _part = RegExp(
    r'\b(?:part|cour)\s*\.?\s*(\d+)\b|第\s*(\d+)\s*(?:部分|クール)',
    caseSensitive: false,
  );

  static int? partOf(String raw) {
    final match = _part.firstMatch(toHalfWidth(raw));
    return match == null ? null : int.tryParse(match[1] ?? match[2]!);
  }

  // Keep parts in the title comparison, but never read 第2部分 as season 2.
  // Limit bare sequels to a single trailing digit on a named work. Numeric
  // titles, years, version numbers and e.g. "Part 2" are not season hints.
  static final _bareSequel = RegExp(
    r'(?<!season)(?<!\bs)(?:(?<=[\u3400-\u9fff\u3040-\u30ff])|(?<=\p{L})\s+)([2-9])$',
    caseSensitive: false,
    unicode: true,
  );

  static final _finalSeason = RegExp(r'\b(?:the\s+)?final\s+season\b', caseSensitive: false);

  static String normalizeEditionTokens(String raw) {
    final title = toHalfWidth(raw).trim()
        .replaceAll(_finalSeason, '最终季')
        .replaceAllMapped(_part, (m) => ' Part${m[1] ?? m[2]}');
    return title.replaceFirstMapped(_bareSequel, (m) => ' S${m[1]}');
  }

  static const _highConfidence = 0.82;
  static final _season = RegExp(
    r'第\s*([0-9]{1,2}|[一二两三四五六七八九十]{1,3})\s*(?:季|期|部(?!分))'
    r'|(?:^|[^a-z0-9])(?:season\s*|s\s*)([0-9]{1,2}|[ivx]{1,6})(?![a-z0-9])'
    r'|(?:^|[^a-z0-9])(\d{1,2})(?:st|nd|rd|th)\s+season(?![a-z0-9])'
    r'|(?:^|[\s\p{Ps}\-])([ivx]{2,6})[\s\p{Pe}]*$',
    unicode: true,
  );
  static final _nonTitleCharacters = RegExp(r'[^\p{L}\p{M}\p{N}]+', unicode: true);
  static final _romanNumerals = RegExp('[Ⅰ-Ⅻⅰ-ⅻ]');
  static final _romanizedVowels = RegExp('[āīūēō\u0304]');
  static const _plainVowels = {
    'ā': 'a', 'ī': 'i', 'ū': 'u', 'ē': 'e', 'ō': 'o', '\u0304': '',
  };
  static const _romanSeasons = [
    '', 'i', 'ii', 'iii', 'iv', 'v', 'vi', 'vii', 'viii', 'ix', 'x',
    'xi', 'xii', 'xiii', 'xiv', 'xv', 'xvi', 'xvii', 'xviii', 'xix', 'xx',
  ];
  static const _chineseDigits = '〇一二三四五六七八九';

  /// Combines title (56%), episode (21%), duration (15%), source (8%) and
  /// a hash-match bonus (20%). Missing episode or duration evidence is neutral.
  /// Explicit season and episode conflicts prevent high-confidence matches.
  static DanmakuMatchScore score(DanmakuMatchScoreInput input) {
    final query = _normalizeTitle(input.queryTitle);
    final candidate = _normalizeTitle(input.candidateTitle);
    final split = MediaTitleSanitizer.splitMixedScriptTitle(input.queryTitle);

    var title = 0.0;
    var seasonConflict = false;
    var missingSeason = false;
    var evaluatedAny = false;

    void evaluateVariant(
      String rawTitle, {
      bool useQuerySeasonOnly = false,
      bool isShortLatinGuard = false,
    }) {
      final variant = _normalizeTitle(rawTitle);
      if (variant.title.isEmpty) return;
      final effectiveSeason = useQuerySeasonOnly
          ? query.season
          : (query.season ?? variant.season);
      final variantSeasonConflict =
          (query.season != null &&
              candidate.season != null &&
              query.season != candidate.season) ||
          (effectiveSeason != null &&
              candidate.season != null &&
              effectiveSeason != candidate.season);
      final variantMissingSeason =
          (effectiveSeason == null || candidate.season == null) &&
          (effectiveSeason ?? candidate.season ?? 1) > 1;

      var sim = _titleSimilarity(variant.title, candidate.title);
      if (isShortLatinGuard &&
          variant.title.length < 4 &&
          variant.title != candidate.title) {
        sim = math.min(sim, 0.45);
      }
      if (variantSeasonConflict) sim *= 0.55;
      if (variantMissingSeason) sim *= 0.9;

      if (!evaluatedAny || sim > title) {
        evaluatedAny = true;
        title = sim;
        seasonConflict = variantSeasonConflict;
        missingSeason = variantMissingSeason;
      }
    }

    evaluateVariant(input.queryTitle, useQuerySeasonOnly: true);
    if (split != null) {
      evaluateVariant(split.cjkSegment, useQuerySeasonOnly: true);
      evaluateVariant(split.spacedFullTitle, useQuerySeasonOnly: true);
      evaluateVariant(
        split.latinSegment,
        useQuerySeasonOnly: true,
        isShortLatinGuard: true,
      );
    }
    for (final alias in input.queryAliases) {
      final trimmed = alias.trim();
      if (trimmed.isEmpty) continue;
      evaluateVariant(trimmed);
    }

    final queryEpisode = _validEpisode(input.queryEpisode);
    final candidateEpisode = _validEpisode(input.candidateEpisode);
    final hasEpisodes = queryEpisode != null && candidateEpisode != null;
    final episodeConflict = hasEpisodes && queryEpisode != candidateEpisode;
    final episode = hasEpisodes ? (episodeConflict ? 0.0 : 1.0) : 0.5;

    final mediaDuration = _positiveDuration(input.mediaDurationMs);
    final candidateDuration = _positiveDuration(input.candidateDurationMs);
    final hasDurations = mediaDuration != null && candidateDuration != null;
    final duration = hasDurations
        ? (1.0 - (mediaDuration - candidateDuration).abs() /
            math.max(mediaDuration, candidateDuration) / 0.20).clamp(0.0, 1.0)
        : 0.5;
    final source = jsonDouble(input.sourceReliability, 0.0, 1.0) ?? 0.7;
    final hash = input.hasHashMatch ? 0.20 : 0.0;
    final part = partOf(input.queryTitle);
    final other = partOf(input.candidateTitle);
    final partConflict = part != null && other != null && part != other;
    final conflict = seasonConflict || episodeConflict || partConflict;
    final total = (title * 0.56 + episode * 0.21 + duration * 0.15 +
        source * 0.08 + hash).clamp(0.0, conflict ? 0.69 : 1.0);

    final seasonEvidence = seasonConflict ? 'conflict' :
        missingSeason ? 'missing' : 'compatible';
    final episodeEvidence = !hasEpisodes ? 'missing' :
        episodeConflict ? 'conflict' : 'exact';
    final durationEvidence = hasDurations ? duration.toStringAsFixed(3) : 'missing';
    return DanmakuMatchScore(
      totalScore: total,
      titleScore: title,
      episodeScore: episode,
      durationScore: duration,
      sourceScore: source,
      isHighConfidence: total >= _highConfidence,
      explanation: 'title=${title.toStringAsFixed(3)}, season=$seasonEvidence, '
          'part=${partConflict ? 'conflict' : 'compatible'}, episode=$episodeEvidence, duration=$durationEvidence, '
          'source=${source.toStringAsFixed(3)}, hashBonus=${hash.toStringAsFixed(2)}',
    );
  }

  static ({String title, int? season}) _normalizeTitle(String raw) {
    var title = DanmakuTextConverter.convert(
      normalizeEditionTokens(raw), DanmakuScriptMode.toSimplified,
    ).toLowerCase();
    title = title.replaceAllMapped(_romanNumerals, (match) {
      final number = (match[0]!.codeUnitAt(0) - 0x2160) % 16 + 1;
      return ' ${_romanSeasons[number]}';
    }).replaceAllMapped(_romanizedVowels, (match) => _plainVowels[match[0]]!);

    final match = _season.firstMatch(title);
    int? season;
    if (match != null) {
      season = MediaTitleSanitizer.extractSeasonHint(match[0]!) ??
          _parseSeason(match[1] ?? match[2] ?? match[3] ?? match[4]!);
      if (season != null) title = title.replaceRange(match.start, match.end, ' ');
    }
    return (title: title.replaceAll(_nonTitleCharacters, ''), season: season);
  }

  static int? _parseSeason(String token) {
    final number = int.tryParse(token);
    if (number != null) return number;
    final roman = _romanSeasons.indexOf(token);
    if (roman > 0) return roman;
    final chinese = token.replaceAll('两', '二');
    if (chinese.length == 1) {
      if (chinese == '十') return 10;
      final digit = _chineseDigits.indexOf(chinese);
      return digit > 0 ? digit : null;
    }
    final parts = chinese.split('十');
    if (parts.length != 2) return null;
    final tens = parts[0].isEmpty ? 1 : _chineseDigits.indexOf(parts[0]);
    final ones = parts[1].isEmpty ? 0 : _chineseDigits.indexOf(parts[1]);
    return tens > 0 && ones >= 0 ? tens * 10 + ones : null;
  }

  static double _titleSimilarity(String a, String b) {
    if (a.isEmpty || b.isEmpty) return 0.0;
    if (a == b) return 1.0;
    return bigramDice(textBigrams(a), a.length - 1, textBigrams(b), b.length - 1);
  }
}
