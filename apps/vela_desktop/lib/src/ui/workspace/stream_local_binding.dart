import 'dart:async';
import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../app/workspace_library_coordinator.dart';
import '../../media/bangumi_search_client.dart';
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
      : _repositoryResolver = workspaceLibrary.ensureRepository;

  StreamLocalBinding.repository(LibraryCatalogRepository repository)
      : _repositoryResolver = (() async => repository);

  final Future<LibraryCatalogRepository?> Function() _repositoryResolver;

  StreamWorkLocalChaptersLoader get localChaptersLoader => _loadLocalChapters;

  Future<List<WorkChapterViewData>> _loadLocalChapters(
    BangumiSubjectCandidate subject,
    List<BangumiEpisodeEntry> catalog,
    Future<void>? abortTrigger,
  ) async {
    final probe = _LocalAbortProbe(abortTrigger);
    if (await probe.settled()) return const <WorkChapterViewData>[];
    final repository = await _repositoryResolver();
    if (repository == null) return const <WorkChapterViewData>[];
    final chapters = await repository.readCatalogSnapshot((view) async {
      if (await probe.settled()) return const <WorkChapterViewData>[];
      final state = await _readSubjectState(view, subject.id);
      if (state == null) return const <WorkChapterViewData>[];
      return _buildLocalChapters(subject, catalog, state);
    });
    return await probe.settled() ? const <WorkChapterViewData>[] : chapters;
  }

  Future<StreamLocalPlaybackTarget?> resolvePlaybackTarget({
    required int subjectId,
    required String chapterKey,
    String? sourceId,
    String? routeId,
    Future<void>? abortTrigger,
  }) async {
    final probe = _LocalAbortProbe(abortTrigger);
    if (await probe.settled()) return null;
    final catalogKey = _decodeCatalogChapterKey(chapterKey);
    final localKey = _decodeLocalChapterKey(chapterKey);
    if (catalogKey == null && localKey == null) return null;
    if (catalogKey != null && catalogKey.subjectId != subjectId) return null;
    if (localKey != null && localKey.subjectId != subjectId) return null;
    final route = routeId == null ? null : _decodeRouteToken(routeId);
    if (routeId != null && route == null) return null;
    if (route != null && route.chapterKey != chapterKey) return null;
    if (localKey != null &&
        route != null &&
        localKey.logicalKey != route.logicalKey) {
      return null;
    }
    final expectedLogicalKey = route?.logicalKey ?? localKey?.logicalKey;
    final decodedSource = sourceId == null ? null : _decodeSourceKey(sourceId);
    if (sourceId != null && decodedSource == null) return null;
    if (expectedLogicalKey == null && decodedSource == null) return null;

    final repository = await _repositoryResolver();
    if (repository == null) return null;
    final target = await repository.readCatalogSnapshot((view) async {
      if (await probe.settled()) return null;
      final state = await _readSubjectState(view, subjectId);
      if (state == null) return null;
      if (expectedLogicalKey != null &&
          (expectedLogicalKey.resolvedSeriesId != state.rootId ||
              !state.episodesByKey.containsKey(
                expectedLogicalKey.episodeKey,
              ))) {
        return null;
      }
      SourceItemRef? source;
      if (decodedSource != null) {
        for (final candidate in state.projectedSources) {
          if (candidate.key == decodedSource) {
            source = candidate;
            break;
          }
        }
        if (source == null) return null;
      } else {
        final logicalKey = expectedLogicalKey!;
        final episode = state.episodesByKey[logicalKey.episodeKey];
        if (episode == null) return null;
        final episodeSources =
            state.sourcesByEpisode[episode.episodeKey] ??
            const <SourceItemRef>[];
        final ordered = _orderedEpisodeSources(
          state,
          logicalKey,
          episodeSources,
        );
        for (final candidate in ordered) {
          if (_isUsableSource(state, candidate)) {
            source = candidate;
            break;
          }
        }
        if (source == null) return null;
      }
      final episodeKey = source.episodeKey;
      if (episodeKey == null ||
          !LogicalEpisodeKey.isValid(state.rootId, episodeKey)) {
        return null;
      }
      final currentLogical = LogicalEpisodeKey(state.rootId, episodeKey);
      if (expectedLogicalKey != null && currentLogical != expectedLogicalKey) {
        return null;
      }
      if (state.engine.resolve(source) != state.rootId) return null;
      final episode = state.episodesByKey[episodeKey];
      if (episode == null) return null;
      if (catalogKey != null) {
        if (_isSpecialLocalEpisode(episode)) return null;
        final number = episode.episodeNumber;
        if (number != null && number > 0) {
          final peers = state.episodes
              .where(
                (e) => !_isSpecialLocalEpisode(e) && e.episodeNumber == number,
              )
              .length;
          if (peers != 1) return null;
        } else if (number == null) {
          final features = state.episodes
              .where(
                (e) => !_isSpecialLocalEpisode(e) && e.episodeNumber == null,
              )
              .length;
          if (features != 1) return null;
        } else {
          return null;
        }
      } else if (localKey != null && localKey.logicalKey != currentLogical) {
        return null;
      }
      if (!_isUsableSource(state, source)) return null;
      return StreamLocalPlaybackTarget(
        logicalEpisodeKey: currentLogical,
        source: source,
      );
    });
    return await probe.settled() ? null : target;
  }
}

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
    required this.projectedSources,
    required this.sourcesByEpisode,
    required this.facts,
    required this.endpointsById,
  }) : episodesByKey = <String, LibraryEpisodeRecord>{
          for (final episode in episodes) episode.episodeKey: episode,
        };

  final String rootId;
  final IdentityResolutionEngine engine;
  final List<LibraryEpisodeRecord> episodes;
  final List<SourceItemRef> projectedSources;
  final Map<String, List<SourceItemRef>> sourcesByEpisode;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Map<String, MediaSourceEndpoint> endpointsById;
  final Map<String, LibraryEpisodeRecord> episodesByKey;
}

Future<_SubjectLocalState?> _readSubjectState(
  LibraryCatalogSnapshot view,
  int subjectId,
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

  final matches = <({String rootId, List<LibrarySeriesRecord> members})>[];
  for (final entry in membersByRoot.entries) {
    final binding = _resolveEffectiveBinding(
      rootId: entry.key,
      members: entry.value,
      sources: sourcesByRoot[entry.key] ?? const <SourceItemRef>[],
      manualBindings: manualBindings,
    );
    if (binding.ambiguous) continue;
    if (binding.subjectId == subjectId) {
      matches.add((rootId: entry.key, members: entry.value));
    }
  }
  if (matches.length != 1) return null;

  final matched = matches.single;
  final root = matched.rootId;
  final memberIds = <String>[];
  final seenIds = <String>{};
  for (final member in matched.members) {
    if (seenIds.add(member.canonicalId)) memberIds.add(member.canonicalId);
  }
  if (seenIds.add(root)) memberIds.add(root);
  final rawEpisodes = <LibraryEpisodeRecord>[];
  for (final id in memberIds) {
    rawEpisodes.addAll(await view.episodes(id));
  }
  final episodes = WorkspaceLibraryCoordinator.projectMergedEpisodes(
    root,
    rawEpisodes,
  );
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
  final endpoints = await view.endpoints();
  return _SubjectLocalState(
    rootId: root,
    engine: engine,
    episodes: episodes,
    projectedSources: projectedSources,
    sourcesByEpisode: sourcesByEpisode,
    facts: facts,
    endpointsById: <String, MediaSourceEndpoint>{
      for (final endpoint in endpoints) endpoint.endpointId: endpoint,
    },
  );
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

List<WorkChapterViewData> _buildLocalChapters(
  BangumiSubjectCandidate subject,
  List<BangumiEpisodeEntry> catalog,
  _SubjectLocalState state,
) {
  final mainCatalog = <BangumiEpisodeEntry>[];
  final catalogByNumber = <int, List<BangumiEpisodeEntry>>{};
  for (final entry in catalog) {
    if (entry.type != 0) continue;
    mainCatalog.add(entry);
    final number = _positiveIntegerSort(entry.rawSort);
    if (number != null) {
      (catalogByNumber[number] ??= <BangumiEpisodeEntry>[]).add(entry);
    }
  }
  final localByNumber = <int, List<LibraryEpisodeRecord>>{};
  final unnumberedFeatures = <LibraryEpisodeRecord>[];
  for (final episode in state.episodes) {
    if (_isSpecialLocalEpisode(episode)) continue;
    final number = episode.episodeNumber;
    if (number != null && number > 0) {
      (localByNumber[number] ??= <LibraryEpisodeRecord>[]).add(episode);
    } else if (number == null) {
      unnumberedFeatures.add(episode);
    }
  }

  final matchedByCatalogId =
      <int, ({LibraryEpisodeRecord episode, String chapterKey, LogicalEpisodeKey logicalKey})>{};
  final matchedLocalKeys = <String>{};
  for (final entry in mainCatalog) {
    final number = _positiveIntegerSort(entry.rawSort);
    if (number == null) continue;
    final catalogGroup = catalogByNumber[number] ?? const <BangumiEpisodeEntry>[];
    final localGroup = localByNumber[number] ?? const <LibraryEpisodeRecord>[];
    if (catalogGroup.length != 1 || localGroup.length != 1) continue;
    final episode = localGroup.single;
    final logicalKey = LogicalEpisodeKey(state.rootId, episode.episodeKey);
    final chapterKey = streamWorkChapterKey(subject.id, entry.externalId);
    matchedByCatalogId[entry.externalId] = (
      episode: episode,
      chapterKey: chapterKey,
      logicalKey: logicalKey,
    );
    matchedLocalKeys.add(episode.episodeKey);
  }
  if (unnumberedFeatures.length == 1 && mainCatalog.length == 1) {
    final entry = mainCatalog.single;
    final episode = unnumberedFeatures.single;
    if (!matchedByCatalogId.containsKey(entry.externalId) &&
        !matchedLocalKeys.contains(episode.episodeKey)) {
      final logicalKey = LogicalEpisodeKey(state.rootId, episode.episodeKey);
      final chapterKey = streamWorkChapterKey(subject.id, entry.externalId);
      matchedByCatalogId[entry.externalId] = (
        episode: episode,
        chapterKey: chapterKey,
        logicalKey: logicalKey,
      );
      matchedLocalKeys.add(episode.episodeKey);
    }
  }

  final chapters = <WorkChapterViewData>[];
  for (final entry in catalog) {
    final hit = matchedByCatalogId[entry.externalId];
    if (hit == null) continue;
    chapters.add(_chapterView(
      state: state,
      episode: hit.episode,
      chapterKey: hit.chapterKey,
      logicalKey: hit.logicalKey,
    ));
  }
  final extras = <LibraryEpisodeRecord>[
    for (final episode in state.episodes)
      if (!matchedLocalKeys.contains(episode.episodeKey) &&
          LogicalEpisodeKey.isValid(state.rootId, episode.episodeKey))
        episode,
  ]..sort(_compareLocalExtras);
  for (final episode in extras) {
    final logicalKey = LogicalEpisodeKey(state.rootId, episode.episodeKey);
    chapters.add(_chapterView(
      state: state,
      episode: episode,
      chapterKey: _encodeLocalChapterKey(subject.id, logicalKey),
      logicalKey: logicalKey,
    ));
  }
  return chapters;
}

WorkChapterViewData _chapterView({
  required _SubjectLocalState state,
  required LibraryEpisodeRecord episode,
  required String chapterKey,
  required LogicalEpisodeKey logicalKey,
}) {
  final logical = LogicalEpisodeKey(state.rootId, episode.episodeKey);
  final episodeSources =
      state.sourcesByEpisode[episode.episodeKey] ?? const <SourceItemRef>[];
  final sourceViews = _sourceViews(
    state: state,
    logicalKey: logical,
    chapterKey: chapterKey,
    episodeSources: episodeSources,
  );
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
    kind: special ? WorkChapterKind.special : WorkChapterKind.main,
    durationLabel:
        episode.durationMs > 0 ? formatWorkTime(episode.durationMs) : null,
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

List<WorkPlaySourceViewData> _sourceViews({
  required _SubjectLocalState state,
  required LogicalEpisodeKey logicalKey,
  required String chapterKey,
  required List<SourceItemRef> episodeSources,
}) {
  if (episodeSources.isEmpty) return const <WorkPlaySourceViewData>[];
  final ordered = _orderedEpisodeSources(state, logicalKey, episodeSources);
  final routeToken = _encodeRouteToken(
    chapterKey: chapterKey,
    logicalKey: logicalKey,
  );
  return <WorkPlaySourceViewData>[
    for (final source in ordered) _sourceView(state, source, routeToken),
  ];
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
  final detail = _detailLabel(fact);
  final available = availability == SourceItemAvailability.available;
  return WorkPlaySourceViewData(
    sourceId: _encodeSourceKey(source.key),
    displayName: displayName,
    detailLabel: detail,
    isLocal: isLocal,
    availability: availability,
    routes: <WorkPlayRouteViewData>[
      WorkPlayRouteViewData(
        routeId: routeToken,
        label: isLocal ? '本地文件' : displayName,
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

int? _positiveIntegerSort(num rawSort) {
  if (!rawSort.isFinite || rawSort <= 0) return null;
  if (rawSort != rawSort.truncate()) return null;
  final value = rawSort.toInt();
  return value > 0 ? value : null;
}

int _compareSources(SourceItemRef a, SourceItemRef b) {
  final endpoint = a.endpointId.compareTo(b.endpointId);
  return endpoint != 0 ? endpoint : a.providerItemId.compareTo(b.providerItemId);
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

SourceItemKey? _decodeSourceKey(String? token) {
  if (token == null || !token.startsWith('ls:')) return null;
  try {
    final raw = jsonDecode(
      utf8.decode(base64Url.decode(_padBase64(token.substring(3)))),
    );
    if (raw is! List<Object?> ||
        raw.length != 2 ||
        raw[0] is! String ||
        raw[1] is! String) {
      return null;
    }
    final endpoint = (raw[0] as String).trim();
    final provider = (raw[1] as String).trim();
    if (endpoint.isEmpty || provider.isEmpty) return null;
    return (endpointId: endpoint, providerItemId: provider);
  } catch (_) {
    return null;
  }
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

({String chapterKey, LogicalEpisodeKey logicalKey})? _decodeRouteToken(
  String? token,
) {
  if (token == null || !token.startsWith('lr:')) return null;
  try {
    final raw = jsonDecode(
      utf8.decode(base64Url.decode(_padBase64(token.substring(3)))),
    );
    if (raw is! Map<Object?, Object?>) return null;
    final chapterKey = raw['c'];
    final rootId = raw['r'];
    final episodeKey = raw['e'];
    if (chapterKey is! String ||
        rootId is! String ||
        episodeKey is! String ||
        !LogicalEpisodeKey.isValid(rootId, episodeKey)) {
      return null;
    }
    return (
      chapterKey: chapterKey,
      logicalKey: LogicalEpisodeKey(rootId, episodeKey),
    );
  } catch (_) {
    return null;
  }
}

String _encodeLocalChapterKey(int subjectId, LogicalEpisodeKey logicalKey) {
  final payload = jsonEncode(<String>[
    logicalKey.resolvedSeriesId,
    logicalKey.episodeKey,
  ]);
  final token = base64Url.encode(utf8.encode(payload)).replaceAll('=', '');
  return 'local:$subjectId:$token';
}

({int subjectId, LogicalEpisodeKey logicalKey})? _decodeLocalChapterKey(
  String chapterKey,
) {
  final parts = chapterKey.split(':');
  if (parts.length != 3 || parts[0] != 'local') return null;
  final subjectId = int.tryParse(parts[1]);
  if (subjectId == null || subjectId <= 0) return null;
  try {
    final raw = jsonDecode(
      utf8.decode(base64Url.decode(_padBase64(parts[2]))),
    );
    if (raw is! List<Object?> ||
        raw.length != 2 ||
        raw[0] is! String ||
        raw[1] is! String ||
        !LogicalEpisodeKey.isValid(raw[0] as String, raw[1] as String)) {
      return null;
    }
    return (
      subjectId: subjectId,
      logicalKey: LogicalEpisodeKey(raw[0] as String, raw[1] as String),
    );
  } catch (_) {
    return null;
  }
}

({int subjectId, int episodeId})? _decodeCatalogChapterKey(String chapterKey) {
  final match = RegExp(r'^bangumi:(\d+):ep:(\d+)$').firstMatch(chapterKey);
  if (match == null) return null;
  final subjectId = int.tryParse(match.group(1)!);
  final episodeId = int.tryParse(match.group(2)!);
  if (subjectId == null ||
      subjectId <= 0 ||
      episodeId == null ||
      episodeId <= 0) {
    return null;
  }
  return (subjectId: subjectId, episodeId: episodeId);
}

String _padBase64(String value) {
  final remainder = value.length % 4;
  return remainder == 0 ? value : value.padRight(value.length + 4 - remainder, '=');
}
