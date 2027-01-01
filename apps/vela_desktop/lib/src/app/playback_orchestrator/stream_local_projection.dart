import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show VelaNetworkSettingsStore;
import '../../media/bangumi/index.dart';
import '../stream_discovery/session_models.dart';
import '../stream_play/index.dart';
import '../stream_play/management_index.dart' show StreamRuleImporter, StreamSourceCollectionSnapshot;
import '../workspace_library_coordinator.dart';

typedef StreamEpisodeCatalog = PlaybackEpisodeCatalog;

// Recents have no detail-page route token. Reuse the same read-only
// catalog projection, including manual overrides and merge ambiguity.
Future<LogicalEpisodeKey?> lookupLocalEpisode(
  StreamPlayChapter chapter,
  int subjectId,
  WorkspaceLibraryCoordinator workspaceLibraryCoordinator,
  BangumiEpisodeCatalog? Function() readCatalog,
  bool Function() disposed,
) async {
  final number = chapter.episodeNumber ?? chapter.query.episodeNumber;
  final movie = chapter.query.kind == StreamEpisodeKind.movie;
  if (!movie &&
      (chapter.query.kind != StreamEpisodeKind.episode || chapter.isNonMainFeature || number == null || number <= 0)) {
    return null;
  }
  final binding = StreamLocalBinding(workspaceLibrary: workspaceLibraryCoordinator);
  final catalog = StreamEpisodeCatalog.fromCatalog(
    readCatalog(),
    subjectId: subjectId,
    season: chapter.seasonNumber ?? chapter.query.seasonNumber,
  );
  final chapters = await binding.localChaptersLoader(
    BangumiSubjectCandidate(id: subjectId, name: chapter.seriesTitle, nameCn: chapter.seriesTitle),
    catalog,
    null,
  );
  final matches = chapters.where(
    (row) =>
        row.kind == WorkChapterKind.main &&
        (catalog.isNotEmpty ? row.chapterKey == chapter.episode.episodeKey : row.episodeNumber == number),
  );
  if (disposed() || matches.length != 1) return null;
  final row = matches.single;
  final target = await binding.resolvePlaybackTarget(
    subjectId: subjectId,
    chapterKey: row.chapterKey,
    routeId: row.preferredRouteId,
  );
  return target?.logicalEpisodeKey;
}

final class StreamLocalPlaybackTarget {
  const StreamLocalPlaybackTarget({required this.logicalEpisodeKey, required this.source});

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

  BangumiSubjectCandidate resolveSubject(BangumiSubjectCandidate subject, BangumiSubjectDetail? detail) =>
      resolveStreamSubject(subject, detail, minimumEpisodeCount: cachedCatalog(subject.id)?.subject?.episodeCount);

  static String? verifiedYear(StreamEpisodeCatalog? catalog, int? subjectId) => catalog?.verifiedYear(subjectId);

  StreamEpisodeCatalog _context(int id, StreamEpisodeCatalog incoming, [BangumiSubjectCandidate? search]) {
    final saved = cachedCatalog(id);
    if (incoming.subject != null && incoming.subject!.id != id) return incoming;
    var rows = incoming;
    // Recents have only a bare episode snapshot. Preserve detail evidence
    // for reverse lookup, including season links and absolute numbering.
    if (saved != null &&
        saved.isNotEmpty &&
        (incoming.isEmpty ||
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
      candidate: resolveStreamSubject(
        candidate,
        null,
        minimumEpisodeCount: searchTotal > previousTotal ? searchTotal : previousTotal,
      ),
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
    final projection = await _readProjection(subject.id, context, abortTrigger, includeViews: true);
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
    final states = await repository.readCatalogSnapshot((view) => readSubjectStates(view, subjectId, catalog));
    if (await probe.settled()) return null;
    return _buildLocalChapters(subjectId, catalog, states, includeViews: includeViews);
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
    if (sourceId == null && routeId == null && !chapterKey.startsWith('local:')) {
      return null;
    }
    final targets = await playbackTargets(subjectId, abortTrigger: abortTrigger);
    for (final entry in targets.entries) {
      if (entry.key.$1 != chapterKey || (sourceId != null && sourceId != entry.key.$2)) {
        continue;
      }
      if (routeId != null &&
          routeId != _encodeRouteToken(chapterKey: chapterKey, logicalKey: entry.value.logicalEpisodeKey)) {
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

_LocalProjection _buildLocalChapters(
  int subjectId,
  StreamEpisodeCatalog catalog,
  List<SubjectLocalState> states, {
  required bool includeViews,
}) {
  final byRoot = {for (final state in states) state.rootId: state};
  final matches = catalog.alignment.match<LogicalEpisodeKey>([
    for (final state in states)
      for (final e in state.episodes)
        if (LogicalEpisodeKey.isValid(state.rootId, e.episodeKey))
          (
            episodeKey: LogicalEpisodeKey(state.rootId, e.episodeKey),
            seasonNumber: localSeasonOf(e),
            episodeNumber: e.episodeNumber,
            isSpecial: isSpecialLocalEpisode(e),
          ),
  ]);
  final chapters = <WorkChapterViewData>[];
  final targets = <(String, String), StreamLocalPlaybackTarget>{};
  LibraryEpisodeRecord record(LogicalEpisodeKey key) => byRoot[key.resolvedSeriesId]!.episodesByKey[key.episodeKey]!;

  void append(String chapterKey, List<LogicalEpisodeKey> keys) {
    final views = <WorkChapterViewData>[];
    for (final key in keys) {
      final state = byRoot[key.resolvedSeriesId]!;
      final sources = _orderedEpisodeSources(state, key, state.sourcesByEpisode[key.episodeKey] ?? const []);
      for (final source in sources) {
        if (!_isUsableSource(state, source)) continue;
        targets[(chapterKey, _encodeSourceKey(source.key))] = StreamLocalPlaybackTarget(
          logicalEpisodeKey: key,
          source: source,
        );
      }
      if (!includeViews) continue;
      views.add(
        _chapterView(state: state, episode: record(key), chapterKey: chapterKey, logicalKey: key, sources: sources),
      );
    }
    if (!includeViews) return;
    final preferred = views.where((v) => v.preferredSourceId != null).firstOrNull ?? views.first;
    chapters.add(preferred.copyWith(sources: views.expand((v) => v.sources).toList()));
  }

  for (final row in catalog) {
    final keys = matches.byExternalId[row.externalId];
    if (keys != null) {
      append(streamWorkChapterKey(subjectId, row.externalId), keys);
    }
  }
  final extras = matches.extras.toList()..sort((a, b) => _compareLocalExtras(record(a), record(b)));
  for (final key in extras) {
    append(_encodeLocalChapterKey(subjectId, key), [key]);
  }
  return (chapters: chapters, targets: targets);
}

WorkChapterViewData _chapterView({
  required SubjectLocalState state,
  required LibraryEpisodeRecord episode,
  required String chapterKey,
  required LogicalEpisodeKey logicalKey,
  required List<SourceItemRef> sources,
}) {
  final route = _encodeRouteToken(chapterKey: chapterKey, logicalKey: logicalKey);
  final sourceViews = [for (final source in sources) _sourceView(state, source, route)];
  WorkPlaySourceViewData? preferred;
  for (final view in sourceViews) {
    if (view.availability == SourceItemAvailability.available && view.routes.any((route) => route.available)) {
      preferred = view;
      break;
    }
  }
  final special = isSpecialLocalEpisode(episode);
  final title = episode.title.trim();
  return WorkChapterViewData(
    chapterKey: chapterKey,
    title: title.isNotEmpty ? title : (special ? '特典' : '正片'),
    episodeNumber: episode.episodeNumber,
    seasonNumber: episode.seasonNumber,
    kind: special ? WorkChapterKind.special : WorkChapterKind.main,
    durationLabel: episode.durationMs > 0 ? formatWorkTime(episode.durationMs) : null,
    progress: episode.durationMs > 0 && episode.lastPositionMs > 0
        ? (episode.lastPositionMs / episode.durationMs).clamp(0.0, 1.0)
        : null,
    completed: episode.completed,
    isCurrent: false,
    preferredSourceId: preferred?.sourceId,
    preferredRouteId: preferred == null || preferred.routes.isEmpty ? null : preferred.routes.first.routeId,
    sources: sourceViews,
  );
}

WorkPlaySourceViewData _sourceView(SubjectLocalState state, SourceItemRef source, String routeToken) {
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
  final displayName = endpointName.isNotEmpty ? endpointName : (isLocal ? '本地文件' : '媒体来源');
  final claims = isLocal && source.locator != null ? MediaTitleSanitizer.parseFilename(source.locator!) : null;
  final group = RegExp(r'^\[([^\[\]/\:]{1,32})\]').firstMatch(claims?.rawFileName ?? '')?[1];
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
  SubjectLocalState state,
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
  ]..sort(compareLocalSources);
  return <SourceItemRef>[...candidates, ...rest];
}

bool _isUsableSource(SubjectLocalState state, SourceItemRef source) {
  final endpoint = state.endpointsById[source.endpointId];
  if (endpoint == null || !endpoint.enabled) return false;
  final fact = state.facts[source.key];
  if (fact == null) return false;
  if (fact.availability != SourceItemAvailability.available) return false;
  if (fact.directPlay == false) return false;
  return true;
}

int _compareLocalExtras(LibraryEpisodeRecord a, LibraryEpisodeRecord b) {
  final specialA = isSpecialLocalEpisode(a);
  final specialB = isSpecialLocalEpisode(b);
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

String _encodeRouteToken({required String chapterKey, required LogicalEpisodeKey logicalKey}) {
  final payload = jsonEncode(<String, String>{
    'c': chapterKey,
    'r': logicalKey.resolvedSeriesId,
    'e': logicalKey.episodeKey,
  });
  return 'lr:${base64Url.encode(utf8.encode(payload)).replaceAll('=', '')}';
}

String _encodeLocalChapterKey(int subjectId, LogicalEpisodeKey logicalKey) {
  final payload = jsonEncode(<String>[logicalKey.resolvedSeriesId, logicalKey.episodeKey]);
  final token = base64Url.encode(utf8.encode(payload)).replaceAll('=', '');
  return 'local:$subjectId:$token';
}

typedef StreamWorkLocalChaptersLoader = Future<List<WorkChapterViewData>> Function(
  BangumiSubjectCandidate subject,
  List<BangumiEpisodeEntry> catalog,
  Future<void>? abortTrigger,
);

enum WorkChapterKind {
  main('正片'),
  recap('总集篇'),
  special('特典');

  const WorkChapterKind(this.label);
  final String label;
}

typedef WorkPlayRouteViewData = PlaybackRouteViewData;
typedef WorkPlaySourceViewData = PlaybackSourceViewData;

// Only lists frozen here are safe to share across all catalogue rows.
final class _ChapterSources extends UnmodifiableListView<WorkPlaySourceViewData> {
  _ChapterSources(List<WorkPlaySourceViewData> values)
    : super(List<WorkPlaySourceViewData>.of(values, growable: false));
}

@immutable
class WorkChapterViewData {
  WorkChapterViewData({
    required this.chapterKey,
    required this.title,
    this.episodeNumber,
    this.catalogComplete = false,
    this.year,
    this.originalTitle,
    this.seasonNumber,
    this.absoluteEpisodeNumber,
    this.resumePreferredRuleId,
    this.seasonEpisodeNumber,
    this.kind = WorkChapterKind.main,
    this.durationLabel,
    this.stillUrl,
    this.thumbnailFile,
    this.progress,
    this.completed = false,
    this.isCurrent = false,
    this.preferredSourceId,
    this.preferredRouteId,
    List<WorkPlaySourceViewData> sources = const <WorkPlaySourceViewData>[],
  }) : sources = freezeSources(sources);

  static List<WorkPlaySourceViewData> freezeSources(List<WorkPlaySourceViewData> values) => values.isEmpty
      ? const []
      : values is _ChapterSources
      ? values
      : _ChapterSources(values);

  final String chapterKey;
  final String title;
  final int? episodeNumber;
  final bool catalogComplete;
  final String? year;
  final String? originalTitle;
  final int? seasonNumber;
  final int? absoluteEpisodeNumber;
  final String? resumePreferredRuleId;
  final int? seasonEpisodeNumber;
  final WorkChapterKind kind;
  final String? durationLabel;
  final String? stillUrl;
  final File? thumbnailFile;
  final double? progress;
  final bool completed;
  final bool isCurrent;
  final String? preferredSourceId;
  final String? preferredRouteId;
  final List<WorkPlaySourceViewData> sources;

  WorkChapterViewData copyWith({
    String? stillUrl,
    String? durationLabel,
    double? progress,
    bool? completed,
    bool? isCurrent,
    String? preferredSourceId,
    String? preferredRouteId,
    String? resumePreferredRuleId,
    List<WorkPlaySourceViewData>? sources,
  }) => WorkChapterViewData(
    chapterKey: chapterKey,
    title: title,
    episodeNumber: episodeNumber,
    catalogComplete: catalogComplete,
    year: year,
    originalTitle: originalTitle,
    seasonNumber: seasonNumber,
    absoluteEpisodeNumber: absoluteEpisodeNumber,
    seasonEpisodeNumber: seasonEpisodeNumber,
    kind: kind,
    durationLabel: durationLabel ?? this.durationLabel,
    stillUrl: stillUrl ?? this.stillUrl,
    thumbnailFile: thumbnailFile,
    progress: progress ?? this.progress,
    completed: completed ?? this.completed,
    isCurrent: isCurrent ?? this.isCurrent,
    preferredSourceId: preferredSourceId ?? this.preferredSourceId,
    preferredRouteId: preferredRouteId ?? this.preferredRouteId,
    resumePreferredRuleId: resumePreferredRuleId ?? this.resumePreferredRuleId,
    sources: sources ?? this.sources,
  );

  String get displayTitle => title.trim().isEmpty ? kind.label : title.trim();
}

String formatWorkTime(int milliseconds) {
  final totalSeconds = (milliseconds / 1000).round();
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '${hours.toString().padLeft(2, '0')}:$mm:$ss';
  }
  return '$mm:$ss';
}

const kStreamSourceSnapshotScopeKey = 'workspace:stream_rules';
const ruleSnapshotSchema = 'vela.stream_rule_binding.v1';

typedef PlaybackRule = ({bool enabled, CompiledStreamRule compiled});

/// The recent-entry path reads only the persisted top-level projection.
/// Use the same importer as the editor and reject mismatched document keys.
final class StreamRuleBindingSnapshot {
  const StreamRuleBindingSnapshot.empty() : autoSelectSource = true, enabledSources = const [];
  StreamRuleBindingSnapshot._(this.autoSelectSource, this.enabledSources);

  final bool autoSelectSource;
  final List<PlaybackRule> enabledSources;

  static PlaybackRule? version(Object? row) {
    if (row is! Map || row['document'] is! Map) return null;
    final doc = row['document'] as Map<Object?, Object?>;
    final payload = doc['rule'];
    if (payload is! Map) return null;
    try {
      final entry = const StreamRuleImporter().importPayload(payload).entries.singleOrNull;
      final rule = entry?.rule;
      final compiled = entry?.compiled;
      if (entry == null || !entry.persisted || rule == null || compiled == null) return null;
      if (doc['id'] is String && doc['id'] != rule.id || doc['version'] is String && doc['version'] != rule.version) {
        return null;
      }
      final enabled = row['enabled'] is bool ? row['enabled'] : doc['enabled'];
      return (enabled: enabled is bool ? enabled : rule.enabled, compiled: compiled);
    } catch (_) {
      return null;
    }
  }

  static Iterable<({PlaybackRule rule, Object? history})> entries(Map<Object?, Object?> raw) sync* {
    final schema = raw['schema'];
    if (schema is String && schema.isNotEmpty && schema != ruleSnapshotSchema) return;
    final rows = raw['rules'];
    if (rows is! List) return;
    final seen = <String>{};
    for (final row in rows.whereType<Map<Object?, Object?>>()) {
      final rule = version(row);
      if (rule == null || !seen.add(rule.compiled.document.id)) continue;
      yield (rule: rule, history: row['history']);
    }
  }

  factory StreamRuleBindingSnapshot.parseMap(Map<Object?, Object?> raw) {
    final schema = raw['schema'];
    if (schema is String && schema.isNotEmpty && schema != ruleSnapshotSchema) {
      return const StreamRuleBindingSnapshot.empty();
    }
    return StreamRuleBindingSnapshot._(raw['autoSelectSource'] != false, [
      for (final row in entries(raw))
        if (row.rule.enabled) row.rule,
    ]);
  }

  factory StreamRuleBindingSnapshot.parseSnapshot(String? raw) {
    try {
      final value = raw == null ? null : jsonDecode(raw);
      if (value is Map) return StreamRuleBindingSnapshot.parseMap(value);
    } on FormatException {
      // Invalid snapshots behave like an empty collection.
    }
    return const StreamRuleBindingSnapshot.empty();
  }
}

/// Playback only needs the native envelope, collection and work preferences.
/// Editor previews, pending edits and repository caches stay outside playback.
final class StreamSourceSnapshotCodec {
  StreamSourceSnapshotCodec._(this.native, this.collection, this.workPreferences, this.projectedRecent);
  final Map<String, Object?> native;
  final StreamSourceCollectionSnapshot collection;
  final Map<String, Object?> workPreferences;
  final Map<String, Map<String, DateTime>> projectedRecent;

  static Map<String, Object?>? embeddedMap(Object? value) {
    if (value is String) {
      try {
        value = jsonDecode(value);
      } on FormatException {
        return null;
      }
    }
    return value is Map ? Map<String, Object?>.from(value) : null;
  }

  static StreamSourceSnapshotCodec decodeMap(Map<String, Object?> raw) {
    final nested = raw['sourceSnapshot'];
    final envelope = nested is Map ? nested : const <String, Object?>{};
    final collection = embeddedMap(envelope['sourceCollection']);
    return StreamSourceSnapshotCodec._(
      embeddedMap(envelope['nativeRuleBinding']) ?? raw,
      collection == null ? StreamSourceCollectionSnapshot.empty() : StreamSourceCollectionSnapshot.parseMap(collection),
      embeddedMap(envelope['workPreferences']) ?? const {},
      decodeRecent(envelope['projectedRecentPlayback']),
    );
  }

  static Map<String, Map<String, DateTime>> decodeRecent(Object? raw) {
    final result = <String, Map<String, DateTime>>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        if (entry.key case final String id) {
          if (entry.value case final Map<Object?, Object?> versions) {
            for (final version in versions.entries) {
              if (version.key is! String || version.value is! String) continue;
              final stamp = DateTime.tryParse(version.value as String);
              if (stamp != null) (result[id] ??= {})[version.key as String] = stamp;
            }
          }
        }
      }
    }
    return result;
  }
}
