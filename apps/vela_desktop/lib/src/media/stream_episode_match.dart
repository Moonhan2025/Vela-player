import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

enum StreamMatchTier { exactAllowed, ambiguousConfirm, rejected }

enum StreamEpisodeKind { episode, movie, special, ova, recap, segment }

enum StreamSegmentPart { none, first, middle, last }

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
  final StreamEpisodeKind kind;
  final int? episodeNumber;
  final int? seasonEpisodeNumber;
  final String? episodeTitle;
  final List<String> episodeTitleAliases;
  final StreamSegmentPart segmentPart;
  final int? segmentNumber;
  final int? year;
}

@immutable
final class StreamSearchCandidate {
  const StreamSearchCandidate({
    required this.title,
    this.alternateTitles = const <String>[],
    this.year,
    this.selfReportedFingerprint,
  });

  final String title;
  final List<String> alternateTitles;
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
    this.matchedTitleIndex,
    this.matchedAlias,
    this.parsedSeasonNumber,
    this.parsedKind,
  });

  final int index;
  final StreamMatchTier tier;
  final StreamMatchReason reason;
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

  List<int> get ambiguousIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.ambiguousConfirm) match.index,
  ];

  int? get uniqueAllowedIndex =>
      tier == StreamMatchTier.exactAllowed && allowedIndexes.isNotEmpty
      ? allowedIndexes.first
      : null;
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
    required this.tier,
    required this.matches,
  });

  final int roadIndex;
  final int roadNumber;
  final String roadName;
  final StreamMatchTier tier;
  final List<StreamChapterMatch> matches;

  List<int> get allowedChapterIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.exactAllowed) match.chapterIndex,
  ];

  int? get uniqueAllowedChapterIndex =>
      tier == StreamMatchTier.exactAllowed &&
          allowedChapterIndexes.isNotEmpty
      ? allowedChapterIndexes.first
      : null;
}

StreamSearchMatchResult matchStreamSearchResults({
  required StreamEpisodeQuery work,
  required List<StreamSearchCandidate> candidates,
}) {
  final workTitles = _workTitles(work.aliases);
  if (workTitles.isEmpty) {
    final matches = <StreamSearchMatch>[
      for (var i = 0; i < candidates.length; i++)
        StreamSearchMatch(
          index: i,
          tier: StreamMatchTier.rejected,
          reason: StreamMatchReason.queryInvalid,
        ),
    ];
    return StreamSearchMatchResult(
      tier: StreamMatchTier.rejected,
      matches: List<StreamSearchMatch>.unmodifiable(matches),
    );
  }
  final matches = <StreamSearchMatch>[
    for (var i = 0; i < candidates.length; i++)
      _matchSearchCandidate(i, candidates[i], work, workTitles),
  ];
  final exactMatches = matches
      .where((match) => match.tier == StreamMatchTier.exactAllowed)
      .toList(growable: false);
  final exactCount = exactMatches.length;
  final uniqueExactMatch = exactCount == 1 ? exactMatches.single : null;
  final confirmedSeasonExact =
      uniqueExactMatch != null &&
      work.seasonNumber != null &&
      uniqueExactMatch.parsedSeasonNumber == work.seasonNumber;
  final blockingAmbiguousCount = matches
      .where(
        (match) =>
            match.tier == StreamMatchTier.ambiguousConfirm &&
            !(confirmedSeasonExact &&
                match.reason == StreamMatchReason.seasonUnconfirmed),
      )
      .length;
  final tier = exactCount > 0 && blockingAmbiguousCount == 0
      ? StreamMatchTier.exactAllowed
      : exactCount > 1 || blockingAmbiguousCount > 0
      ? StreamMatchTier.ambiguousConfirm
      : StreamMatchTier.rejected;
  return StreamSearchMatchResult(
    tier: tier,
    matches: List<StreamSearchMatch>.unmodifiable(matches),
  );
}

Map<String, int> buildSeasonEpisodeOrdinals(
  Iterable<({String key, int? episodeNumber, StreamEpisodeKind kind})> episodes,
) {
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
  return <String, int>{
    for (var index = 0; index < ordered.length; index++)
      ordered[index].key: index + 1,
  };
}

List<StreamRoadMatchResult> matchStreamChapterRoads({
  required StreamEpisodeQuery work,
  required List<StreamChapterRoad> roads,
  int? confirmedSeasonNumber,
}) {
  final workTitles = _workTitles(work.aliases);
  return List<StreamRoadMatchResult>.unmodifiable(<StreamRoadMatchResult>[
    for (final road in roads)
      _matchRoad(
        road,
        work,
        workTitles,
        confirmedSeasonNumber: confirmedSeasonNumber,
      ),
  ]);
}

StreamSearchMatch _matchSearchCandidate(
  int index,
  StreamSearchCandidate candidate,
  StreamEpisodeQuery work,
  _WorkTitles workTitles,
) {
  final titles = <String>[
    candidate.title,
    ...candidate.alternateTitles,
  ];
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
    final canonical = _canonical(raw);
    seasons.addAll(_parseSeasons(canonical));
    kinds.addAll(_detectKinds(canonical));
    final base = _searchBaseCompact(canonical);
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
          final segmentBase = _searchBaseCompact(_canonical(segment.trim()));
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
          if (entry.key.length < base.length &&
              base.contains(entry.key) &&
              entry.key.length > containedLength) {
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
      if (bestAlias == null &&
          workTitles.byBase.keys.any(
            (aliasBase) => base.contains(aliasBase) || aliasBase.contains(base),
          )) {
        containsOnly = true;
      }
    }
    if (bestAlias != null &&
        (bestStrength > matchedStrength ||
            (bestStrength == matchedStrength &&
                bestAliasLength > bestMatchedAliasLength))) {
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
    return reject(
      containsOnly
          ? StreamMatchReason.titleContainsOnly
          : StreamMatchReason.titleMismatch,
    );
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
  final workSeason = work.seasonNumber ?? 1;
  if (seasons.isNotEmpty) {
    if (seasons.single != workSeason) {
      return reject(StreamMatchReason.seasonMismatch);
    }
  } else if (work.seasonNumber != null && work.seasonNumber! >= 2) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: StreamMatchReason.seasonUnconfirmed,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  }
  if (work.year != null && candidate.year != null && work.year != candidate.year) {
    return reject(StreamMatchReason.yearMismatch);
  }
  if (kinds.length > 1) {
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
  if (expectedKind == StreamEpisodeKind.episode ||
      expectedKind == StreamEpisodeKind.segment) {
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
  return StreamSearchMatch(
    index: index,
    tier: StreamMatchTier.exactAllowed,
    reason: StreamMatchReason.exactMatch,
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
  final expectedSeason = work.seasonNumber ?? 1;
  final scopedSeason =
      confirmedSeasonNumber != null &&
          confirmedSeasonNumber == expectedSeason
      ? confirmedSeasonNumber
      : null;
  var roadSeasonConflict = false;
  if (scopedSeason != null) {
    final distinctSeasons = <int>{};
    var hasPlain = false;
    var hasWrong = false;
    var hasMulti = false;
    for (final rawName in road.chapterNames) {
      final seasons = _chapterExplicitSeasons(rawName);
      if (seasons.isEmpty) {
        hasPlain = true;
        continue;
      }
      if (seasons.length > 1) hasMulti = true;
      distinctSeasons.addAll(seasons);
      if (seasons.any((season) => season != scopedSeason)) hasWrong = true;
    }
    roadSeasonConflict =
        hasMulti || distinctSeasons.length > 1 || (hasPlain && hasWrong);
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
  final exactMatches = matches
      .where((match) => match.tier == StreamMatchTier.exactAllowed)
      .toList(growable: false);
  final exactCount = exactMatches.length;
  final uniqueExactMatch = exactCount == 1 ? exactMatches.single : null;
  final blockingAmbiguousCount = matches
      .where(
        (match) =>
            match.tier == StreamMatchTier.ambiguousConfirm &&
            !_isNonTargetEpisodeAmbiguity(match, work, uniqueExactMatch),
      )
      .length;
  final tier = exactCount > 0 && blockingAmbiguousCount == 0
      ? StreamMatchTier.exactAllowed
      : exactCount > 1 || blockingAmbiguousCount > 0
      ? StreamMatchTier.ambiguousConfirm
      : StreamMatchTier.rejected;
  return StreamRoadMatchResult(
    roadIndex: road.roadIndex,
    roadNumber: road.roadNumber,
    roadName: road.roadName,
    tier: tier,
    matches: List<StreamChapterMatch>.unmodifiable(matches),
  );
}

bool _isNonTargetEpisodeAmbiguity(
  StreamChapterMatch match,
  StreamEpisodeQuery work,
  StreamChapterMatch? uniqueExactMatch,
) {
  if (uniqueExactMatch == null || work.episodeNumber == null) return false;
  if (match.reason != StreamMatchReason.episodeNumberMissing &&
      match.reason != StreamMatchReason.episodeRange) {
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
  if (isSegmentQuery &&
      queryPart == StreamSegmentPart.none &&
      querySegmentNumber == null) {
    return make(StreamMatchTier.rejected, StreamMatchReason.queryInvalid);
  }
  final baseName = MediaTitleSanitizer.stripVideoExtension(
    MediaTitleSanitizer.stripDirectory(trimmed),
  );
  final canonical = _canonical(baseName);
  final kinds = _detectKinds(canonical);
  final seasons = _parseSeasons(canonical);
  final episodes = _parseEpisodes(canonical);
  final segments = _parseSegments(canonical);
  final parsedKind = kinds.length == 1 ? kinds.single : null;
  final parsedSeason = seasons.length == 1 ? seasons.single : null;
  final parsedEpisode = episodes.numbers.length == 1
      ? episodes.numbers.single
      : null;
  final parsedPart = segments.parts.length == 1
      ? segments.parts.single
      : (segments.parts.isEmpty ? StreamSegmentPart.none : StreamSegmentPart.none);
  final parsedSegmentNumber = segments.numbers.length == 1
      ? segments.numbers.single
      : null;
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
  final isSingleFeatureLabel = _isSingleFeatureChapterLabel(canonical);
  final allowSingleFeatureKind =
      (expectedKind == StreamEpisodeKind.movie ||
          expectedKind == StreamEpisodeKind.ova) &&
      episodes.numbers.isEmpty &&
      !episodes.hasRange &&
      ((parsedKind == null && isSingleFeatureLabel) ||
          (expectedKind == StreamEpisodeKind.ova &&
              parsedKind == StreamEpisodeKind.movie &&
              _movieLabel.hasMatch(canonical) &&
              !MediaTitleSanitizer.hasMovieHint(canonical)));
  if (expectedKind == StreamEpisodeKind.episode ||
      expectedKind == StreamEpisodeKind.segment) {
    if (parsedKind != null) {
      return rejected(StreamMatchReason.kindMismatch);
    }
  } else if (parsedKind != expectedKind && !allowSingleFeatureKind) {
    return rejected(StreamMatchReason.kindMismatch);
  }

  if (seasons.length > 1) {
    ambiguity ??= StreamMatchReason.seasonConflict;
  } else if (seasons.isNotEmpty) {
    final expectedSeason = work.seasonNumber ?? 1;
    if (seasons.single != expectedSeason) {
      return rejected(StreamMatchReason.seasonMismatch);
    }
  } else if (work.seasonNumber != null &&
      work.seasonNumber! >= 2 &&
      scopedSeason != work.seasonNumber) {
    ambiguity ??= StreamMatchReason.seasonUnconfirmed;
  }
  if (roadSeasonConflict && ambiguity == null) {
    final expectedSeason = work.seasonNumber ?? 1;
    final matchesBoundSeason =
        seasons.isEmpty ||
        (seasons.length == 1 && seasons.single == expectedSeason);
    if (matchesBoundSeason) {
      ambiguity ??= StreamMatchReason.seasonConflict;
    }
  }

  if (episodes.hasRange) {
    ambiguity ??= StreamMatchReason.episodeRange;
  } else if (episodes.numbers.length > 1) {
    ambiguity ??= StreamMatchReason.episodeNumberConflict;
  } else {
    final parsedNumber = episodes.numbers.isEmpty
        ? null
        : episodes.numbers.single;
    if (work.episodeNumber != null) {
      if (parsedNumber == null) {
        final allowSingleFeatureEpisode =
            work.episodeNumber == 1 &&
            (expectedKind == StreamEpisodeKind.movie ||
                expectedKind == StreamEpisodeKind.ova) &&
            (allowSingleFeatureKind || isSingleFeatureLabel);
        if (!allowSingleFeatureEpisode) {
          ambiguity ??= StreamMatchReason.episodeNumberMissing;
        }
      } else if (!_matchesEpisodeNumber(work, parsedNumber)) {
        return rejected(StreamMatchReason.episodeNumberMismatch);
      }
    } else if (parsedNumber != null) {
      ambiguity ??= StreamMatchReason.episodeNumberUnspecified;
    } else if (expectedKind == StreamEpisodeKind.episode ||
        expectedKind == StreamEpisodeKind.segment) {
      ambiguity ??= StreamMatchReason.episodeNumberMissing;
    }
  }

  if (segments.parts.length > 1 || segments.numbers.length > 1) {
    ambiguity ??= StreamMatchReason.segmentConflict;
  } else {
    final parsedPartValue = segments.parts.isEmpty
        ? StreamSegmentPart.none
        : segments.parts.single;
    final parsedNumberValue = segments.numbers.isEmpty
        ? null
        : segments.numbers.single;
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
        (parsedPartValue != StreamSegmentPart.none ||
            parsedNumberValue != null)) {
      ambiguity ??= StreamMatchReason.segmentUnconfirmed;
    }
  }

  final episodeTitles = <String>{
    for (final title in <String>[
      ?work.episodeTitle,
      ...work.episodeTitleAliases,
    ])
      if (_compact(title).isNotEmpty) _compact(title),
  };
  final aliasForms = _aliasRemovalForms(work.aliases);
  final singleFeatureLabel =
      (expectedKind == StreamEpisodeKind.movie ||
          expectedKind == StreamEpisodeKind.ova) &&
      _isSingleFeatureChapterLabel(canonical);
  final remainder = singleFeatureLabel
      ? ''
      : _chapterRemainderCompact(canonical, aliasForms);
  final baseCompact = singleFeatureLabel ? '' : _chapterBaseCompact(canonical);
  final bareEpisodeNumber =
      expectedKind == StreamEpisodeKind.episode &&
      work.episodeNumber != null &&
      _isBareEpisodeNumber(canonical);
  final exactEpisodeNumberMatch =
      work.episodeNumber != null &&
      parsedEpisode != null &&
      _matchesEpisodeNumber(work, parsedEpisode);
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
      if (baseCompact.isNotEmpty &&
          !workTitles.byBase.containsKey(baseCompact) &&
          episodeTitles.isNotEmpty) {
        return rejected(StreamMatchReason.episodeTitleMismatch);
      }
    }
  }
  if (expectedKind == StreamEpisodeKind.movie ||
      expectedKind == StreamEpisodeKind.special ||
      expectedKind == StreamEpisodeKind.ova ||
      expectedKind == StreamEpisodeKind.recap) {
    if (baseCompact.isNotEmpty &&
        !workTitles.byBase.containsKey(baseCompact) &&
        !episodeTitles.contains(baseCompact)) {
      return rejected(StreamMatchReason.titleMismatch);
    }
  }
  if (expectedKind == StreamEpisodeKind.episode ||
      expectedKind == StreamEpisodeKind.segment) {
    final prefixCompact = _chapterTitlePrefixCompact(canonical);
    if (prefixCompact != null &&
        prefixCompact.isNotEmpty &&
        !workTitles.byBase.containsKey(prefixCompact)) {
      return rejected(StreamMatchReason.titleMismatch);
    }
  }
  if (ambiguity != null) {
    return ambiguous(ambiguity);
  }
  return make(
    StreamMatchTier.exactAllowed,
    StreamMatchReason.exactMatch,
    season: parsedSeason ?? scopedSeason,
    kind: parsedKind,
    episode: parsedEpisode,
    part: parsedPart,
    segmentNumber: parsedSegmentNumber,
  );
}

bool _matchesEpisodeNumber(StreamEpisodeQuery work, int parsedNumber) {
  if (parsedNumber == work.episodeNumber) return true;
  final relative = work.seasonEpisodeNumber;
  if (relative == null || relative <= 0) return false;
  if ((work.seasonNumber ?? 1) < 2) return false;
  return parsedNumber == relative;
}

final class _WorkTitles {
  const _WorkTitles(this.byBase);

  final Map<String, String> byBase;

  bool get isEmpty => byBase.isEmpty;
}

_WorkTitles _workTitles(List<String> aliases) {
  final byBase = <String, String>{};
  for (final alias in aliases) {
    final trimmed = alias.trim();
    if (trimmed.isEmpty) continue;
    if (BangumiTitleMatcher.isMergedTitle(trimmed)) continue;
    final base = _searchBaseCompact(_canonical(trimmed));
    if (base.isEmpty) continue;
    byBase.putIfAbsent(base, () => trimmed);
  }
  return _WorkTitles(byBase);
}

final RegExp _sxeSeason = RegExp(
  r'(?<![a-z0-9])s(\d{1,2})\s*e(\d{1,4})(?![0-9])',
  caseSensitive: false,
);
final RegExp _seasonPrefix = RegExp(
  r'(?<![a-z0-9])s(?:eason)?\s*[._-]?\s*(\d{1,2})(?![0-9a-z])',
  caseSensitive: false,
);
final RegExp _ordinalSeason = RegExp(
  r'(?<![0-9])(\d{1,2})\s*(?:st|nd|rd|th)\s+season(?![a-z])',
  caseSensitive: false,
);
final RegExp _chineseSeason = RegExp(
  r'第\s*([0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*(?:季|期|部(?!分))',
);
final RegExp _arabicPeriodSeason = RegExp(r'(?<![0-9])([0-9]{1,2})\s*期');
final RegExp _romanTwoSeason = RegExp(r'(?:(?<![a-z])ii(?![a-z])|[Ⅱⅱ])');
final RegExp _partSeason = RegExp(
  r'(?<![a-z0-9])part\s*[._-]?\s*([0-9]{1,2})(?![0-9])',
  caseSensitive: false,
);
final RegExp _specialMarker = RegExp(
  r'(?<![a-z])(?:sp|specials?)(?=$|[^a-z])|特别篇|特別篇|特别编|番外篇|番外|小剧场|小劇場|特典',
  caseSensitive: false,
);
final RegExp _ovaMarker = RegExp(
  r'(?<![a-z])(?:ova|oad)(?=$|[^a-z])',
  caseSensitive: false,
);
final RegExp _recapMarker = RegExp(
  r'总集篇?|總集篇?|recap',
  caseSensitive: false,
);
final RegExp _movieLabel = RegExp(r'正片|全片');

final List<RegExp> _seasonRemoval = <RegExp>[
  _sxeSeason,
  _seasonPrefix,
  _ordinalSeason,
  _chineseSeason,
  _arabicPeriodSeason,
  _romanTwoSeason,
  _partSeason,
];
final List<RegExp> _releaseTagRemoval = <RegExp>[
  RegExp(
    r'无修版|无修|未删减|未刪減|国语|國語|粤语|粵語|日配|中配|完结|完結|tv版|全集|高清|超清|蓝光|藍光',
    caseSensitive: false,
  ),
  RegExp(
    r'更新至第?[0-9]+[集话話]?|全[0-9]+[集话話]?|连载中|連載中|日语中字|日語中字|中字|简中|簡中|繁中|抢先版|先导|先導',
    caseSensitive: false,
  ),
  RegExp(r'(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])'),
];
final RegExp _singleFeatureToken = RegExp(
  r'正片|全片|全集|高清|超清|蓝光|藍光|2160p|1440p|1080p|720p|480p|4k|uhd|fhd|bdrip|web[\s-]*dl|webrip|bd|hd|tc|ts',
  caseSensitive: false,
);

bool _isSingleFeatureChapterLabel(String canonical) {
  if (!_singleFeatureToken.hasMatch(canonical)) return false;
  final stripped = _chapterBaseCompact(canonical)
      .replaceAll(_singleFeatureToken, '');
  return stripped.isEmpty;
}

/// Extracts explicit season numbers declared in a work/search item title.
Set<int> extractExplicitStreamSeasonNumbers(String title) {
  final trimmed = title.trim();
  if (trimmed.isEmpty) return const <int>{};
  return Set<int>.unmodifiable(_parseSeasons(_canonical(trimmed)));
}
final List<RegExp> _kindRemoval = <RegExp>[
  RegExp(
    r'(?<![a-z])(?:the\s+movie|movies?|gekijou?ban|specials?|sp|ova|oad|recap)(?![a-z0-9])',
    caseSensitive: false,
  ),
  RegExp(r'剧场版|劇場版|电影版|電影版|正片|全片|特别篇|特別篇|特别编|番外篇|番外|小剧场|小劇場|特典|总集篇|總集篇|总集|總集'),
];
final List<RegExp> _episodePatterns = <RegExp>[
  RegExp(r'第\s*([0-9]{1,4}|[零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(
    r'(?<![a-z0-9])(?:episode|ep)\s*[._-]?\s*(\d{1,4})(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'(?<![a-z0-9])e(\d{1,4})(?![0-9])', caseSensitive: false),
  RegExp(
    r'(?<![a-z0-9])(?:sp|ova|oad)\s*[._-]?\s*(\d{1,4})(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'([0-9]{1,4})\s*[话話集回]'),
  RegExp(r'(?<![0-9])([零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(r'#\s*(\d{1,4})(?![0-9])'),
  RegExp(r'[\[【]\s*0*(\d{1,3})(?:\s*v\d+)?\s*[\]】]'),
];
final RegExp _chapterRangeUnit = RegExp(
  r'第\s*\d{1,3}\s*[-~～–—]\s*(?:第\s*)?\d{1,3}\s*[话話集回]',
);
final RegExp _bareRange = RegExp(r'^0*\d{1,3}\s*[-~～–—]\s*0*\d{1,3}$');
final List<RegExp> _episodeRemoval = <RegExp>[
  _chapterRangeUnit,
  RegExp(r'第\s*(?:[0-9]{1,4}|[零〇一二两兩三四五六七八九十百]+)\s*[话話集回]'),
  RegExp(
    r'(?<![a-z0-9])(?:episode|ep)\s*[._-]?\s*\d{1,4}(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'(?<![a-z0-9])e\d{1,4}(?![0-9])', caseSensitive: false),
  RegExp(
    r'(?<![a-z0-9])(?:sp|ova|oad)\s*[._-]?\s*\d{1,4}(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'\d{1,4}\s*[话話集回]'),
  RegExp(r'#\s*\d{1,4}(?![0-9])'),
  RegExp(r'[\[【]\s*0*\d{1,3}(?:\s*v\d+)?\s*[\]】]'),
];
final RegExp _segmentFirst = RegExp(
  r'(?:前|上)(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])first\s+part(?![a-z])|(?:^|[\s\[\]()（）【】._-])(?:前|上)(?=$|[\s\[\]()（）【】._-])',
  caseSensitive: false,
);
final RegExp _segmentMiddle = RegExp(
  r'中(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])middle\s+part(?![a-z])',
  caseSensitive: false,
);
final RegExp _segmentLast = RegExp(
  r'(?:后|後|下)(?:篇|編|编|部|段|半|集|话|話|回)|(?<![a-z])(?:last|second)\s+part(?![a-z])|(?:^|[\s\[\]()（）【】._-])(?:后|後|下)(?=$|[\s\[\]()（）【】._-])',
  caseSensitive: false,
);
final List<RegExp> _segmentNumberPatterns = <RegExp>[
  RegExp(
    r'(?<![a-z])part\s*[._-]?\s*(\d{1,2})(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'第\s*([0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*段'),
];
final List<RegExp> _segmentRemoval = <RegExp>[
  RegExp(r'(?:前|上|后|後|下|中)(?:篇|編|编|部|段|半|集|话|話|回)'),
  RegExp(
    r'(?<![a-z])(?:first|last|second|middle)\s+part(?![a-z])',
    caseSensitive: false,
  ),
  RegExp(
    r'(?<![a-z])part\s*[._-]?\s*\d{1,2}(?![0-9])',
    caseSensitive: false,
  ),
  RegExp(r'第\s*(?:[0-9]{1,2}|[零〇一二两兩三四五六七八九十百]+)\s*段'),
  RegExp(r'(?:^|[\s\[\]()（）【】._-])(?:前|上|后|後|下|中)(?=$|[\s\[\]()（）【】._-])'),
];
final RegExp _techToken = RegExp(
  r'(?<![a-z0-9])(?:2160p|1440p|1080p|720p|480p|4k|uhd|fhd|hd|hevc|avc|av1|h\.?26[45]|x26[45]|web[\s-]*dl|webrip|bdrip|blu[\s-]*ray|bd|dvd|tv|mp4|mkv|10bit|8bit|aac|flac|v\d+)(?![a-z0-9])',
  caseSensitive: false,
);

String _canonical(String input) {
  final symbols = MediaTitleSanitizer.normalizeTitleSymbols(input.trim());
  return DanmakuTextConverter.convert(
    symbols,
    DanmakuScriptMode.toSimplified,
  ).toLowerCase();
}

String _spacedify(String input) =>
    input.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ').trim();

String _compact(String input) => _spacedify(_canonical(input)).replaceAll(' ', '');

String _stripBrackets(String canonical) {
  final stripped = canonical
      .replaceAll(RegExp(r'\[[^\]]*\]'), ' ')
      .replaceAll(RegExp(r'【[^】]*】'), ' ');
  if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(stripped)) {
    return canonical;
  }
  return stripped;
}

String _applyRemovals(String input, Iterable<RegExp> patterns) {
  var result = input;
  for (final pattern in patterns) {
    result = result.replaceAll(pattern, ' ');
  }
  return result;
}

String _compactWithTech(String input) {
  var spaced = _spacedify(input);
  spaced = spaced.replaceAll(_techToken, ' ');
  return spaced.replaceAll(' ', '');
}

String _searchBaseCompact(String canonical) {
  var working = _stripBrackets(canonical);
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

String _chapterBaseCompact(String canonical) {
  var working = _stripBrackets(canonical);
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _episodeRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

Set<int> _chapterExplicitSeasons(String rawName) {
  final trimmed = rawName.trim();
  if (trimmed.isEmpty) return const <int>{};
  final baseName = MediaTitleSanitizer.stripVideoExtension(
    MediaTitleSanitizer.stripDirectory(trimmed),
  );
  return _parseSeasons(_canonical(baseName));
}

String? _chapterTitlePrefixCompact(String canonical) {
  int? markerStart;
  final rangeMatch =
      _chapterRangeUnit.firstMatch(canonical) ??
      _bareRange.firstMatch(canonical.trim());
  if (rangeMatch != null) markerStart = rangeMatch.start;
  for (final pattern in _episodePatterns) {
    final match = pattern.firstMatch(canonical);
    if (match != null && (markerStart == null || match.start < markerStart)) {
      markerStart = match.start;
    }
  }
  if (markerStart == null) {
    final trailing = RegExp(
      r'(?:^|[\s._\-–—])0*(\d{1,3})$',
    ).firstMatch(canonical);
    if (trailing != null) markerStart = trailing.start;
  }
  if (markerStart == null) return null;
  if (markerStart <= 0) return '';
  var working = _stripBrackets(canonical.substring(0, markerStart));
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

List<String> _aliasRemovalForms(List<String> aliases) {
  final forms = <String>{};
  for (final alias in aliases) {
    final trimmed = alias.trim();
    if (trimmed.isEmpty) continue;
    final canonical = _canonical(trimmed);
    if (canonical.isNotEmpty) forms.add(canonical);
    final base = _applyRemovals(
      _applyRemovals(
        _applyRemovals(
          _applyRemovals(
            _applyRemovals(canonical, _seasonRemoval),
            _episodeRemoval,
          ),
          _kindRemoval,
        ),
        _segmentRemoval,
      ),
      _releaseTagRemoval,
    ).trim();
    if (base.isNotEmpty) forms.add(base);
  }
  final sorted = forms.toList()..sort((a, b) => b.length.compareTo(a.length));
  return sorted;
}

String _chapterRemainderCompact(String canonical, List<String> aliasForms) {
  var working = _stripBrackets(canonical);
  for (final form in aliasForms) {
    working = working.replaceAll(form, ' ');
  }
  working = _applyRemovals(working, _seasonRemoval);
  working = _applyRemovals(working, _episodeRemoval);
  working = _applyRemovals(working, _kindRemoval);
  working = _applyRemovals(working, _segmentRemoval);
  working = _applyRemovals(working, _releaseTagRemoval);
  return _compactWithTech(working);
}

Set<int> _parseSeasons(String canonical) {
  final seasons = <int>{};
  for (final match in _sxeSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _seasonPrefix.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _ordinalSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _chineseSeason.allMatches(canonical)) {
    final token = match[1]!;
    final season = int.tryParse(token) ?? _parseChineseNumeral(token);
    if (season != null) seasons.add(season);
  }
  for (final match in _arabicPeriodSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  for (final match in _partSeason.allMatches(canonical)) {
    final season = int.tryParse(match[1]!);
    if (season != null) seasons.add(season);
  }
  if (_romanTwoSeason.hasMatch(canonical)) seasons.add(2);
  if (seasons.isEmpty) {
    final fallback = MediaTitleSanitizer.extractSeasonHint(canonical);
    if (fallback != null) seasons.add(fallback);
  }
  return seasons;
}

bool _isBareEpisodeNumber(String canonical) =>
    RegExp(r'^\d{1,3}$').hasMatch(_spacedify(canonical));

({Set<int> numbers, bool hasRange}) _parseEpisodes(String canonical) {
  final trimmed = canonical.trim();
  if (_chapterRangeUnit.hasMatch(canonical) || _bareRange.hasMatch(trimmed)) {
    return (numbers: const <int>{}, hasRange: true);
  }
  final numbers = <int>{};
  void add(String token) {
    if (token.isEmpty) return;
    final value = int.tryParse(token) ?? _parseChineseNumeral(token);
    if (value != null) numbers.add(value);
  }

  for (final pattern in _episodePatterns) {
    for (final match in pattern.allMatches(canonical)) {
      add(match[1] ?? '');
    }
  }
  if (numbers.isEmpty) {
    final spaced = _spacedify(canonical);
    if (RegExp(r'^\d{1,3}$').hasMatch(spaced)) {
      add(spaced);
    } else {
      final trailing = RegExp(
        r'(?:^|[\s._\-–—])0*(\d{1,3})$',
      ).firstMatch(spaced);
      if (trailing != null) add(trailing[1] ?? '');
    }
  }
  return (numbers: numbers, hasRange: false);
}

({Set<StreamSegmentPart> parts, Set<int> numbers}) _parseSegments(
  String canonical,
) {
  final parts = <StreamSegmentPart>{};
  if (_segmentFirst.hasMatch(canonical)) parts.add(StreamSegmentPart.first);
  if (_segmentMiddle.hasMatch(canonical)) parts.add(StreamSegmentPart.middle);
  if (_segmentLast.hasMatch(canonical)) parts.add(StreamSegmentPart.last);
  final numbers = <int>{};
  for (final pattern in _segmentNumberPatterns) {
    for (final match in pattern.allMatches(canonical)) {
      final token = match[1] ?? '';
      final value = int.tryParse(token) ?? _parseChineseNumeral(token);
      if (value != null) numbers.add(value);
    }
  }
  return (parts: parts, numbers: numbers);
}

Set<StreamEpisodeKind> _detectKinds(String canonical) {
  final kinds = <StreamEpisodeKind>{};
  if (MediaTitleSanitizer.hasMovieHint(canonical) ||
      _movieLabel.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.movie);
  }
  if (_specialMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.special);
  }
  if (_ovaMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.ova);
  }
  if (_recapMarker.hasMatch(canonical)) {
    kinds.add(StreamEpisodeKind.recap);
  }
  return kinds;
}

int? _parseChineseNumeral(String raw) {
  final token = raw.trim();
  if (token.isEmpty) return null;
  const digits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '兩': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };
  if (token.length == 1) {
    if (token == '十') return 10;
    if (token == '百') return 100;
    return digits[token];
  }
  var total = 0;
  var current = 0;
  var hasDigit = false;
  var seenTen = false;
  var seenHundred = false;
  for (final ch in token.split('')) {
    final digit = digits[ch];
    if (digit != null) {
      if (digit == 0) {
        if (hasDigit) return null;
        continue;
      }
      if (hasDigit) return null;
      current = digit;
      hasDigit = true;
    } else if (ch == '十') {
      if (seenTen) return null;
      final tens = hasDigit ? current : 1;
      total += tens * 10;
      current = 0;
      hasDigit = false;
      seenTen = true;
    } else if (ch == '百') {
      if (seenHundred) return null;
      final hundreds = hasDigit ? current : 1;
      total += hundreds * 100;
      current = 0;
      hasDigit = false;
      seenHundred = true;
    } else {
      return null;
    }
  }
  if (hasDigit) total += current;
  return total;
}
