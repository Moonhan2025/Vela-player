import 'dart:async';
import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../app/workspace_library_coordinator.dart';
import '../../media/bangumi_search_client.dart';
import '../../media/bangumi_discovery_cache.dart';
import '../../quality/network_settings.dart';
import 'stream_discovery_binding.dart';
import 'work_detail_view.dart';

final class StreamLocalPlaybackTarget {
  const StreamLocalPlaybackTarget({
    required this.logicalEpisodeKey,
    required this.source,
  });

  final LogicalEpisodeKey logicalEpisodeKey;
  final SourceItemRef source;
}

/// Read-only binding from existing library snapshots to F3 local chapters and
/// back to the real [LogicalEpisodeKey] / [SourceItemRef]. No scanning, no
/// second database and no durable state beyond the caller's repository.
final class StreamLocalBinding {
  StreamLocalBinding({required WorkspaceLibraryCoordinator workspaceLibrary})
    : _repositoryResolver = workspaceLibrary.ensureRepository,
      _catalogs = _byOwner[workspaceLibrary] ??= {};

  StreamLocalBinding.repository(LibraryCatalogRepository repository)
    : _repositoryResolver = (() async => repository),
      _catalogs = _byOwner[repository] ??= {};

  final Future<LibraryCatalogRepository?> Function() _repositoryResolver;

  StreamWorkLocalChaptersLoader get localChaptersLoader => projectLocalChapters;

  // Keep only the catalogue evidence. Binding, overrides and availability
  // must be read again at playback time.
  // The shell rebuilds the binding on playback return. Scope evidence to
  // the library lifetime, never to a process-wide Bangumi ID.
  static final _byOwner = Expando<Map<int, ((String, int), StreamEpisodeCatalog)>>();
  final Map<int, ((String, int), StreamEpisodeCatalog)> _catalogs;
  (String, int) get _scope => (
    '${VelaNetworkSettingsStore.instance.bangumiScopeRevision}:'
    '${VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl}:'
    '${VelaNetworkSettingsStore.instance.value.effectiveBangumiBaseUrl}',
    BangumiDiscoveryCache.instance.generation,
  );

  StreamEpisodeCatalog? cachedCatalog(int subjectId) {
    final entry = _catalogs[subjectId];
    if (entry == null || entry.$1 != _scope) return null;
    final cached = entry.$2;
    return cached.subject == null || cached.subject?.id == subjectId ? cached : null;
  }

  BangumiSubjectCandidate resolveSubject(
    BangumiSubjectCandidate subject, BangumiSubjectDetail? detail,
  ) => resolveStreamSubject(subject, detail,
      minimumEpisodeCount: cachedCatalog(subject.id)?.subject?.episodeCount);

  static String? verifiedYear(StreamEpisodeCatalog? catalog, int? subjectId) =>
      catalog?.verifiedYear(subjectId);

  StreamEpisodeCatalog _context(int id, StreamEpisodeCatalog incoming, [BangumiSubjectCandidate? search]) {
    final saved = cachedCatalog(id);
    if (incoming.subject != null && incoming.subject!.id != id) return incoming;
    var rows = incoming;
    // Recents have only a bare episode snapshot. Preserve detail evidence
    // for reverse lookup, including season links and absolute numbering.
    if (saved != null && saved.isNotEmpty && (incoming.isEmpty ||
        (incoming.subject == null && saved.subject != null) ||
        (!incoming.alignment.catalogComplete && saved.alignment.catalogComplete))) {
      final keys = {for (final e in saved) e.externalId: (e.rawSort, e.type)};
      if (incoming.every((e) => keys[e.externalId] == (e.rawSort, e.type))) {
        rows = saved;
      }
    }
    final previousTotal = saved?.subject?.episodeCount ?? 0;
    final searchTotal = search?.episodeCount ?? 0;
    final candidate = incoming.subject ?? saved?.subject ?? (searchTotal > 0 ? search : null);
    if (candidate == null) return rows;
    return rows.withEvidence(
      candidate: resolveStreamSubject(candidate, null,
          minimumEpisodeCount: searchTotal > previousTotal ? searchTotal : previousTotal),
      confirmedYear: saved?.verifiedYear(id) ?? incoming.verifiedYear(id),
      links: incoming.relations ?? saved?.relations,
    );
  }

  Future<List<WorkChapterViewData>> projectLocalChapters(
    BangumiSubjectCandidate subject,
    List<BangumiEpisodeEntry> catalog,
    Future<void>? abortTrigger, {
    bool Function()? current,
  }) async {
    if (current?.call() == false) return const [];
    final incoming = catalog is StreamEpisodeCatalog
        ? catalog
        : StreamEpisodeCatalog(catalog, season: streamSubjectSeason(subject));
    if (incoming.subject != null && incoming.subject!.id != subject.id) return const [];
    final scope = _scope;
    final context = _context(subject.id, incoming, subject);
    final projection = await _readProjection(
      subject.id,
      context,
      abortTrigger,
      includeViews: true,
    );
    if (projection == null) return const [];
    // Recheck after the async snapshot in case a richer load won the race.
    if (scope != _scope || current?.call() == false) return const [];
    _catalogs[subject.id] = (scope, _context(subject.id, incoming, subject));
    return projection.chapters;
  }

  Future<_LocalProjection?> _readProjection(
    int subjectId,
    StreamEpisodeCatalog catalog,
    Future<void>? abortTrigger, {
    bool includeViews = false,
  }) async {
    final probe = _LocalAbortProbe(abortTrigger);
    if (await probe.settled()) return null;
    final repository = await _repositoryResolver();
    if (repository == null) return null;
    final states = await repository.readCatalogSnapshot(
      (view) => _readSubjectStates(view, subjectId, catalog),
    );
    if (await probe.settled()) return null;
    return _buildLocalChapters(
      subjectId,
      catalog,
      states,
      includeViews: includeViews,
    );
  }

  Future<Map<(String, String), StreamLocalPlaybackTarget>> playbackTargets(
    int subjectId, {
    StreamEpisodeCatalog? catalog,
    Future<void>? abortTrigger,
  }) async {
    final context = catalog == null ? cachedCatalog(subjectId) : _context(subjectId, catalog);
    if (context == null) return const {};
    final projection = await _readProjection(subjectId, context, abortTrigger);
    return projection?.targets ?? const {};
  }

  int? targetSeason(int subjectId) => cachedCatalog(subjectId)?.alignment.targetSeasonNumber;

  Future<StreamLocalPlaybackTarget?> resolvePlaybackTarget({
    required int subjectId,
    required String chapterKey,
    String? sourceId,
    String? routeId,
    Future<void>? abortTrigger,
  }) async {
    if (sourceId == null &&
        routeId == null &&
        !chapterKey.startsWith('local:')) {
      return null;
    }
    final targets = await playbackTargets(
      subjectId,
      abortTrigger: abortTrigger,
    );
    for (final entry in targets.entries) {
      if (entry.key.$1 != chapterKey ||
          (sourceId != null && sourceId != entry.key.$2)) {
        continue;
      }
      if (routeId != null &&
          routeId !=
              _encodeRouteToken(
                chapterKey: chapterKey,
                logicalKey: entry.value.logicalEpisodeKey,
              )) {
        continue;
      }
      return entry.value;
    }
    return null;
  }
}

typedef _LocalProjection = ({
  List<WorkChapterViewData> chapters,
  Map<(String, String), StreamLocalPlaybackTarget> targets,
});

final class _LocalAbortProbe {
  _LocalAbortProbe(Future<void>? trigger) : _trigger = trigger {
    trigger?.then((_) => _cancelled = true);
  }

  final Future<void>? _trigger;
  bool _cancelled = false;

  Future<bool> settled() async {
    if (_trigger == null) return false;
    if (_cancelled) return true;
    await Future<void>.microtask(() {});
    return _cancelled;
  }
}

final class _EffectiveBinding {
  const _EffectiveBinding({this.subjectId, this.ambiguous = false});

  final int? subjectId;
  final bool ambiguous;
}

final class _SubjectLocalState {
  _SubjectLocalState({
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

Future<List<_SubjectLocalState>> _readSubjectStates(
  LibraryCatalogSnapshot view,
  int subjectId,
  StreamEpisodeCatalog catalog,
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
      !_isSpecialLocalEpisode(e) && LogicalEpisodeKey.isValid(e.seriesCanonicalId, e.episodeKey);
  bool hasSeason(List<LibraryEpisodeRecord> rows) =>
      rows.any((e) => regular(e) && _seasonOf(e) == season);

  if (season != null && !matches.values.any(hasSeason)) {
    for (final (roots, byTitle) in [(linked, false), (unbound, true)]) {
      final candidates = <String, List<LibraryEpisodeRecord>>{};
      for (final root in roots) {
        if (byTitle && !_matchesTitle(membersByRoot[root]!, catalog)) continue;
        final rows = await readEpisodes(root);
        if (!hasSeason(rows)) continue;
        if (!byTitle && !rows.where(regular).map(_seasonOf).whereType<int>()
            .any((s) => s > 0 && s != season)) {
          continue;
        }
        candidates[root] = rows.where((e) => _seasonOf(e) == season).toList();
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
  final states = <_SubjectLocalState>[];
  for (final entry in matches.entries) {
    final root = entry.key;
    final episodes = entry.value;
    final projectedSources = <SourceItemRef>[
      for (final source in sourcesByRoot[root] ?? const <SourceItemRef>[])
        if (source.episodeKey != null &&
            LogicalEpisodeKey.isValid(root, source.episodeKey!))
          source,
    ]..sort(_compareSources);
    final sourcesByEpisode = <String, List<SourceItemRef>>{};
    for (final source in projectedSources) {
      (sourcesByEpisode[source.episodeKey!] ??= <SourceItemRef>[]).add(source);
    }
    final facts = await view.factsForKeys(
      projectedSources.map((source) => source.key),
    );
    states.add(
      _SubjectLocalState(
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

int? _seasonOf(LibraryEpisodeRecord e) => e.seasonNumber ??
    int.tryParse(RegExp(r'^s(\d+)e\d+$', caseSensitive: false)
        .firstMatch(e.episodeKey)?[1] ?? '');

final _titleYear = RegExp(r'(?<!\d)(?:19|20)\d{2}(?!\d)');

bool _matchesTitle(List<LibrarySeriesRecord> members, StreamEpisodeCatalog catalog) {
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

_LocalProjection _buildLocalChapters(
  int subjectId,
  StreamEpisodeCatalog catalog,
  List<_SubjectLocalState> states, {
  required bool includeViews,
}) {
  final byRoot = {for (final state in states) state.rootId: state};
  final matches = catalog.alignment.match<LogicalEpisodeKey>([
    for (final state in states)
      for (final e in state.episodes)
        if (LogicalEpisodeKey.isValid(state.rootId, e.episodeKey))
          (
            episodeKey: LogicalEpisodeKey(state.rootId, e.episodeKey),
            seasonNumber: _seasonOf(e),
            episodeNumber: e.episodeNumber,
            isSpecial: _isSpecialLocalEpisode(e),
          ),
  ]);
  final chapters = <WorkChapterViewData>[];
  final targets = <(String, String), StreamLocalPlaybackTarget>{};
  LibraryEpisodeRecord record(LogicalEpisodeKey key) =>
      byRoot[key.resolvedSeriesId]!.episodesByKey[key.episodeKey]!;

  void append(String chapterKey, List<LogicalEpisodeKey> keys) {
    final views = <WorkChapterViewData>[];
    for (final key in keys) {
      final state = byRoot[key.resolvedSeriesId]!;
      final sources = _orderedEpisodeSources(
        state,
        key,
        state.sourcesByEpisode[key.episodeKey] ?? const [],
      );
      for (final source in sources) {
        if (!_isUsableSource(state, source)) continue;
        targets[(chapterKey, _encodeSourceKey(source.key))] =
            StreamLocalPlaybackTarget(logicalEpisodeKey: key, source: source);
      }
      if (!includeViews) continue;
      views.add(
        _chapterView(
          state: state,
          episode: record(key),
          chapterKey: chapterKey,
          logicalKey: key,
          sources: sources,
        ),
      );
    }
    if (!includeViews) return;
    final preferred =
        views.where((v) => v.preferredSourceId != null).firstOrNull ??
        views.first;
    chapters.add(
      preferred.copyWith(sources: views.expand((v) => v.sources).toList()),
    );
  }

  for (final row in catalog) {
    final keys = matches.byExternalId[row.externalId];
    if (keys != null) {
      append(streamWorkChapterKey(subjectId, row.externalId), keys);
    }
  }
  final extras = matches.extras.toList()
    ..sort((a, b) => _compareLocalExtras(record(a), record(b)));
  for (final key in extras) {
    append(_encodeLocalChapterKey(subjectId, key), [key]);
  }
  return (chapters: chapters, targets: targets);
}

WorkChapterViewData _chapterView({
  required _SubjectLocalState state,
  required LibraryEpisodeRecord episode,
  required String chapterKey,
  required LogicalEpisodeKey logicalKey,
  required List<SourceItemRef> sources,
}) {
  final route = _encodeRouteToken(
    chapterKey: chapterKey,
    logicalKey: logicalKey,
  );
  final sourceViews = [
    for (final source in sources) _sourceView(state, source, route),
  ];
  WorkPlaySourceViewData? preferred;
  for (final view in sourceViews) {
    if (view.availability == SourceItemAvailability.available &&
        view.routes.any((route) => route.available)) {
      preferred = view;
      break;
    }
  }
  final special = _isSpecialLocalEpisode(episode);
  final title = episode.title.trim();
  return WorkChapterViewData(
    chapterKey: chapterKey,
    title: title.isNotEmpty ? title : (special ? '特典' : '正片'),
    episodeNumber: episode.episodeNumber,
    seasonNumber: episode.seasonNumber,
    kind: special ? WorkChapterKind.special : WorkChapterKind.main,
    durationLabel: episode.durationMs > 0
        ? formatWorkTime(episode.durationMs)
        : null,
    progress: episode.durationMs > 0 && episode.lastPositionMs > 0
        ? (episode.lastPositionMs / episode.durationMs).clamp(0.0, 1.0)
        : null,
    completed: episode.completed,
    isCurrent: false,
    preferredSourceId: preferred?.sourceId,
    preferredRouteId: preferred == null || preferred.routes.isEmpty
        ? null
        : preferred.routes.first.routeId,
    sources: sourceViews,
  );
}

WorkPlaySourceViewData _sourceView(
  _SubjectLocalState state,
  SourceItemRef source,
  String routeToken,
) {
  final endpoint = state.endpointsById[source.endpointId];
  final fact = state.facts[source.key];
  var availability = fact?.availability ?? SourceItemAvailability.unknown;
  if (endpoint == null) {
    availability = SourceItemAvailability.missing;
  } else if (!endpoint.enabled) {
    availability = SourceItemAvailability.disabled;
  }
  final endpointName = endpoint?.displayName.trim() ?? '';
  final isLocal = source.kind == MediaSourceKind.localFile;
  final displayName = endpointName.isNotEmpty
      ? endpointName
      : (isLocal ? '本地文件' : '媒体来源');
  final claims = isLocal && source.locator != null
      ? MediaTitleSanitizer.parseFilename(source.locator!)
      : null;
  final group = RegExp(r'^\[([^\[\]/\:]{1,32})\]')
      .firstMatch(claims?.rawFileName ?? '')?[1];
  final labels = <String>{
    ?group,
    ?claims?.claimedResolution,
    ?claims?.claimedVideoCodec,
    ?claims?.claimedBitDepth,
    ?_detailLabel(fact),
  };
  final detail = labels.isEmpty ? null : labels.join(' \u00b7 ');
  final available = _isUsableSource(state, source);
  return WorkPlaySourceViewData(
    sourceId: _encodeSourceKey(source.key),
    displayName: displayName,
    detailLabel: detail,
    isLocal: isLocal,
    availability: availability,
    routes: <WorkPlayRouteViewData>[
      WorkPlayRouteViewData(
        routeId: routeToken,
        label: isLocal ? detail ?? '本地文件' : displayName,
        detailLabel: detail,
        available: available,
      ),
    ],
  );
}

List<SourceItemRef> _orderedEpisodeSources(
  _SubjectLocalState state,
  LogicalEpisodeKey logicalKey,
  List<SourceItemRef> sources,
) {
  final disabled = <String>{
    for (final endpoint in state.endpointsById.values)
      if (!endpoint.enabled) endpoint.endpointId,
  };
  final candidates = SourceSelectionPolicy(
    identity: state.engine,
    facts: state.facts,
    disabledEndpoints: disabled,
  ).candidates(logicalKey, sources);
  final seen = <SourceItemKey>{for (final source in candidates) source.key};
  final rest = <SourceItemRef>[
    for (final source in sources)
      if (!seen.contains(source.key)) source,
  ]..sort(_compareSources);
  return <SourceItemRef>[...candidates, ...rest];
}

bool _isUsableSource(_SubjectLocalState state, SourceItemRef source) {
  final endpoint = state.endpointsById[source.endpointId];
  if (endpoint == null || !endpoint.enabled) return false;
  final fact = state.facts[source.key];
  if (fact == null) return false;
  if (fact.availability != SourceItemAvailability.available) return false;
  if (fact.directPlay == false) return false;
  return true;
}

bool _isSpecialLocalEpisode(LibraryEpisodeRecord episode) {
  final key = episode.episodeKey;
  return key.startsWith('sp_') || key.startsWith('sp-');
}

int _compareSources(SourceItemRef a, SourceItemRef b) {
  final endpoint = a.endpointId.compareTo(b.endpointId);
  return endpoint != 0
      ? endpoint
      : a.providerItemId.compareTo(b.providerItemId);
}

int _compareLocalExtras(LibraryEpisodeRecord a, LibraryEpisodeRecord b) {
  final specialA = _isSpecialLocalEpisode(a);
  final specialB = _isSpecialLocalEpisode(b);
  if (specialA != specialB) return specialA ? 1 : -1;
  final numberA = a.episodeNumber;
  final numberB = b.episodeNumber;
  if (numberA != null && numberB != null && numberA != numberB) {
    return numberA.compareTo(numberB);
  }
  if ((numberA == null) != (numberB == null)) return numberA == null ? 1 : -1;
  final season = (a.seasonNumber ?? 0).compareTo(b.seasonNumber ?? 0);
  if (season != 0) return season;
  return a.episodeKey.compareTo(b.episodeKey);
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

String? _detailLabel(SourceItemFacts? fact) {
  if (fact == null) return null;
  final resolution = fact.resolutionHint?.trim() ?? '';
  if (resolution.isNotEmpty) return resolution;
  final container = fact.container?.trim() ?? '';
  if (container.isNotEmpty) return container;
  return null;
}

String _encodeSourceKey(SourceItemKey key) {
  final payload = jsonEncode(<String>[key.endpointId, key.providerItemId]);
  return 'ls:${base64Url.encode(utf8.encode(payload)).replaceAll('=', '')}';
}

String _encodeRouteToken({
  required String chapterKey,
  required LogicalEpisodeKey logicalKey,
}) {
  final payload = jsonEncode(<String, String>{
    'c': chapterKey,
    'r': logicalKey.resolvedSeriesId,
    'e': logicalKey.episodeKey,
  });
  return 'lr:${base64Url.encode(utf8.encode(payload)).replaceAll('=', '')}';
}

String _encodeLocalChapterKey(int subjectId, LogicalEpisodeKey logicalKey) {
  final payload = jsonEncode(<String>[
    logicalKey.resolvedSeriesId,
    logicalKey.episodeKey,
  ]);
  final token = base64Url.encode(utf8.encode(payload)).replaceAll('=', '');
  return 'local:$subjectId:$token';
}
