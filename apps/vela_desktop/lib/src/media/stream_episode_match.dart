import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../app/stream_discovery/episode_tokens.dart' as tokens;
import '../app/stream_discovery/episode_tokens.dart' show StreamEpisodeKind, StreamSegmentPart;

export '../app/stream_discovery/episode_tokens.dart'
    show StreamEpisodeKind, StreamSegmentPart, extractExplicitStreamSeasonNumbers;

enum StreamMatchTier { exactAllowed, ambiguousConfirm, rejected }

enum StreamMatchReason {
  exactMatch,
  seasonUnconfirmed,
  kindUnconfirmed,
  seasonConflict,
  kindConflict,
  titleContainsOnly,
  titleMismatch,
  seasonMismatch,
  kindMismatch,
  yearMismatch,
  episodeNumberMismatch,
  episodeNumberMissing,
  episodeNumberUnspecified,
  episodeNumberConflict,
  episodeRange,
  episodeTitleMismatch,
  segmentMismatch,
  segmentUnconfirmed,
  segmentConflict,
  queryInvalid,
}

@immutable
final class StreamEpisodeQuery {
  const StreamEpisodeQuery({
    required this.aliases,
    this.seasonNumber,
    this.kind = StreamEpisodeKind.episode,
    this.episodeNumber,
    this.seasonEpisodeNumber,
    this.episodeTitle,
    this.episodeTitleAliases = const <String>[],
    this.segmentPart = StreamSegmentPart.none,
    this.segmentNumber,
    this.year,
  });

  final List<String> aliases;
  final int? seasonNumber;

  int? get inferredSeason => seasonNumber ?? _inferSeason(aliases);
  final StreamEpisodeKind kind;
  final int? episodeNumber;
  final int? seasonEpisodeNumber;
  final String? episodeTitle;
  final List<String> episodeTitleAliases;
  final StreamSegmentPart segmentPart;
  final int? segmentNumber;
  final int? year;
}

int? _inferSeason(List<String> aliases) {
  for (final alias in aliases) {
    final seasons = tokens.extractExplicitStreamSeasonNumbers(alias);
    if (seasons.isNotEmpty) return seasons.length == 1 ? seasons.single : null;
  }
  return null;
}

@immutable
final class StreamSearchCandidate {
  const StreamSearchCandidate({
    required this.title,
    this.alternateTitles = const <String>[],
    this.subtitle,
    this.year,
    this.selfReportedFingerprint,
  });

  final String title;
  final List<String> alternateTitles;
  final String? subtitle;
  final int? year;

  /// Kept for caller mapping only; never used as identity evidence.
  final String? selfReportedFingerprint;
}

@immutable
final class StreamSearchMatch {
  const StreamSearchMatch({
    required this.index,
    required this.tier,
    required this.reason,
    this.strength = 0,
    this.matchedTitleIndex,
    this.matchedAlias,
    this.parsedSeasonNumber,
    this.parsedKind,
  });

  final int index;
  final StreamMatchTier tier;
  final StreamMatchReason reason;
  final int strength;
  final int? matchedTitleIndex;
  final String? matchedAlias;
  final int? parsedSeasonNumber;
  final StreamEpisodeKind? parsedKind;
}

@immutable
final class StreamSearchMatchResult {
  const StreamSearchMatchResult({required this.tier, required this.matches});

  final StreamMatchTier tier;
  final List<StreamSearchMatch> matches;

  List<int> get allowedIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.exactAllowed) match.index,
  ];

  List<int> get rankedAllowedIndexes => allowedIndexes
    ..sort((a, b) {
      final order = matches[b].strength.compareTo(matches[a].strength);
      return order != 0 ? order : a.compareTo(b);
    });

  List<int> get ambiguousIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.ambiguousConfirm) match.index,
  ];

  int? get uniqueAllowedIndex =>
      tier == StreamMatchTier.exactAllowed && allowedIndexes.isNotEmpty ? rankedAllowedIndexes.first : null;
}

@immutable
final class StreamChapterRoad {
  const StreamChapterRoad({
    required this.roadIndex,
    required this.roadNumber,
    required this.roadName,
    required this.chapterNames,
    this.selfReportedFingerprint,
  });

  final int roadIndex;
  final int roadNumber;
  final String roadName;
  final List<String> chapterNames;

  /// Kept for caller mapping only; never used as identity evidence.
  final String? selfReportedFingerprint;
}

@immutable
final class StreamChapterMatch {
  const StreamChapterMatch({
    required this.roadIndex,
    required this.chapterIndex,
    required this.rawName,
    required this.tier,
    required this.reason,
    this.strength = 0,
    this.parsedSeasonNumber,
    this.parsedKind,
    this.parsedEpisodeNumber,
    this.parsedSegmentPart = StreamSegmentPart.none,
    this.parsedSegmentNumber,
  });

  final int roadIndex;
  final int chapterIndex;
  final String rawName;
  final StreamMatchTier tier;
  final StreamMatchReason reason;
  final int strength;
  final int? parsedSeasonNumber;
  final StreamEpisodeKind? parsedKind;
  final int? parsedEpisodeNumber;
  final StreamSegmentPart parsedSegmentPart;
  final int? parsedSegmentNumber;
}

@immutable
final class StreamRoadMatchResult {
  const StreamRoadMatchResult({
    required this.roadIndex,
    required this.roadNumber,
    required this.roadName,
    this.numberingConflict = false,
    required this.tier,
    required this.matches,
  });

  final int roadIndex;
  final int roadNumber;
  final String roadName;
  final StreamMatchTier tier;
  final List<StreamChapterMatch> matches;
  final bool numberingConflict;

  List<int> get allowedChapterIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.exactAllowed) match.chapterIndex,
  ];

  int? get uniqueAllowedChapterIndex => tier == StreamMatchTier.exactAllowed && allowedChapterIndexes.isNotEmpty
      ? allowedChapterIndexes.reduce((a, b) => matches[b].strength > matches[a].strength ? b : a)
      : null;
}

StreamSearchMatchResult matchStreamSearchResults({
  required StreamEpisodeQuery work,
  required List<StreamSearchCandidate> candidates,
}) {
  final workTitles = _workTitles(work);
  if (workTitles.isEmpty) {
    final matches = <StreamSearchMatch>[
      for (var i = 0; i < candidates.length; i++)
        StreamSearchMatch(index: i, tier: StreamMatchTier.rejected, reason: StreamMatchReason.queryInvalid),
    ];
    return StreamSearchMatchResult(tier: StreamMatchTier.rejected, matches: List<StreamSearchMatch>.unmodifiable(matches));
  }
  final matches = <StreamSearchMatch>[
    for (var i = 0; i < candidates.length; i++) _matchSearchCandidate(i, candidates[i], work, workTitles),
  ];
  final tier = matches.any((m) => m.tier == StreamMatchTier.exactAllowed)
      ? StreamMatchTier.exactAllowed
      : matches.any((m) => m.tier == StreamMatchTier.ambiguousConfirm)
      ? StreamMatchTier.ambiguousConfirm
      : StreamMatchTier.rejected;
  return StreamSearchMatchResult(tier: tier, matches: List<StreamSearchMatch>.unmodifiable(matches));
}

Map<String, int> buildSeasonEpisodeOrdinals(Iterable<({String key, int? episodeNumber, StreamEpisodeKind kind})> episodes) {
  final ordered = <({String key, int episodeNumber, int order})>[];
  var order = 0;
  for (final episode in episodes) {
    if (episode.kind != StreamEpisodeKind.episode) continue;
    final number = episode.episodeNumber;
    if (number == null) continue;
    ordered.add((key: episode.key, episodeNumber: number, order: order++));
  }
  ordered.sort((a, b) {
    final byNumber = a.episodeNumber.compareTo(b.episodeNumber);
    return byNumber != 0 ? byNumber : a.order.compareTo(b.order);
  });
  return <String, int>{for (var index = 0; index < ordered.length; index++) ordered[index].key: index + 1};
}

List<StreamRoadMatchResult> matchStreamChapterRoads({
  required StreamEpisodeQuery work,
  required List<StreamChapterRoad> roads,
  int? confirmedSeasonNumber,
}) {
  final workTitles = _workTitles(work);
  return List<StreamRoadMatchResult>.unmodifiable(<StreamRoadMatchResult>[
    for (final road in roads) _matchRoad(road, work, workTitles, confirmedSeasonNumber: confirmedSeasonNumber),
  ]);
}

bool _safeCore(String target, String candidate, String alias, String title, bool hasSeason) {
  final reverse = target.length > candidate.length;
  final short = reverse ? candidate : target;
  final long = reverse ? target : candidate;
  if (short.length < 4 || short.length * 9 < long.length * 4 || !long.contains(short)) return false;
  if (RegExp(r'^\d+$').hasMatch(short)) return false;
  // Require a whole subtitle at a visible separator. A shortened prefix
  // alone may be a different entry in the same franchise.
  final words = tokens.searchBaseWords(tokens.canonicalTitle(reverse ? alias : title)).split(' ');
  var offset = 0;
  for (final word in words) {
    if (offset > 0 && long.length - offset == short.length && long.endsWith(short)) return true;
    offset += word.length;
    if ((!reverse || hasSeason) && offset == short.length && long.startsWith(short)) return true;
  }
  return false;
}

StreamSearchMatch _matchSearchCandidate(
  int index,
  StreamSearchCandidate candidate,
  StreamEpisodeQuery work,
  _WorkTitles workTitles,
) {
  final titles = <String>[candidate.title, ...candidate.alternateTitles];
  final seasons = <int>{};
  final kinds = <StreamEpisodeKind>{};
  int? matchedTitleIndex;
  String? matchedAlias;
  var matchedStrength = 0;
  var bestMatchedAliasLength = 0;
  var containsOnly = false;
  for (var i = 0; i < titles.length; i++) {
    final raw = titles[i].trim();
    if (raw.isEmpty) continue;
    if (BangumiTitleMatcher.isMergedTitle(raw)) continue;
    final canonical = tokens.canonicalTitle(raw);
    seasons.addAll(tokens.workSeasons(canonical));
    kinds.addAll(tokens.detectKinds(canonical));
    final base = tokens.searchBaseCompact(canonical);
    if (base.isEmpty) continue;
    String? bestAlias;
    var bestStrength = 0;
    var bestAliasLength = 0;
    final alias = workTitles.byBase[base];
    if (alias != null) {
      bestAlias = alias;
      bestStrength = 3;
      bestAliasLength = base.length;
    } else {
      final segments = raw.split(RegExp(r'[/｜|]'));
      if (segments.length > 1) {
        var bestSegmentLength = 0;
        for (final segment in segments) {
          final segmentBase = tokens.searchBaseCompact(tokens.canonicalTitle(segment.trim()));
          if (segmentBase.isEmpty) continue;
          final segmentAlias = workTitles.byBase[segmentBase];
          if (segmentAlias != null && segmentBase.length > bestSegmentLength) {
            bestAlias = segmentAlias;
            bestSegmentLength = segmentBase.length;
          }
        }
        if (bestAlias != null) {
          bestStrength = 2;
          bestAliasLength = bestSegmentLength;
        }
      }
      if (bestAlias == null) {
        String? containedAlias;
        var containedLength = 0;
        for (final entry in workTitles.byBase.entries) {
          if (_safeCore(entry.key, base, entry.value, raw, seasons.isNotEmpty) && entry.key.length > containedLength) {
            containedAlias = entry.value;
            containedLength = entry.key.length;
          }
        }
        if (containedAlias != null) {
          bestAlias = containedAlias;
          bestStrength = 1;
          bestAliasLength = containedLength;
        }
      }
      if (bestAlias == null && workTitles.byBase.keys.any((aliasBase) => base.contains(aliasBase) || aliasBase.contains(base))) {
        containsOnly = true;
      }
    }
    if (bestAlias != null &&
        (bestStrength > matchedStrength || (bestStrength == matchedStrength && bestAliasLength > bestMatchedAliasLength))) {
      matchedTitleIndex = i;
      matchedAlias = bestAlias;
      matchedStrength = bestStrength;
      bestMatchedAliasLength = bestAliasLength;
    }
  }
  final parsedSeason = seasons.length == 1 ? seasons.single : null;
  final parsedKind = kinds.length == 1 ? kinds.single : null;
  StreamSearchMatch reject(StreamMatchReason reason) => StreamSearchMatch(
    index: index,
    tier: StreamMatchTier.rejected,
    reason: reason,
    parsedSeasonNumber: parsedSeason,
    parsedKind: parsedKind,
  );
  if (matchedTitleIndex == null) {
    return reject(containsOnly ? StreamMatchReason.titleContainsOnly : StreamMatchReason.titleMismatch);
  }
  if (seasons.length > 1) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: StreamMatchReason.seasonConflict,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  }
  final markers = {for (final name in titles) ...tokens.arcs(name)};
  if (!setEquals(workTitles.markers, markers)) return reject(StreamMatchReason.segmentMismatch);
  final workSeason = workTitles.season;
  if (seasons.isNotEmpty) {
    if (seasons.single != workSeason) {
      return reject(StreamMatchReason.seasonMismatch);
    }
  }
  if (work.year != null && candidate.year != null && (work.year! - candidate.year!).abs() > 1) {
    return reject(StreamMatchReason.yearMismatch);
  }
  if (kinds.length > 1 || (tokens.isCollection(candidate.title) && !workTitles.collection)) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: StreamMatchReason.kindConflict,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  }
  final candidateKind = kinds.length == 1 ? kinds.single : null;
  final expectedKind = work.kind;
  if (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment) {
    if (candidateKind != null) {
      return reject(StreamMatchReason.kindMismatch);
    }
  } else if (candidateKind == null) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: StreamMatchReason.kindUnconfirmed,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  } else if (candidateKind != expectedKind) {
    return reject(StreamMatchReason.kindMismatch);
  }
  if (seasons.isEmpty && workSeason >= 2) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: StreamMatchReason.seasonUnconfirmed,
      strength: matchedStrength * 100,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  }
  final editions = {
    for (final name in [...titles, ?candidate.subtitle]) ...tokens.editions(name),
  };
  final editionPenalty = setEquals(editions, workTitles.editions) ? 0 : 400;
  return StreamSearchMatch(
    index: index,
    tier: StreamMatchTier.exactAllowed,
    reason: StreamMatchReason.exactMatch,
    strength:
        matchedStrength * 100 +
        (parsedSeason == null ? 0 : 20) +
        (candidate.year == null ? 0 : 5) +
        (matchedTitleIndex == 0 ? 1 : 0) -
        editionPenalty,
    matchedTitleIndex: matchedTitleIndex,
    matchedAlias: matchedAlias,
    parsedSeasonNumber: parsedSeason,
    parsedKind: parsedKind,
  );
}

StreamRoadMatchResult _matchRoad(
  StreamChapterRoad road,
  StreamEpisodeQuery work,
  _WorkTitles workTitles, {
  int? confirmedSeasonNumber,
}) {
  final expectedSeason = workTitles.season;
  final roadSeasons = tokens.parseSeasons(tokens.canonicalTitle(road.roadName));
  final scopedSeason = roadSeasons.length == 1 && roadSeasons.single == expectedSeason
      ? expectedSeason
      : confirmedSeasonNumber != null && confirmedSeasonNumber == expectedSeason
      ? confirmedSeasonNumber
      : null;
  var roadSeasonConflict = false;
  if (scopedSeason != null) {
    final distinctSeasons = <int>{};
    var hasPlain = false;
    var hasWrong = false;
    var hasMulti = false;
    for (final rawName in road.chapterNames) {
      final seasons = tokens.chapterExplicitSeasons(rawName);
      if (seasons.isEmpty) {
        hasPlain = true;
        continue;
      }
      if (seasons.length > 1) hasMulti = true;
      distinctSeasons.addAll(seasons);
      if (seasons.any((season) => season != scopedSeason)) hasWrong = true;
    }
    roadSeasonConflict = hasMulti || distinctSeasons.length > 1 || (hasPlain && hasWrong);
  }
  final matches = <StreamChapterMatch>[
    for (var i = 0; i < road.chapterNames.length; i++)
      _matchChapter(
        roadIndex: road.roadIndex,
        chapterIndex: i,
        rawName: road.chapterNames[i],
        work: work,
        workTitles: workTitles,
        scopedSeason: scopedSeason,
        roadSeasonConflict: roadSeasonConflict,
      ),
  ];
  final exactMatches = matches.where((match) => match.tier == StreamMatchTier.exactAllowed).toList(growable: false);
  // Establish one numbering system for the road before ranking chapters.
  final absolute = work.episodeNumber, relative = work.seasonEpisodeNumber;
  final numbers = {
    for (final match in matches)
      if (match.tier == StreamMatchTier.exactAllowed || match.reason == StreamMatchReason.episodeNumberMismatch)
        ?match.parsedEpisodeNumber,
  };
  // Neighbouring episodes can expose a mixed list even when one target is missing.
  final conflictingNumbers =
      workTitles.season > 1 &&
      absolute != null &&
      relative != null &&
      relative > 0 &&
      absolute > relative &&
      numbers.any((n) => n > absolute - relative && numbers.contains(n - (absolute - relative)));
  final conflictingSeason = roadSeasons.any((n) => n != expectedSeason);
  final exactCount = exactMatches.length;
  final uniqueExactMatch = exactCount == 1 ? exactMatches.single : null;
  final blockingAmbiguousCount = matches
      .where(
        (match) => match.tier == StreamMatchTier.ambiguousConfirm && !_isNonTargetEpisodeAmbiguity(match, work, uniqueExactMatch),
      )
      .length;
  final tier = conflictingSeason || conflictingNumbers || blockingAmbiguousCount > 0
      ? StreamMatchTier.ambiguousConfirm
      : exactCount > 0
      ? StreamMatchTier.exactAllowed
      : StreamMatchTier.rejected;
  return StreamRoadMatchResult(
    roadIndex: road.roadIndex,
    roadNumber: road.roadNumber,
    numberingConflict: conflictingNumbers,
    roadName: road.roadName,
    tier: tier,
    matches: List<StreamChapterMatch>.unmodifiable(matches),
  );
}

bool _isNonTargetEpisodeAmbiguity(StreamChapterMatch match, StreamEpisodeQuery work, StreamChapterMatch? uniqueExactMatch) {
  if (uniqueExactMatch == null || work.episodeNumber == null) return false;
  if (match.reason != StreamMatchReason.episodeNumberMissing && match.reason != StreamMatchReason.episodeRange) {
    return false;
  }
  final parsed = match.parsedEpisodeNumber;
  return parsed == null || parsed != work.episodeNumber;
}

StreamChapterMatch _matchChapter({
  required int roadIndex,
  required int chapterIndex,
  required String rawName,
  required StreamEpisodeQuery work,
  required _WorkTitles workTitles,
  int? scopedSeason,
  bool roadSeasonConflict = false,
}) {
  StreamChapterMatch make(
    StreamMatchTier tier,
    StreamMatchReason reason, {
    int strength = 0,
    int? season,
    StreamEpisodeKind? kind,
    int? episode,
    StreamSegmentPart part = StreamSegmentPart.none,
    int? segmentNumber,
  }) => StreamChapterMatch(
    roadIndex: roadIndex,
    chapterIndex: chapterIndex,
    rawName: rawName,
    tier: tier,
    reason: reason,
    strength: strength,
    parsedSeasonNumber: season ?? scopedSeason,
    parsedKind: kind,
    parsedEpisodeNumber: episode,
    parsedSegmentPart: part,
    parsedSegmentNumber: segmentNumber,
  );
  if (workTitles.isEmpty) {
    return make(StreamMatchTier.rejected, StreamMatchReason.queryInvalid);
  }
  final trimmed = rawName.trim();
  if (trimmed.isEmpty) {
    return make(StreamMatchTier.rejected, StreamMatchReason.titleMismatch);
  }
  final queryPart = work.segmentPart;
  final querySegmentNumber = work.segmentNumber;
  final isSegmentQuery = work.kind == StreamEpisodeKind.segment;
  if (isSegmentQuery && queryPart == StreamSegmentPart.none && querySegmentNumber == null) {
    return make(StreamMatchTier.rejected, StreamMatchReason.queryInvalid);
  }
  final baseName = MediaTitleSanitizer.stripVideoExtension(MediaTitleSanitizer.stripDirectory(trimmed));
  final canonical = tokens.canonicalTitle(baseName);
  final kinds = tokens.detectKinds(canonical);
  final seasons = tokens.parseSeasons(canonical);
  final episodes = tokens.parseEpisodes(canonical);
  final segments = tokens.parseSegments(canonical);
  final parsedKind = kinds.length == 1 ? kinds.single : null;
  final parsedSeason = seasons.length == 1 ? seasons.single : null;
  final parsedEpisode = episodes.numbers.length == 1 ? episodes.numbers.single : null;
  final parsedPart = segments.parts.length == 1
      ? segments.parts.single
      : (segments.parts.isEmpty ? StreamSegmentPart.none : StreamSegmentPart.none);
  final parsedSegmentNumber = segments.numbers.length == 1 ? segments.numbers.single : null;
  StreamChapterMatch rejected(StreamMatchReason reason) => make(
    StreamMatchTier.rejected,
    reason,
    season: parsedSeason,
    kind: parsedKind,
    episode: parsedEpisode,
    part: parsedPart,
    segmentNumber: parsedSegmentNumber,
  );
  StreamChapterMatch ambiguous(StreamMatchReason reason) => make(
    StreamMatchTier.ambiguousConfirm,
    reason,
    season: parsedSeason,
    kind: parsedKind,
    episode: parsedEpisode,
    part: parsedPart,
    segmentNumber: parsedSegmentNumber,
  );
  StreamMatchReason? ambiguity;

  if (kinds.length > 1) {
    ambiguity = StreamMatchReason.kindConflict;
  }
  final expectedKind = work.kind;
  final isSingleFeatureLabel = tokens.isSingleFeatureChapterLabel(canonical);
  final allowSingleFeatureKind =
      (expectedKind == StreamEpisodeKind.movie || expectedKind == StreamEpisodeKind.ova) &&
      episodes.numbers.isEmpty &&
      !episodes.hasRange &&
      ((parsedKind == null && isSingleFeatureLabel) ||
          (expectedKind == StreamEpisodeKind.ova &&
              parsedKind == StreamEpisodeKind.movie &&
              tokens.movieLabel.hasMatch(canonical) &&
              !MediaTitleSanitizer.hasMovieHint(canonical)));
  if (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment) {
    if (parsedKind != null) {
      return rejected(StreamMatchReason.kindMismatch);
    }
  } else if (parsedKind != expectedKind && !allowSingleFeatureKind) {
    return rejected(StreamMatchReason.kindMismatch);
  }

  if (seasons.length > 1) {
    ambiguity ??= StreamMatchReason.seasonConflict;
  } else if (seasons.isNotEmpty) {
    final expectedSeason = workTitles.season;
    if (seasons.single != expectedSeason) {
      return rejected(StreamMatchReason.seasonMismatch);
    }
  } else if (workTitles.season >= 2 && scopedSeason != workTitles.season) {
    ambiguity ??= StreamMatchReason.seasonUnconfirmed;
  }
  if (roadSeasonConflict && ambiguity == null) {
    final expectedSeason = workTitles.season;
    final matchesBoundSeason = seasons.isEmpty || (seasons.length == 1 && seasons.single == expectedSeason);
    if (matchesBoundSeason) {
      ambiguity ??= StreamMatchReason.seasonConflict;
    }
  }

  if (episodes.hasRange) {
    ambiguity ??= StreamMatchReason.episodeRange;
  } else if (episodes.numbers.length > 1) {
    ambiguity ??= StreamMatchReason.episodeNumberConflict;
  } else {
    final parsedNumber = episodes.numbers.isEmpty ? null : episodes.numbers.single;
    if (work.episodeNumber != null) {
      if (parsedNumber == null) {
        final allowSingleFeatureEpisode =
            work.episodeNumber == 1 &&
            (expectedKind == StreamEpisodeKind.movie || expectedKind == StreamEpisodeKind.ova) &&
            (allowSingleFeatureKind || isSingleFeatureLabel);
        if (!allowSingleFeatureEpisode) {
          ambiguity ??= StreamMatchReason.episodeNumberMissing;
        }
      } else if (!_matchesEpisodeNumber(work, workTitles.season, parsedNumber)) {
        return rejected(StreamMatchReason.episodeNumberMismatch);
      }
    } else if (parsedNumber != null) {
      ambiguity ??= StreamMatchReason.episodeNumberUnspecified;
    } else if (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment) {
      ambiguity ??= StreamMatchReason.episodeNumberMissing;
    }
  }

  if (segments.parts.length > 1 || segments.numbers.length > 1) {
    ambiguity ??= StreamMatchReason.segmentConflict;
  } else {
    final parsedPartValue = segments.parts.isEmpty ? StreamSegmentPart.none : segments.parts.single;
    final parsedNumberValue = segments.numbers.isEmpty ? null : segments.numbers.single;
    if (queryPart != StreamSegmentPart.none) {
      if (parsedPartValue == StreamSegmentPart.none) {
        ambiguity ??= StreamMatchReason.segmentUnconfirmed;
      } else if (parsedPartValue != queryPart) {
        return rejected(StreamMatchReason.segmentMismatch);
      }
    }
    if (querySegmentNumber != null) {
      if (parsedNumberValue == null) {
        ambiguity ??= StreamMatchReason.segmentUnconfirmed;
      } else if (parsedNumberValue != querySegmentNumber) {
        return rejected(StreamMatchReason.segmentMismatch);
      }
    }
    if (queryPart == StreamSegmentPart.none &&
        querySegmentNumber == null &&
        (parsedPartValue != StreamSegmentPart.none || parsedNumberValue != null)) {
      ambiguity ??= StreamMatchReason.segmentUnconfirmed;
    }
  }

  final episodeTitles = <String>{
    for (final title in <String>[?work.episodeTitle, ...work.episodeTitleAliases])
      if (tokens.compact(title).isNotEmpty) tokens.compact(title),
  };
  final aliasForms = tokens.aliasRemovalForms(work.aliases);
  final singleFeatureLabel =
      (expectedKind == StreamEpisodeKind.movie || expectedKind == StreamEpisodeKind.ova) &&
      tokens.isSingleFeatureChapterLabel(canonical);
  final remainder = singleFeatureLabel ? '' : tokens.chapterRemainderCompact(canonical, aliasForms);
  final baseCompact = singleFeatureLabel ? '' : tokens.chapterBaseCompact(canonical);
  final bareEpisodeNumber =
      expectedKind == StreamEpisodeKind.episode && work.episodeNumber != null && tokens.isBareEpisodeNumber(canonical);
  final exactEpisodeNumberMatch =
      work.episodeNumber != null && parsedEpisode != null && _matchesEpisodeNumber(work, workTitles.season, parsedEpisode);
  if (!bareEpisodeNumber && !exactEpisodeNumberMatch) {
    if (remainder.isNotEmpty) {
      if (episodeTitles.isNotEmpty) {
        if (!episodeTitles.contains(remainder)) {
          if (!workTitles.byBase.containsKey(remainder)) {
            return rejected(StreamMatchReason.episodeTitleMismatch);
          }
        }
      } else if (expectedKind == StreamEpisodeKind.movie ||
          expectedKind == StreamEpisodeKind.special ||
          expectedKind == StreamEpisodeKind.ova ||
          expectedKind == StreamEpisodeKind.recap) {
        if (!workTitles.byBase.containsKey(remainder)) {
          return rejected(StreamMatchReason.titleMismatch);
        }
      }
    } else if (isSegmentQuery || expectedKind == StreamEpisodeKind.episode) {
      if (baseCompact.isNotEmpty && !workTitles.byBase.containsKey(baseCompact) && episodeTitles.isNotEmpty) {
        return rejected(StreamMatchReason.episodeTitleMismatch);
      }
    }
  }
  if (expectedKind == StreamEpisodeKind.movie ||
      expectedKind == StreamEpisodeKind.special ||
      expectedKind == StreamEpisodeKind.ova ||
      expectedKind == StreamEpisodeKind.recap) {
    if (baseCompact.isNotEmpty && !workTitles.byBase.containsKey(baseCompact) && !episodeTitles.contains(baseCompact)) {
      return rejected(StreamMatchReason.titleMismatch);
    }
  }
  if (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment) {
    final prefixCompact = tokens.chapterTitlePrefixCompact(canonical);
    if (prefixCompact != null && prefixCompact.isNotEmpty && !workTitles.byBase.containsKey(prefixCompact)) {
      return rejected(StreamMatchReason.titleMismatch);
    }
  }
  if (ambiguity != null) {
    return ambiguous(ambiguity);
  }
  return make(
    StreamMatchTier.exactAllowed,
    StreamMatchReason.exactMatch,
    strength:
        (episodeTitles.contains(remainder) ? 8 : 0) +
        (parsedSeason != null ? 4 : 0) +
        (workTitles.byBase.containsKey(baseCompact) ? 2 : 0) +
        (bareEpisodeNumber ? 0 : 1),
    season: parsedSeason ?? scopedSeason,
    kind: parsedKind,
    episode: parsedEpisode,
    part: parsedPart,
    segmentNumber: parsedSegmentNumber,
  );
}

bool _matchesEpisodeNumber(StreamEpisodeQuery work, int season, int parsedNumber) {
  if (parsedNumber == work.episodeNumber) return true;
  final relative = work.seasonEpisodeNumber;
  if (relative == null || relative <= 0) return false;
  if (season < 2) return false;
  return parsedNumber == relative;
}

final class _WorkTitles {
  const _WorkTitles(this.byBase, this.markers, this.editions, this.season, this.collection);
  final int season;
  final bool collection;
  final Set<String> markers;
  final Set<String> editions;

  final Map<String, String> byBase;

  bool get isEmpty => byBase.isEmpty;
}

_WorkTitles _workTitles(StreamEpisodeQuery work) {
  final aliases = work.aliases;
  final byBase = <String, String>{};
  for (final alias in aliases) {
    final trimmed = alias.trim();
    if (trimmed.isEmpty) continue;
    if (BangumiTitleMatcher.isMergedTitle(trimmed)) continue;
    final base = tokens.searchBaseCompact(tokens.canonicalTitle(trimmed));
    if (base.isEmpty) continue;
    byBase.putIfAbsent(base, () => trimmed);
    final stripped = stripStreamSeasonBaseAlias(trimmed);
    if (stripped != null) byBase.putIfAbsent(tokens.searchBaseCompact(tokens.canonicalTitle(stripped)), () => stripped);
  }
  return _WorkTitles(
    byBase,
    {for (final alias in aliases) ...tokens.arcs(alias)},
    {for (final alias in aliases) ...tokens.editions(alias)},
    work.inferredSeason ?? 1,
    aliases.any(tokens.isCollection),
  );
}

final RegExp _streamSeasonSuffixPattern = RegExp(
  r'(?:[\(（\[【]\s*)?(?:第\s*[0-9零〇一二两三四五六七八九十百]+\s*(?:季|期|部(?:分)?|クール)|'
  r'[ⅡⅢⅣⅤⅱⅲⅳⅴ]|(?<![a-z0-9])(?:III|II|IV|V)|(?:Part|Cour)\s*0*[0-9]{1,2}|'
  r'最[终終]季|完[结結]篇|[前后後]篇|\[\s*re\s*\]|(?<=\s)[1-9]\d?|'
  r'[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)(?:\s*[\)）\]】])?\s*$',
  caseSensitive: false,
);

final RegExp _streamLatinSeasonSuffix = RegExp(
  r'^(?:[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)',
  caseSensitive: false,
);

bool _isStreamAsciiAlphaNumeric(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) || (codeUnit >= 0x41 && codeUnit <= 0x5A) || (codeUnit >= 0x61 && codeUnit <= 0x7A);

/// Strips trailing season suffixes repeatedly while preserving ASCII word
/// boundaries. Shared with stream discovery/recent-resume alias expansion.
String? stripStreamSeasonBaseAlias(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  final subtitle = RegExp(r'\s*(?:[：:—–]|\s-\s)\s*.+$').firstMatch(trimmed);
  var working = trimmed;
  if (subtitle != null && subtitle.start > 0) {
    final prefix = trimmed.substring(0, subtitle.start).trim();
    if (_streamSeasonSuffixPattern.hasMatch(prefix)) working = prefix;
  }
  var stripped = false;
  while (true) {
    final match = _streamSeasonSuffixPattern.firstMatch(working);
    if (match == null) break;
    final before = working.substring(0, match.start);
    final token = match.group(0)!;
    final unprefixed = token.replaceFirst(RegExp(r'^[\(（\[【]\s*'), '');
    if (_streamLatinSeasonSuffix.hasMatch(unprefixed) &&
        before.isNotEmpty &&
        _isStreamAsciiAlphaNumeric(before.codeUnitAt(before.length - 1))) {
      break;
    }
    final next = before.trimRight();
    if (next.isEmpty || next == working || RegExp(r'^\d+$').hasMatch(next)) break;
    working = next;
    stripped = true;
  }
  return stripped ? working : null;
}
