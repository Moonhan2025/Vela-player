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
    this.partNumber,
    this.mergedEpisodeNumber,
    this.numberingConfirmed = false,
    this._singleFeature,
    this.confirmedSpecialSort = false,
    this.primaryTitle,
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
  final int? partNumber;
  final String? primaryTitle;
  final bool? _singleFeature;

  // The detail view and history send unnumbered movies. Playback can
  // explicitly override this with its complete episode count.
  bool get singleFeature => _singleFeature ?? (kind == StreamEpisodeKind.movie && episodeNumber == null);
  final bool confirmedSpecialSort;
  // Only supplied by an explicit catalogue anchor or a user selection.
  final int? mergedEpisodeNumber;
  final bool numberingConfirmed;

  int? get inferredPart => partNumber ?? _unique({for (final a in aliases) ...tokens.workParts(a)});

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

int? _inferSeason(Iterable<String> aliases) {
  return _unique({for (final a in aliases) ...tokens.extractExplicitStreamSeasonNumbers(a)});
}

int? _unique(Set<int> values) => values.length == 1 ? values.single : null;

int? streamNamedSeason(Iterable<String> titles) =>
    _unique({for (final title in titles) ?AnimeAliasCatalog.seasonNumberFor(title)});

/// Keep the originals for year, edition and conflicting season checks.
List<String> expandStreamWorkAliases(Iterable<String> titles, {int? seasonNumber}) {
  final names = titles.map((s) => s.trim()).where((s) => s.isNotEmpty).toSet();
  final seasons = {
    ?seasonNumber,
    ?streamNamedSeason(names),
    ...names.expand(tokens.extractExplicitStreamSeasonNumbers),
  };
  // A conflict does not license retagging a different installment.
  if (seasons.length > 1) return List.unmodifiable(names);
  final season = seasons.firstOrNull;
  final expanded = {...names};
  for (final title in names) {
    if (BangumiTitleMatcher.isMergedTitle(title)) continue;
    final clean = title.contains('【') ? MediaTitleSanitizer.stripSearchDecorations(title) : title;
    if (clean.isNotEmpty) expanded.add(clean);
    final alternatives = AnimeAliasCatalog.aliasesFor(clean, seasonNumber: season);
    expanded.addAll(alternatives);
    if (season != null &&
        season > 1 &&
        alternatives.isEmpty &&
        stripStreamSeasonBaseAlias(title) == null &&
        tokens.extractExplicitStreamSeasonNumbers(title).isEmpty &&
        !MediaTitleSanitizer.hasMovieHint(title)) {
      expanded.add(AnimeAliasCatalog.seasonTitle(title, season));
    }
  }
  return List.unmodifiable(expanded);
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
    this.chapterTargets = const [],
    this.selfReportedFingerprint,
  });

  final int roadIndex;
  final int roadNumber;
  final String roadName;
  final List<String> chapterNames;
  // Only used for duplicate detection. An absent target is never a duplicate.
  final List<String?> chapterTargets;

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
    this.selectedChapterIndex,
    required this.tier,
    required this.matches,
  });

  final int roadIndex;
  final int roadNumber;
  final String roadName;
  final StreamMatchTier tier;
  final List<StreamChapterMatch> matches;
  final bool numberingConflict;
  final int? selectedChapterIndex;

  List<int> get allowedChapterIndexes => <int>[
    for (final match in matches)
      if (match.tier == StreamMatchTier.exactAllowed) match.chapterIndex,
  ];

  int? get uniqueAllowedChapterIndex {
    if (tier != StreamMatchTier.exactAllowed) return null;
    return selectedChapterIndex ?? (allowedChapterIndexes.length == 1 ? allowedChapterIndexes.single : null);
  }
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
  int? confirmedPartNumber,
}) {
  final workTitles = _workTitles(work, confirmedSeasonNumber);
  return List<StreamRoadMatchResult>.unmodifiable(<StreamRoadMatchResult>[
    for (final road in roads)
      _matchRoad(road, work, workTitles, confirmedSeasonNumber: confirmedSeasonNumber, confirmedPartNumber: confirmedPartNumber),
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

final _episodicListing = RegExp(
  r'(?<![a-z])tv(?:版)?(?![a-z])|(?:全|更新至第?)\s*0*(?:[2-9]|[1-9]\d+)\s*[集话話]',
  caseSensitive: false,
);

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
    if (i == 0) {
      seasons.addAll(tokens.workSeasons(canonical));
      final named = AnimeAliasCatalog.seasonNumberFor(raw);
      if (named != null) seasons.add(named);
      kinds.addAll(tokens.detectKinds(canonical));
    }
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
    if (i > 0 && matchedTitleIndex == 0 && matchedStrength == 3) continue;
    if (bestAlias != null &&
        (bestStrength > matchedStrength || (bestStrength == matchedStrength && bestAliasLength > bestMatchedAliasLength))) {
      matchedTitleIndex = i;
      matchedAlias = bestAlias;
      matchedStrength = bestStrength;
      bestMatchedAliasLength = bestAliasLength;
    }
  }
  if (matchedTitleIndex != null && matchedTitleIndex != 0) {
    final alternate = tokens.canonicalTitle(titles[matchedTitleIndex]);
    if (seasons.isEmpty) {
      seasons.addAll(tokens.workSeasons(alternate));
      final named = AnimeAliasCatalog.seasonNumberFor(alternate);
      if (named != null) seasons.add(named);
    }
    if (kinds.isEmpty) kinds.addAll(tokens.detectKinds(alternate));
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
  if (work.year != null && candidate.year != null && (work.year! - candidate.year!).abs() > 1) {
    return reject(StreamMatchReason.yearMismatch);
  }
  if ([candidate.title, titles[matchedTitleIndex], ?candidate.subtitle].any(tokens.isExtra)) {
    return reject(StreamMatchReason.kindMismatch);
  }
  if (seasons.length > 1 || workTitles.seasonConflict) {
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
  final matchedTitle = titles[matchedTitleIndex];
  final markers = tokens.arcs(candidate.title);
  if (markers.isEmpty) markers.addAll(tokens.arcs(matchedTitle));
  final expectedMarkers = tokens.arcs(matchedAlias!);
  if (!setEquals(expectedMarkers, markers)) return reject(StreamMatchReason.segmentMismatch);
  final parts = tokens.workParts(candidate.title);
  if (parts.isEmpty) parts.addAll(tokens.workParts(matchedTitle));
  if (parts.any((n) => n != workTitles.part)) return reject(StreamMatchReason.segmentMismatch);
  final workSeason = workTitles.season;
  if (seasons.isNotEmpty) {
    // A number appended to an already named sequel is not a season
    // designation on the original franchise.
    final parent = stripStreamSeasonBaseAlias(candidate.title);
    if (seasons.single != workSeason ||
        (parent != null && AnimeAliasCatalog.seasonNumberFor(parent) != null)) {
      return reject(StreamMatchReason.seasonMismatch);
    }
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
  if ((work.singleFeature || expectedKind == StreamEpisodeKind.movie) &&
      [candidate.title, ?candidate.subtitle].any(_episodicListing.hasMatch)) {
    return reject(StreamMatchReason.kindMismatch);
  }
  if (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment) {
    if (candidateKind != null) {
      return reject(StreamMatchReason.kindMismatch);
    }
  } else if (candidateKind == null &&
      (expectedKind == StreamEpisodeKind.special ||
          (expectedKind == StreamEpisodeKind.movie && work.singleFeature &&
              (workTitles.movieAliases.isEmpty || workTitles.movieAliases.contains(matchedAlias)))) &&
      matchedStrength == 3) {
    // TV directories also carry labelled specials. Check the chapter below.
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
  if (workTitles.partConflict || (parts.isEmpty && workTitles.part != null)) {
    return StreamSearchMatch(
      index: index,
      tier: StreamMatchTier.ambiguousConfirm,
      reason: workTitles.partConflict ? StreamMatchReason.segmentConflict : StreamMatchReason.segmentUnconfirmed,
      matchedTitleIndex: matchedTitleIndex,
      matchedAlias: matchedAlias,
      strength: matchedStrength * 100,
      parsedSeasonNumber: parsedSeason,
      parsedKind: parsedKind,
    );
  }
  if (seasons.isEmpty && workSeason >= 2) {
    // The bare franchise is also the first season. Do not probe its
    // unnumbered directory as a fallback for a named sequel.
    if (workTitles.namedSeason != null) return reject(StreamMatchReason.seasonMismatch);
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
  int? confirmedPartNumber,
}) {
  final expectedSeason = workTitles.season;
  final roadSeasons = tokens.parseSeasons(tokens.canonicalTitle(road.roadName));
  final scopedSeason = confirmedSeasonNumber == expectedSeason ||
          (roadSeasons.length == 1 && roadSeasons.single == expectedSeason)
      ? expectedSeason
      : confirmedSeasonNumber == null && workTitles.namedSeason != null && work.inferredSeason == null
      ? workTitles.namedSeason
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
  final roadParts = tokens.workParts(road.roadName);
  final part = workTitles.part;
  final scopedPart = part != null && (confirmedPartNumber == part || roadParts.contains(part));
  // A unique exact episode title can identify a merged-season number even
  // when the subject catalogue uses absolute sorts and part-local ordinals.
  final anchorTitles = {
    for (final title in [?work.episodeTitle, ...work.episodeTitleAliases])
      if (tokens.compact(title).length >= 2 && tokens.parseEpisodes(tokens.canonicalTitle(title)).numbers.isEmpty)
        tokens.compact(title),
  };
  final anchors = <int>[];
  if (part != null && anchorTitles.isNotEmpty && !work.numberingConfirmed) {
    for (final name in road.chapterNames) {
      final canonical = tokens.canonicalTitle(name);
      if (!anchorTitles.contains(tokens.chapterBaseCompact(canonical))) continue;
      final number = _unique(tokens.parseEpisodes(canonical).numbers);
      if (number != null && number > 0) anchors.add(number);
    }
  }
  final merged = work.mergedEpisodeNumber ?? (anchors.length == 1 ? anchors.single : null);
  final scopedSpecial =
      work.kind == StreamEpisodeKind.special &&
      work.confirmedSpecialSort &&
      scopedSeason != null &&
      work.episodeNumber != null &&
      work.episodeNumber! > 1 &&
      road.chapterNames.any(
        (name) => tokens.parseEpisodes(tokens.canonicalTitle(name)).numbers.contains(work.episodeNumber! - 1),
      );
  final matches = <StreamChapterMatch>[
    for (var i = 0; i < road.chapterNames.length; i++)
      _matchChapter(
        roadIndex: road.roadIndex,
        chapterIndex: i,
        onlyChapter: road.chapterNames.length == 1,
        rawName: road.chapterNames[i],
        work: work,
        workTitles: workTitles,
        scopedSeason: scopedSeason,
        scopedPart: scopedPart,
        scopedSpecial: scopedSpecial,
        merged: merged,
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
  final missingAnchor =
      part != null &&
      part > 1 &&
      !scopedPart &&
      !work.numberingConfirmed &&
      merged == null &&
      exactMatches.isEmpty &&
      matches.any((m) => m.reason == StreamMatchReason.segmentUnconfirmed || m.reason == StreamMatchReason.episodeNumberMismatch);
  final conflictingNumbers =
      (work.singleFeature && matches.any((m) => (m.parsedEpisodeNumber ?? 1) > 1 && m.parsedKind == null)) ||
      missingAnchor ||
      exactMatches.map((m) => m.parsedEpisodeNumber).toSet().length > 1 ||
      (workTitles.season > 1 &&
          part == null &&
          absolute != null &&
          relative != null &&
          relative > 0 &&
          absolute > relative &&
          numbers.any((n) => n > absolute - relative && numbers.contains(n - (absolute - relative))));
  final conflictingSeason =
      roadSeasons.any((n) => n != expectedSeason) ||
      roadParts.any((n) => n != part) ||
      tokens.isExtra(road.roadName) ||
      workTitles.partConflict ||
      (workTitles.seasonConflict && confirmedSeasonNumber == null);
  final exactCount = exactMatches.length;
  final highest = exactMatches.fold<int>(0, (n, m) => m.strength > n ? m.strength : n);
  final best = exactMatches.where((m) => m.strength == highest);
  final targets = <Object>{
    for (final m in best)
      (m.chapterIndex < road.chapterTargets.length ? road.chapterTargets[m.chapterIndex] : null) ?? m.chapterIndex,
  };
  final uniqueExactMatch = targets.length == 1 ? best.first : null;
  final blockingAmbiguousCount = matches
      .where(
        (match) => match.tier == StreamMatchTier.ambiguousConfirm && !_isNonTargetEpisodeAmbiguity(match, work, uniqueExactMatch),
      )
      .length;
  final tier = conflictingSeason || conflictingNumbers || blockingAmbiguousCount > 0 || targets.length > 1
      ? StreamMatchTier.ambiguousConfirm
      : exactCount > 0
      ? StreamMatchTier.exactAllowed
      : StreamMatchTier.rejected;
  return StreamRoadMatchResult(
    roadIndex: road.roadIndex,
    roadNumber: road.roadNumber,
    numberingConflict: conflictingNumbers,
    selectedChapterIndex: tier == StreamMatchTier.exactAllowed ? uniqueExactMatch?.chapterIndex : null,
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
  required bool onlyChapter,
  required String rawName,
  required StreamEpisodeQuery work,
  required _WorkTitles workTitles,
  int? scopedSeason,
  bool roadSeasonConflict = false,
  required bool scopedPart,
  required bool scopedSpecial,
  required int? merged,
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
  final parts = tokens.workParts(canonical);
  if (parts.any((n) => n != workTitles.part)) return rejected(StreamMatchReason.segmentMismatch);
  if (tokens.isExtra(canonical) ||
      (work.singleFeature && onlyChapter && EpisodeFeatureFilter.isNonMainFeature(canonical))) {
    return rejected(StreamMatchReason.kindMismatch);
  }
  final isSingleFeatureLabel = tokens.isSingleFeatureChapterLabel(canonical) ||
      const {'剧场版', '电影版', 'movie', '抢先版'}.contains(canonical);
  final feature = work.singleFeature &&
      (work.episodeNumber ?? 1) == 1 &&
      (expectedKind == StreamEpisodeKind.movie || expectedKind == StreamEpisodeKind.episode) &&
      (parsedKind == null || parsedKind == StreamEpisodeKind.movie) &&
      !episodes.hasRange &&
      (episodes.numbers.isEmpty
          ? isSingleFeatureLabel ||
              (onlyChapter && parsedKind == null && !_episodicListing.hasMatch(canonical) && !tokens.isCollection(canonical))
          : parsedEpisode == 1 && (tokens.isBareEpisodeNumber(canonical) || tokens.chapterBaseCompact(canonical).isEmpty));
  final numberedSpecial = scopedSpecial && parsedKind == null && parsedEpisode == work.episodeNumber;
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
    if (parsedKind != null && !feature) {
      return rejected(StreamMatchReason.kindMismatch);
    }
  } else if (parsedKind != expectedKind && !feature && !allowSingleFeatureKind && !numberedSpecial) {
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
        if (!allowSingleFeatureEpisode && !feature) {
          ambiguity ??= StreamMatchReason.episodeNumberMissing;
        }
      } else if (workTitles.part != null && !work.numberingConfirmed) {
        final local = parts.isNotEmpty || scopedPart;
        if (parsedNumber != merged &&
            parsedNumber != work.episodeNumber &&
            !(local && parsedNumber == work.seasonEpisodeNumber)) {
          return rejected(StreamMatchReason.episodeNumberMismatch);
        }
        if (!local &&
            workTitles.part! > 1 &&
            parsedNumber != merged &&
            (work.seasonEpisodeNumber == null || parsedNumber == work.seasonEpisodeNumber)) {
          if (merged != null) return rejected(StreamMatchReason.episodeNumberMismatch);
          return ambiguous(StreamMatchReason.segmentUnconfirmed);
        }
      } else if (!_matchesEpisodeNumber(work, workTitles.season, parsedNumber)) {
        return rejected(StreamMatchReason.episodeNumberMismatch);
      }
    } else if (parsedNumber != null && !feature) {
      ambiguity ??= StreamMatchReason.episodeNumberUnspecified;
    } else if (!feature && (expectedKind == StreamEpisodeKind.episode || expectedKind == StreamEpisodeKind.segment)) {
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
  final singleFeatureLabel =
      feature ||
      (expectedKind == StreamEpisodeKind.movie || expectedKind == StreamEpisodeKind.ova) &&
      tokens.isSingleFeatureChapterLabel(canonical);
  final remainder = singleFeatureLabel ? '' : tokens.chapterRemainderCompact(canonical, workTitles.aliasForms);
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
    if (!numberedSpecial &&
        baseCompact.isNotEmpty &&
        !workTitles.byBase.containsKey(baseCompact) &&
        !episodeTitles.contains(baseCompact)) {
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
  _WorkTitles({
    required this.byBase,
    required this.aliases,
    required this.season,
    required this.namedSeason,
    required this.part,
    required this.seasonConflict,
    required this.partConflict,
    required this.movieAliases,
  });
  final List<String> aliases;
  late final aliasForms = tokens.aliasRemovalForms(aliases);
  late final collection = aliases.any(tokens.isCollection);
  late final editions = {for (final alias in aliases) ...tokens.editions(alias)};
  final int? namedSeason;
  final Set<String> movieAliases;
  final int season;
  final int? part;
  final bool seasonConflict, partConflict;

  final Map<String, String> byBase;

  bool get isEmpty => byBase.isEmpty;
}

_WorkTitles _workTitles(StreamEpisodeQuery work, [int? confirmedSeason]) {
  final aliases = expandStreamWorkAliases(work.aliases, seasonNumber: work.seasonNumber);
  final namedSeason = streamNamedSeason(aliases);
  // An inferred feature can drop the movie marker from that title, but
  // an unrelated unmarked translation still needs kind confirmation.
  final movieAliases = <String>{
    if (work._singleFeature == null && work.singleFeature)
      for (final alias in work.aliases.where(MediaTitleSanitizer.hasMovieHint)) ...[
        alias, ...AnimeAliasCatalog.aliasesFor(alias),
      ],
  };
  final byBase = <String, String>{};
  for (final alias in aliases) {
    final trimmed = alias.trim();
    if (trimmed.isEmpty) continue;
    if (BangumiTitleMatcher.isMergedTitle(trimmed)) continue;
    final base = tokens.searchBaseCompact(tokens.canonicalTitle(trimmed));
    if (base.isEmpty) continue;
    if (!byBase.containsKey(base) || tokens.arcs(trimmed).length > tokens.arcs(byBase[base]!).length) {
      byBase[base] = trimmed;
    }
    final stripped = stripStreamSeasonBaseAlias(trimmed);
    if (stripped != null) byBase.putIfAbsent(tokens.searchBaseCompact(tokens.canonicalTitle(stripped)), () => stripped);
  }
  return _WorkTitles(
    byBase: byBase,
    aliases: aliases,
    part: work.inferredPart,
    season: work.inferredSeason ?? namedSeason ?? confirmedSeason ?? 1,
    namedSeason: namedSeason,
    movieAliases: movieAliases,
    seasonConflict: (namedSeason != null && work.inferredSeason != null && namedSeason != work.inferredSeason) ||
        (work.seasonNumber == null && aliases.expand(tokens.extractExplicitStreamSeasonNumbers).toSet().length > 1),
    partConflict: work.partNumber == null && aliases.expand(tokens.workParts).toSet().length > 1,
  );
}

final RegExp _streamSeasonSuffixPattern = RegExp(
  r'(?:[\(（\[【]\s*)?(?:第\s*[0-9零〇一二两三四五六七八九十百]+\s*(?:季|期|部(?:分)?|クール)|'
  r'[ⅡⅢⅣⅤⅱⅲⅳⅴ]|(?<![a-z0-9])(?:III|II|IV|V)|(?:Part|Cour|Vol)[._-]?\s*0*[0-9]{1,2}|'
  r'(?<![a-z])(?:The +)?Final +Season|最[终終]季|完[结結]篇|[前后後]篇|\[\s*re\s*\]|(?<=\s)[1-9]\d?|'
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
