import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';

import '../workspace_library_coordinator.dart' show WorkspaceLibraryCoordinator;
import '../stream_play/management_index.dart' show extractExplicitStreamSeasonNumbers;

export '../playback_orchestrator/playback_launch_intent.dart'
    show StreamPlayIntent, StreamSessionOutcome, StreamSessionResult, StreamSourceMode;

const String kStreamRecentLocatorPrefix = 'vela-stream://';

bool isStreamRecentLocator(String locator) => locator.startsWith(kStreamRecentLocatorPrefix);

String encodeStreamRecentLocator(LogicalEpisodeKey episode) =>
    '$kStreamRecentLocatorPrefix'
    '${Uri.encodeComponent(episode.resolvedSeriesId)}/'
    '${Uri.encodeComponent(episode.episodeKey)}';

({String seriesId, String episodeKey})? parseStreamRecentLocator(String locator) {
  if (!isStreamRecentLocator(locator)) return null;
  final rest = locator.substring(kStreamRecentLocatorPrefix.length);
  if (rest.isEmpty || rest.contains('?') || rest.contains('#')) return null;
  final split = rest.indexOf('/');
  if (split <= 0 || split >= rest.length - 1) return null;
  if (rest.indexOf('/', split + 1) >= 0) return null;
  try {
    final seriesId = Uri.decodeComponent(rest.substring(0, split)).trim();
    final episodeKey = Uri.decodeComponent(rest.substring(split + 1)).trim();
    if (!LogicalEpisodeKey.isValid(seriesId, episodeKey)) return null;
    return (seriesId: seriesId, episodeKey: episodeKey);
  } catch (_) {
    return null;
  }
}

/// A complete alignment supplies the season ordinal for cumulative numbering.
/// An unknown season cannot be used to infer an offset.
int? provisionalResumeNumber(int? season, int? number, int? absolute, int? ordinal) {
  if (number == null || number <= 0 || (absolute ?? number) != number) return null;
  if (ordinal == null || ordinal == number) return number;
  if (season == null || season < 2 || absolute == null || ordinal <= 0 || ordinal > number) return null;
  return ordinal;
}

String provisionalEpisodeKey(String workId, int? season, int episode, {bool movie = false}) {
  final subject = streamWorkSubjectId(workId);
  if (episode <= 0 || movie && episode != 1 ||
      (season != null && season <= 0) ||
      (subject == null && !RegExp(r'^stream:v1:[a-f0-9]{24}$').hasMatch(workId))) {
    throw ArgumentError('Invalid provisional episode');
  }
  final work = subject != null ? 'b$subject' : 'w${workId.substring('stream:v1:'.length)}';
  return 'provisional:v1:$work:s${season ?? 'u'}:${movie ? 'movie' : 'main'}:$episode';
}

({int? season, int number, bool movie})? provisionalEpisode(String series, String key) {
  final match = RegExp(r'^provisional:v1:(b[1-9]\d*|w[0-9a-f]{24}):s(u|[1-9]\d*):(main|movie):([1-9]\d*)$')
      .firstMatch(key);
  if (match == null) return null;
  final owner = match[1]!;
  final expected = owner.startsWith('b')
      ? 'bangumi:${owner.substring(1)}'
      : 'stream:v1:${owner.substring(1)}';
  final movie = match[3] == 'movie';
  final n = int.tryParse(match[4]!);
  if (movie && n != 1) return null;
  final season = int.tryParse(match[2]!);
  if (series != expected || n == null || (season == null && match[2] != 'u')) return null;
  return (season: season, number: n, movie: movie);
}

int? streamWorkSubjectId(String workId) {
  final match = RegExp(r'^bangumi:([1-9]\d*)$').firstMatch(workId);
  return int.tryParse(match?[1] ?? '');
}

String? streamWorkTitle(Object? value) {
  if (value is! String) return null;
  final name = value.trim();
  if (name.isEmpty || name == '在线番剧' || name == '未命名作品' ||
      RegExp(r'^Bangumi #\d+$').hasMatch(name)) {
    return null;
  }
  return name;
}

String? streamSubjectTitle(BangumiSubjectCandidate subject) =>
    streamWorkTitle(subject.nameCn) ?? streamWorkTitle(subject.name);

/// Stream history uses the existing JSON slots for work and episode.
/// A legacy displayTitle alone is never evidence of the work name.
extension StreamRecentTitles on RecentWatchEntry {
  /// Require independent work and chapter keys before automatic repair.
  int? get streamSubjectId {
    final parsed = parseStreamRecentLocator(locator);
    if (parsed == null || parsed.episodeKey != episodeKey) return null;
    final id = streamWorkSubjectId(parsed.seriesId);
    if (id == null || (bangumiSubjectId != null && bangumiSubjectId != id)) return null;
    final chapter = RegExp(r'^bangumi:([1-9]\d*):ep:([1-9]\d*)$').firstMatch(episodeKey);
    if (chapter == null || chapter[1] != '$id' || int.tryParse(chapter[2]!) == null) return null;
    final key = seriesKey?.trim() ?? '';
    if (key.startsWith('bangumi:') && key != parsed.seriesId) return null;
    if (int.tryParse(key) != null && key != '$id') return null;
    return id;
  }

  // Older routes used opaque chapter keys. They can be opened as saved,
  // but never establish a Bangumi identity for metadata recovery.
  bool get hasStreamIdentityConflict {
    final parsed = parseStreamRecentLocator(locator);
    if (parsed == null || parsed.episodeKey != episodeKey) return true;
    if (episodeKey.startsWith('provisional:')) {
      final ep = provisionalEpisode(parsed.seriesId, episodeKey);
      if (ep == null ||
          (episodeNumber != null && episodeNumber != ep.number) ||
          (bangumiSubjectId != null && streamWorkSubjectId(parsed.seriesId) != bangumiSubjectId)) {
        return true;
      }
    }
    if (episodeKey.startsWith('bangumi:')) return streamSubjectId == null;
    final id = streamWorkSubjectId(parsed.seriesId);
    return id != null && bangumiSubjectId != null && bangumiSubjectId != id;
  }

  bool get hasSweepRejection => rejectedBangumiSubjectId != null &&
      rejectedBangumiSubjectId == streamSubjectId &&
      failureReason == 'no_confident_bangumi_match';

  StreamWatchTitles get streamTitles => StreamWatchTitles(
    seriesTitle: streamWorkTitle(bangumiChineseTitle),
    episodeTitle: displayTitle,
  );

  String? get seriesTitle => streamTitles.seriesTitle;
  String get episodeTitle => streamTitles.episodeTitle;

  BangumiSubjectCandidate streamSubject(int subjectId, {String? coverUrl}) {
    final title = seriesTitle ?? '';
    return BangumiSubjectCandidate(
      id: subjectId, name: title, nameCn: title, coverUrl: coverUrl,
    );
  }
}

BangumiSubjectCandidate resolveStreamSubject(
  BangumiSubjectCandidate subject,
  BangumiSubjectDetail? detail, {
  int? minimumEpisodeCount,
}) {
  if (detail?.subjectId != subject.id || subject.id <= 0) detail = null;
  var total = subject.episodeCount;
  if (detail != null && detail.eps > (total ?? 0)) total = detail.eps;
  if ((minimumEpisodeCount ?? 0) > (total ?? 0)) total = minimumEpisodeCount;
  if (detail == null && total == subject.episodeCount) return subject;
  final original = streamWorkTitle(detail?.name) ?? '';
  final chinese = streamWorkTitle(detail?.nameCn) ?? '';
  final hasName = original.isNotEmpty || chinese.isNotEmpty;
  return BangumiSubjectCandidate(
    id: subject.id,
    name: hasName ? (original.isEmpty ? chinese : original) : subject.name,
    nameCn: hasName ? chinese : subject.nameCn,
    type: subject.type,
    episodeCount: total,
    aliases: List.unmodifiable({...?detail?.aliases, ...subject.aliases}),
    coverUrl: detail?.coverUrl ?? subject.coverUrl,
    score: subject.score,
    rank: subject.rank,
  );
}

String streamWorkChapterKey(int subjectId, int episodeId) =>
    'bangumi:$subjectId:ep:$episodeId';

int? streamSubjectSeason(BangumiSubjectCandidate subject, [
  BangumiSubjectDetail? detail,
  Iterable<BangumiEpisodeEntry> episodes = const [],
  StreamSeasonRelations? relations,
]) {
  final primary = [subject.name, subject.nameCn, ?detail?.name, ?detail?.nameCn];
  for (final titles in [
    primary,
    [...subject.aliases, ...?detail?.aliases],
  ]) {
    final hints = titles.expand(extractExplicitStreamSeasonNumbers).where((n) => n > 0).toSet();
    if (hints.isNotEmpty) return hints.length == 1 ? hints.single : null;
  }
  if (relations?.hasPrequel == true || detail?.isMovie == true) return null;
  final sequel = RegExp(
    r'[续續続][集篇作編编]|^続|[后後]篇|最[终終]季|完[结結]篇|[Ⅱ-Ⅻ]|(?:part|cour|vol)[. _-]*[0-9]|部分|クール'
    r'|\b(?:sequel|after story|final season|ii|iii|iv|v)\b',
    caseSensitive: false,
  );
  if ([...primary, ...subject.aliases, ...?detail?.aliases].any(sequel.hasMatch)) {
    return null;
  }
  final regular = episodes.where((e) => e.type == 0);
  return regular.any((e) => e.rawSort == 1) &&
          regular.every((e) => e.rawSort >= 1)
      ? 1
      : null;
}

String? streamSubjectYear(BangumiSubjectDetail? detail) =>
    RegExp(r'^([1-9]\d{3})(?:-|$)').firstMatch(detail?.date.trim() ?? '')?.group(1);

/// Carries completeness through the existing list-based loader contract.
/// A bare list has no page evidence and only allows direct matches.
final class PlaybackEpisodeCatalog extends UnmodifiableListView<BangumiEpisodeEntry> {
  PlaybackEpisodeCatalog(List<BangumiEpisodeEntry> episodes, {
    required int? season,
    bool complete = false,
    this.subject,
    this.year,
    this.relations,
  }) : alignment = EpisodeAlignment(
    catalog: episodes.map((e) => (externalEpisodeId: e.externalId, rawSort: e.rawSort, kind: e.type)),
    isCatalogComplete: complete,
    targetSeasonNumber: season,
  ), super(List<BangumiEpisodeEntry>.unmodifiable(episodes));

  factory PlaybackEpisodeCatalog.fromCatalog(BangumiEpisodeCatalog? catalog, {
    required int subjectId, required int? season,
    BangumiSubjectCandidate? subject,
    String? year,
    StreamSeasonRelations? relations,
  }) {
    final valid = catalog != null && catalog.subjectId == subjectId;
    return PlaybackEpisodeCatalog(valid ? catalog.episodes : const [],
      season: season,
      subject: subject,
      year: year,
      relations: relations,
      complete: valid && catalog.isComplete && catalog.issue == null &&
          (catalog.expectedTotal == null || catalog.expectedTotal == catalog.episodes.length),
    );
  }

  final EpisodeAlignment alignment;
  final BangumiSubjectCandidate? subject;
  final String? year;
  final StreamSeasonRelations? relations;

  String? verifiedYear(int? id) {
    if (id == null || id <= 0 || subject?.id != id) return null;
    final value = year;
    return value != null && RegExp(r'^[1-9][0-9]{3}$').hasMatch(value) ? value : null;
  }

  // Row completeness describes pagination. It cannot override a larger
  // subject total, or establish a new release year for the same ID.
  PlaybackEpisodeCatalog withEvidence({
    required BangumiSubjectCandidate candidate,
    required String? confirmedYear,
    required StreamSeasonRelations? links,
  }) {
    if (identical(candidate, subject) && confirmedYear == year && links == relations) {
      return this;
    }
    return PlaybackEpisodeCatalog(this,
      season: alignment.targetSeasonNumber, complete: alignment.catalogComplete,
      subject: candidate, year: confirmedYear, relations: links,
    );
  }
}
final class _EffectiveBinding {
  const _EffectiveBinding({this.subjectId, this.ambiguous = false});

  final int? subjectId;
  final bool ambiguous;
}

final class SubjectLocalState {
  SubjectLocalState({
    required this.rootId,
    required this.engine,
    required this.episodes,
    required this.sourcesByEpisode,
    required this.facts,
    required this.endpointsById,
  }) : episodesByKey = <String, LibraryEpisodeRecord>{
         for (final episode in episodes) episode.episodeKey: episode,
       };

  final String rootId;
  final IdentityResolutionEngine engine;
  final List<LibraryEpisodeRecord> episodes;
  final Map<String, List<SourceItemRef>> sourcesByEpisode;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Map<String, MediaSourceEndpoint> endpointsById;
  final Map<String, LibraryEpisodeRecord> episodesByKey;
}

Future<List<SubjectLocalState>> readSubjectStates(
  LibraryCatalogSnapshot view,
  int subjectId,
  PlaybackEpisodeCatalog catalog,
) async {
  final overrides = await view.overrides();
  final engine = IdentityResolutionEngine(overrides);
  final allSeries = await view.series();
  final manualBindings = await view.manualBangumiBindings();
  final allSources = await view.sourceItems();

  final membersByRoot = <String, List<LibrarySeriesRecord>>{};
  for (final series in allSeries) {
    final root = engine.resolveSeries(series.canonicalId);
    (membersByRoot[root] ??= <LibrarySeriesRecord>[]).add(series);
  }
  final sourcesByRoot = <String, List<SourceItemRef>>{};
  for (final source in allSources) {
    final root = engine.resolve(source);
    if (root == null) continue;
    (sourcesByRoot[root] ??= <SourceItemRef>[]).add(source);
  }

  final season = catalog.alignment.targetSeasonNumber;
  final direct = <String>[];
  final linked = <String>[];
  final unbound = <String>[];
  for (final entry in membersByRoot.entries) {
    final binding = _resolveEffectiveBinding(
      rootId: entry.key,
      members: entry.value,
      sources: sourcesByRoot[entry.key] ?? const <SourceItemRef>[],
      manualBindings: manualBindings,
    );
    if (binding.ambiguous) continue;
    if (binding.subjectId == subjectId) {
      direct.add(entry.key);
    } else if (season != null && catalog.relations?.ids.contains(binding.subjectId) == true) {
      linked.add(entry.key);
    } else if (season != null && binding.subjectId == null &&
        catalog.subject != null && entry.value.every((m) =>
            (m.externalIds['bangumi'] ?? '').trim().isEmpty)) {
      unbound.add(entry.key);
    }
  }
  Future<List<LibraryEpisodeRecord>> readEpisodes(String root) async {
    final memberIds = {
      for (final member in membersByRoot[root]!) member.canonicalId,
      root,
    };
    final rawEpisodes = <LibraryEpisodeRecord>[];
    for (final id in memberIds) {
      rawEpisodes.addAll(await view.episodes(id));
    }
    return WorkspaceLibraryCoordinator.projectMergedEpisodes(root, rawEpisodes);
  }

  final matches = <String, List<LibraryEpisodeRecord>>{
    for (final root in direct) root: await readEpisodes(root),
  };
  bool regular(LibraryEpisodeRecord e) =>
      !isSpecialLocalEpisode(e) && LogicalEpisodeKey.isValid(e.seriesCanonicalId, e.episodeKey);
  bool hasSeason(List<LibraryEpisodeRecord> rows) =>
      rows.any((e) => regular(e) && localSeasonOf(e) == season);

  if (season != null && !matches.values.any(hasSeason)) {
    for (final (roots, byTitle) in [(linked, false), (unbound, true)]) {
      final candidates = <String, List<LibraryEpisodeRecord>>{};
      for (final root in roots) {
        if (byTitle && !_matchesTitle(membersByRoot[root]!, catalog)) continue;
        final rows = await readEpisodes(root);
        if (!hasSeason(rows)) continue;
        if (!byTitle && !rows.where(regular).map(localSeasonOf).whereType<int>()
            .any((s) => s > 0 && s != season)) {
          continue;
        }
        candidates[root] = rows.where((e) => localSeasonOf(e) == season).toList();
        if (candidates.length > 1) return const [];
      }
      if (candidates.isNotEmpty) {
        matches..clear()..addAll(candidates);
        break;
      }
    }
  }
  if (matches.isEmpty) return const [];
  final endpoints = await view.endpoints();
  final states = <SubjectLocalState>[];
  for (final entry in matches.entries) {
    final root = entry.key;
    final episodes = entry.value;
    final projectedSources = <SourceItemRef>[
      for (final source in sourcesByRoot[root] ?? const <SourceItemRef>[])
        if (source.episodeKey != null &&
            LogicalEpisodeKey.isValid(root, source.episodeKey!))
          source,
    ]..sort(compareLocalSources);
    final sourcesByEpisode = <String, List<SourceItemRef>>{};
    for (final source in projectedSources) {
      (sourcesByEpisode[source.episodeKey!] ??= <SourceItemRef>[]).add(source);
    }
    final facts = await view.factsForKeys(
      projectedSources.map((source) => source.key),
    );
    states.add(
      SubjectLocalState(
        rootId: root,
        engine: engine,
        episodes: episodes,
        sourcesByEpisode: sourcesByEpisode,
        facts: facts,
        endpointsById: <String, MediaSourceEndpoint>{
          for (final endpoint in endpoints) endpoint.endpointId: endpoint,
        },
      ),
    );
  }
  return states;
}

int? localSeasonOf(LibraryEpisodeRecord e) => e.seasonNumber ??
    int.tryParse(RegExp(r'^s(\d+)e\d+$', caseSensitive: false)
        .firstMatch(e.episodeKey)?[1] ?? '');

final _titleYear = RegExp(r'(?<!\d)(?:19|20)\d{2}(?!\d)');

bool _matchesTitle(List<LibrarySeriesRecord> members, PlaybackEpisodeCatalog catalog) {
  final season = catalog.alignment.targetSeasonNumber;
  final titles = <String>{};
  for (final member in members) {
    final names = [member.displayTitle, ?member.originalTitle,
      for (final e in member.externalIds.entries)
        if (e.key.toLowerCase().startsWith('alias')) e.value];
    for (final value in [...names, ?member.externalIds['year']]) {
      if (_titleYear.allMatches(value).any((m) => m[0] != catalog.year)) return false;
    }
    titles.addAll(names);
  }
  return titles.any((title) {
    final hint = MediaTitleSanitizer.extractSeasonHint(title);
    if (hint != null && hint != season) return false;
    return BangumiTitleMatcher.scoreCandidate(
      cleanQuery: title, candidate: catalog.subject!, querySeasonNumber: season,
    ) >= .94;
  });
}

_EffectiveBinding _resolveEffectiveBinding({
  required String rootId,
  required List<LibrarySeriesRecord> members,
  required List<SourceItemRef> sources,
  required Map<String, ManualBangumiSeriesBinding> manualBindings,
}) {
  final memberIds = <String>{
    rootId,
    ...members.map((series) => series.canonicalId),
  };
  final direct = <ManualBangumiSeriesBinding>[];
  for (final id in memberIds) {
    for (final key in <String>['series:$id', id]) {
      final binding = manualBindings[key];
      if (binding != null) direct.add(binding);
    }
  }
  if (direct.isNotEmpty) {
    final ids = <int>{};
    for (final binding in direct) {
      if (binding.bangumiSubjectId <= 0) {
        return const _EffectiveBinding(ambiguous: true);
      }
      ids.add(binding.bangumiSubjectId);
    }
    return ids.length == 1
        ? _EffectiveBinding(subjectId: ids.single)
        : const _EffectiveBinding(ambiguous: true);
  }

  final legacyKeys = <String>{};
  final locators = <String>[
    for (final source in sources)
      if (source.kind == MediaSourceKind.localFile &&
          source.locator != null &&
          source.locator!.trim().isNotEmpty)
        source.locator!.trim(),
  ]..sort();
  for (final locator in locators) {
    legacyKeys.addAll(
      ManualBangumiSeriesBinding.candidateScopeKeys(
        seriesFolderKey: _seriesFolderKeyForLocator(locator),
        fallbackLocatorKey: locator,
      ),
    );
  }
  final titles = <String>{
    for (final member in members)
      if (member.displayTitle.trim().isNotEmpty) member.displayTitle.trim(),
  }.toList()..sort();
  for (final title in titles) {
    legacyKeys.addAll(
      ManualBangumiSeriesBinding.candidateScopeKeys(
        normalizedSeriesTitle: title,
      ),
    );
  }
  final legacy = <ManualBangumiSeriesBinding>[];
  for (final key in legacyKeys) {
    final binding = manualBindings[key];
    if (binding != null) legacy.add(binding);
  }
  if (legacy.isNotEmpty) {
    final ids = <int>{};
    for (final binding in legacy) {
      if (binding.bangumiSubjectId <= 0) {
        return const _EffectiveBinding(ambiguous: true);
      }
      ids.add(binding.bangumiSubjectId);
    }
    return ids.length == 1
        ? _EffectiveBinding(subjectId: ids.single)
        : const _EffectiveBinding(ambiguous: true);
  }

  final confirmed = <int>{};
  for (final member in members) {
    final raw = member.externalIds['bangumi']?.trim();
    if (raw == null || raw.isEmpty) continue;
    final parsed = int.tryParse(raw);
    if (parsed != null && parsed > 0) confirmed.add(parsed);
  }
  if (confirmed.length == 1) {
    return _EffectiveBinding(subjectId: confirmed.single);
  }
  if (confirmed.length > 1) return const _EffectiveBinding(ambiguous: true);
  return const _EffectiveBinding();
}

bool isSpecialLocalEpisode(LibraryEpisodeRecord episode) {
  final key = episode.episodeKey;
  return key.startsWith('sp_') || key.startsWith('sp-');
}

int compareLocalSources(SourceItemRef a, SourceItemRef b) {
  final endpoint = a.endpointId.compareTo(b.endpointId);
  return endpoint != 0
      ? endpoint
      : a.providerItemId.compareTo(b.providerItemId);
}

String? _seriesFolderKeyForLocator(String rawPath) {
  final normalized = rawPath.trim().replaceAll('\\', '/');
  if (normalized.isEmpty || normalized.contains('://')) return null;
  final separator = normalized.lastIndexOf('/');
  if (separator <= 0) return null;
  final directory = normalized.substring(0, separator);
  if (directory.isEmpty || directory == '.' || directory == normalized) {
    return null;
  }
  return directory.toLowerCase();
}

@immutable
class PlaybackRouteViewData {
  const PlaybackRouteViewData({
    required this.routeId,
    required this.label,
    this.detailLabel,
    this.available = true,
  });

  final String routeId;
  final String label;
  final String? detailLabel;
  final bool available;

  String get displayLabel {
    final detail = detailLabel?.trim();
    return detail == null || detail.isEmpty ? label : '$label · $detail';
  }
}

@immutable
class PlaybackSourceViewData {
  const PlaybackSourceViewData({
    required this.sourceId,
    required this.displayName,
    this.detailLabel,
    this.isLocal = false,
    this.availability = SourceItemAvailability.available,
    this.routes = const <PlaybackRouteViewData>[],
  });

  final String sourceId;
  final String displayName;
  final String? detailLabel;
  final bool isLocal;
  final SourceItemAvailability availability;
  final List<PlaybackRouteViewData> routes;

  bool get isPlayable => availability == SourceItemAvailability.available;

  List<PlaybackRouteViewData> get effectiveRoutes => routes.isEmpty
      ? const <PlaybackRouteViewData>[
          PlaybackRouteViewData(routeId: 'default', label: '默认线路'),
        ]
      : routes;

  String get availabilityLabel => switch (availability) {
    SourceItemAvailability.available => '可用',
    SourceItemAvailability.offline => '离线',
    SourceItemAvailability.missing => '缺失',
    SourceItemAvailability.authenticationRequired => '需要认证',
    SourceItemAvailability.disabled => '已禁用',
    SourceItemAvailability.unknown => '待检测',
  };
}
