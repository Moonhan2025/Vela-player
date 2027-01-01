import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../../storage/index.dart';

/// Confirmed entry already present in the user's local library. [externalIds]
/// are metadata only; association uses [localWorkId] and confirmed episode
/// keys, never external identifiers.
@immutable
final class SeriesGuideConfirmedWork {
  SeriesGuideConfirmedWork({
    required String localWorkId,
    required String title,
    Iterable<String> confirmedEpisodeKeys = const <String>[],
    Map<String, String> externalIds = const <String, String>{},
    Map<String, int> seasonByEpisodeKey = const <String, int>{},
    Map<String, int> episodeNumberByEpisodeKey = const <String, int>{},
    Map<String, String> episodeTitleByEpisodeKey = const <String, String>{},
    this.subSeriesId,
    this.seriesId,
  }) : localWorkId = localWorkId.trim(),
       title = title.trim(),
       confirmedEpisodeKeys = Set.unmodifiable(confirmedEpisodeKeys),
       externalIds = Map.unmodifiable(externalIds),
       seasonByEpisodeKey = Map.unmodifiable(seasonByEpisodeKey),
       episodeNumberByEpisodeKey = Map.unmodifiable(
         episodeNumberByEpisodeKey,
       ),
       episodeTitleByEpisodeKey = Map.unmodifiable(episodeTitleByEpisodeKey) {
    if (this.localWorkId.isEmpty || this.title.isEmpty) {
      throw ArgumentError('Incomplete confirmed work');
    }
  }

  final String localWorkId;
  final String title;
  final Set<String> confirmedEpisodeKeys;
  final Map<String, String> externalIds;
  final Map<String, int> seasonByEpisodeKey;
  final Map<String, int> episodeNumberByEpisodeKey;
  final Map<String, String> episodeTitleByEpisodeKey;
  final String? subSeriesId;
  final String? seriesId;
}

@immutable
final class SeriesGuideManualState {
  SeriesGuideManualState({
    Iterable<String> workOrder = const <String>[],
    Map<String, Iterable<String>> segmentOrderByWork =
        const <String, Iterable<String>>{},
  }) : workOrder = List.unmodifiable(workOrder),
       segmentOrderByWork = Map.unmodifiable(<String, List<String>>{
         for (final entry in segmentOrderByWork.entries)
           entry.key: List<String>.unmodifiable(entry.value),
       });

  final List<String> workOrder;
  final Map<String, List<String>> segmentOrderByWork;

  bool get isEmpty => workOrder.isEmpty && segmentOrderByWork.isEmpty;
}

/// Adapter over existing SQLite contracts (`stream_favorites` and read-only
/// `series_preferences`) plus the in-memory Bangumi cache. It never uses rule
/// snapshots and never alters DDL; guide metadata is namespaced in existing
/// favorite payloads within existing validation limits.
final class SeriesGuideSqliteRepositoryAdapter {
  SeriesGuideSqliteRepositoryAdapter({
    required this._repository,
    this.bangumiStore,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// The production view accepts the core catalog contract. Guide favorites
  /// require the desktop repository's stream storage on that same instance.
  factory SeriesGuideSqliteRepositoryAdapter.fromLibrary({
    required LibraryM4Repository repository,
    BangumiDiscoveryStore? bangumiStore,
    DateTime Function()? clock,
  }) {
    if (repository is! SqliteLibraryRepository) {
      throw ArgumentError('Series guide requires desktop stream storage');
    }
    return SeriesGuideSqliteRepositoryAdapter(
      repository: repository,
      bangumiStore: bangumiStore,
      clock: clock,
    );
  }

  final SqliteLibraryRepository _repository;
  final BangumiDiscoveryStore? bangumiStore;
  final DateTime Function() _clock;
  final Map<String, String> _bangumiTitles = <String, String>{};

  static const String _prefix = 'series-guide:';

  String _recordWorkId(String record, SeriesGuideScope scope) =>
      '$_prefix$record:${scope.kind.name}:${Uri.encodeComponent(scope.id)}';

  String _titleFromFavorite(StreamFavorite favorite) {
    final payload = favorite.payload;
    String text(Object? raw) => raw is String ? raw.trim() : '';
    final nameCn = text(payload['nameCn']).isNotEmpty
        ? text(payload['nameCn'])
        : text(payload['name_cn']);
    if (nameCn.isNotEmpty) return nameCn;
    final name = text(payload['name']);
    if (name.isNotEmpty) return name;
    final label = text(favorite.label);
    if (label.isNotEmpty) return label;
    return favorite.workId;
  }

  void _rememberBangumiTitle(StreamFavorite favorite) {
    _bangumiTitles[favorite.workId] = _titleFromFavorite(favorite);
  }

  SeriesGuideScope? _scopeFromPayload(Map<String, Object?> payload) {
    final kindRaw = payload['scope_kind'];
    final idRaw = payload['scope_id'];
    if (kindRaw is! String || idRaw is! String) return null;
    final id = idRaw.trim();
    if (id.isEmpty) return null;
    for (final kind in SeriesGuideScopeKind.values) {
      if (kind.name == kindRaw) return SeriesGuideScope(kind, id);
    }
    return null;
  }

  Future<List<SeriesGuideConfirmedWork>> loadConfirmedLibrary() {
    return _repository.readSnapshot((view) async {
      final series = await view.series();
      final result = <SeriesGuideConfirmedWork>[];
      for (final item in series) {
        final episodes = await view.episodes(item.canonicalId);
        result.add(
          SeriesGuideConfirmedWork(
            localWorkId: item.canonicalId,
            title: item.displayTitle,
            confirmedEpisodeKeys: episodes.map((episode) => episode.episodeKey),
            externalIds: item.externalIds,
            seasonByEpisodeKey: <String, int>{
              for (final episode in episodes)
                if (episode.seasonNumber != null)
                  episode.episodeKey: episode.seasonNumber!,
            },
            episodeNumberByEpisodeKey: <String, int>{
              for (final episode in episodes)
                if (episode.episodeNumber != null)
                  episode.episodeKey: episode.episodeNumber!,
            },
            episodeTitleByEpisodeKey: <String, String>{
              for (final episode in episodes)
                episode.episodeKey: episode.title,
            },
          ),
        );
      }
      return List<SeriesGuideConfirmedWork>.unmodifiable(result);
    });
  }

  Future<Map<SeriesGuideScope, bool>> loadFavorites() async {
    final favorites = await _repository.listStreamFavorites(limit: 100000);
    final result = <SeriesGuideScope, bool>{};
    for (final favorite in favorites) {
      if (favorite.chapterKey.isNotEmpty) continue;
      if (favorite.workId.startsWith('bangumi:')) {
        _rememberBangumiTitle(favorite);
        result[SeriesGuideScope(SeriesGuideScopeKind.work, favorite.workId)] =
            true;
        continue;
      }
      if (!favorite.workId.startsWith('${_prefix}scope:')) continue;
      final payload = favorite.payload;
      if (payload['kind'] != 'scope' || payload['tracked'] != true) continue;
      final scope = _scopeFromPayload(payload);
      if (scope != null) result[scope] = true;
    }
    return result;
  }

  Future<bool> persistFavorite(SeriesGuideScope scope, bool favorite) async {
    try {
      if (scope.kind == SeriesGuideScopeKind.work &&
          scope.id.startsWith('bangumi:')) {
        if (!favorite) {
          await _repository.removeStreamFavorite(scope.id);
          return true;
        }
        final existing = await _repository.readStreamFavorite(scope.id);
        if (existing != null) {
          _rememberBangumiTitle(existing);
          return true;
        }
        final title = _bangumiTitles[scope.id] ?? scope.id;
        final subjectId = int.tryParse(scope.id.substring('bangumi:'.length));
        await _repository.addStreamFavorite(
          workId: scope.id,
          label: title,
          payload: <String, Object?>{
            if (subjectId != null && subjectId > 0) 'bangumiId': subjectId,
            'name': title,
            'nameCn': title,
          },
          now: _clock(),
        );
        _bangumiTitles[scope.id] = title;
        return true;
      }
      final workId = _recordWorkId('scope', scope);
      if (!favorite) {
        await _repository.removeStreamFavorite(workId);
        return true;
      }
      await _repository.addStreamFavorite(
        workId: workId,
        label: '系列跟踪 ${scope.id}',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'scope',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'tracked': true,
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuideProgress> loadProgress(SeriesGuideScope scope) async {
    try {
      final favorites = await _repository.listStreamFavorites(limit: 100000);
      final segmentWorkId = _recordWorkId('segment', scope);
      final routeWorkId = _recordWorkId('route', scope);
      final watched = <String>{};
      String? selectedRoute;
      for (final favorite in favorites) {
        if (favorite.workId == segmentWorkId &&
            favorite.chapterKey.isNotEmpty &&
            favorite.payload['kind'] == 'segment' &&
            favorite.payload['watched'] == true) {
          watched.add(favorite.chapterKey);
        } else if (favorite.workId == routeWorkId &&
            favorite.chapterKey.isEmpty &&
            favorite.payload['kind'] == 'route') {
          final raw = favorite.payload['selected_route'];
          if (raw is String && raw.trim().isNotEmpty) {
            selectedRoute = raw.trim();
          }
        }
      }
      return SeriesGuideProgress(
        watched: watched.isEmpty
            ? const <SeriesGuideScope, Set<String>>{}
            : <SeriesGuideScope, Set<String>>{scope: watched},
        selectedRoutes: selectedRoute == null
            ? const <SeriesGuideScope, String>{}
            : <SeriesGuideScope, String>{scope: selectedRoute},
      );
    } catch (_) {
      return SeriesGuideProgress();
    }
  }

  Future<bool> persistProgress(
    SeriesGuideScope scope,
    SeriesGuideProgress progress,
  ) async {
    try {
      final favorites = await _repository.listStreamFavorites(limit: 100000);
      final segmentWorkId = _recordWorkId('segment', scope);
      final desired = progress.watchedIn(scope);
      for (final favorite in favorites) {
        if (favorite.workId == segmentWorkId &&
            !desired.contains(favorite.chapterKey)) {
          await _repository.removeStreamFavorite(
            segmentWorkId,
            chapterKey: favorite.chapterKey,
          );
        }
      }
      for (final segmentId in desired) {
        await _repository.addStreamFavorite(
          workId: segmentWorkId,
          chapterKey: segmentId,
          label: '分段跟踪',
          payload: <String, Object?>{
            'schema': 1,
            'kind': 'segment',
            'scope_kind': scope.kind.name,
            'scope_id': scope.id,
            'segment_id': segmentId,
            'watched': true,
          },
          now: _clock(),
        );
      }
      final routeWorkId = _recordWorkId('route', scope);
      final selectedRoute = progress.selectedRouteFor(scope);
      if (selectedRoute == null || selectedRoute.trim().isEmpty) {
        await _repository.removeStreamFavorite(routeWorkId);
      } else {
        await _repository.addStreamFavorite(
          workId: routeWorkId,
          label: '已选路线',
          payload: <String, Object?>{
            'schema': 1,
            'kind': 'route',
            'scope_kind': scope.kind.name,
            'scope_id': scope.id,
            'selected_route': selectedRoute,
          },
          now: _clock(),
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuidePosition?> loadLastPosition(SeriesGuideScope scope) async {
    try {
      final favorites = await _repository.listStreamFavorites(limit: 100000);
      final workId = _recordWorkId('position', scope);
      for (final favorite in favorites) {
        if (favorite.workId != workId ||
            favorite.chapterKey.isNotEmpty ||
            favorite.payload['kind'] != 'position') {
          continue;
        }
        final segmentId = favorite.payload['segment_id'];
        if (segmentId is! String || segmentId.trim().isEmpty) return null;
        final rawRoute = favorite.payload['route_id'];
        final rawIndex = favorite.payload['route_index'];
        return SeriesGuidePosition(
          scope: scope,
          segmentId: segmentId,
          routeId: rawRoute is String && rawRoute.trim().isNotEmpty
              ? rawRoute.trim()
              : null,
          routeIndex: rawIndex is int && rawIndex >= 0 ? rawIndex : null,
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> persistLastPosition(
    SeriesGuideScope scope,
    SeriesGuidePosition position,
  ) async {
    try {
      await _repository.addStreamFavorite(
        workId: _recordWorkId('position', scope),
        label: '上次位置',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'position',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'segment_id': position.segmentId,
          if (position.routeId != null) 'route_id': position.routeId,
          if (position.routeIndex != null) 'route_index': position.routeIndex,
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuideManualState> loadManualOrganization(
    SeriesGuideScope scope,
  ) async {
    try {
      final favorites = await _repository.listStreamFavorites(limit: 100000);
      final workId = _recordWorkId('manual', scope);
      for (final favorite in favorites) {
        if (favorite.workId != workId ||
            favorite.chapterKey.isNotEmpty ||
            favorite.payload['kind'] != 'manual') {
          continue;
        }
        final rawOrder = favorite.payload['work_order'];
        final workOrder = rawOrder is List
            ? rawOrder.whereType<String>().toList()
            : const <String>[];
        final rawSegments = favorite.payload['segment_order_by_work'];
        final segmentOrderByWork = <String, Iterable<String>>{};
        if (rawSegments is Map) {
          for (final entry in rawSegments.entries) {
            final key = entry.key;
            final value = entry.value;
            if (key is String && value is List) {
              segmentOrderByWork[key] = value.whereType<String>().toList();
            }
          }
        }
        return SeriesGuideManualState(
          workOrder: workOrder,
          segmentOrderByWork: segmentOrderByWork,
        );
      }
      return SeriesGuideManualState();
    } catch (_) {
      return SeriesGuideManualState();
    }
  }

  Future<bool> persistManualOrganization(
    SeriesGuideScope scope,
    SeriesGuideManualState state,
  ) async {
    try {
      final workId = _recordWorkId('manual', scope);
      if (state.isEmpty) {
        await _repository.removeStreamFavorite(workId);
        return true;
      }
      await _repository.addStreamFavorite(
        workId: workId,
        label: '手动整理',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'manual',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'work_order': List<Object?>.from(state.workOrder),
          'segment_order_by_work': <String, Object?>{
            for (final entry in state.segmentOrderByWork.entries)
              entry.key: List<Object?>.from(entry.value),
          },
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesPreference?> loadSeriesPreference(String localWorkId) {
    return _repository.readSnapshot((view) => view.preference(localWorkId));
  }

  Future<SeriesGuideDocument?> buildInitialDocument(
    SeriesGuideScope scope,
  ) async {
    final confirmed = await loadConfirmedLibrary();
    final favorites = await _repository.listStreamFavorites(limit: 100000);
    final works = <SeriesGuideWork>[];
    final segments = <SeriesGuideSegment>[];
    final seenWorkIds = <String>{};
    final seriesId = scope.kind == SeriesGuideScopeKind.series
        ? scope.id
        : null;
    final subSeriesId = scope.kind == SeriesGuideScopeKind.subSeries
        ? scope.id
        : null;
    bool included(String workId) =>
        scope.kind != SeriesGuideScopeKind.work || workId == scope.id;

    for (final work in confirmed) {
      if (!included(work.localWorkId) || !seenWorkIds.add(work.localWorkId)) {
        continue;
      }
      works.add(
        SeriesGuideWork(
          id: work.localWorkId,
          title: work.title,
          seriesId: seriesId,
          subSeriesId: subSeriesId,
          order: works.length,
        ),
      );
      final keys = work.confirmedEpisodeKeys.toList()
        ..sort((a, b) {
          final seasonA = work.seasonByEpisodeKey[a] ?? 1;
          final seasonB = work.seasonByEpisodeKey[b] ?? 1;
          if (seasonA != seasonB) return seasonA.compareTo(seasonB);
          final episodeA = work.episodeNumberByEpisodeKey[a] ?? (1 << 30);
          final episodeB = work.episodeNumberByEpisodeKey[b] ?? (1 << 30);
          if (episodeA != episodeB) return episodeA.compareTo(episodeB);
          return a.compareTo(b);
        });
      var order = 0;
      for (final episodeKey in keys) {
        if (!LogicalEpisodeKey.isValid(work.localWorkId, episodeKey)) {
          continue;
        }
        final title = work.episodeTitleByEpisodeKey[episodeKey]?.trim();
        final label = title == null || title.isEmpty ? episodeKey : title;
        segments.add(
          SeriesGuideSegment(
            id: '${work.localWorkId}::$episodeKey',
            workId: work.localWorkId,
            episode: LogicalEpisodeKey(work.localWorkId, episodeKey),
            chapter: MediaChapter(
              index: order,
              title: label,
              start: Duration.zero,
            ),
            kind: episodeKey.startsWith('sp_') ||
                    episodeKey.startsWith('sp-')
                ? SeriesGuideSegmentKind.special
                : SeriesGuideSegmentKind.episode,
            order: order,
          ),
        );
        order++;
      }
    }

    for (final favorite in favorites) {
      if (!favorite.workId.startsWith('bangumi:') ||
          favorite.chapterKey.isNotEmpty) {
        continue;
      }
      _rememberBangumiTitle(favorite);
      if (!included(favorite.workId) || !seenWorkIds.add(favorite.workId)) {
        continue;
      }
      final workId = favorite.workId;
      works.add(
        SeriesGuideWork(
          id: workId,
          title: _titleFromFavorite(favorite),
          seriesId: seriesId,
          subSeriesId: subSeriesId,
          order: works.length,
        ),
      );
      final subjectId = int.tryParse(workId.substring('bangumi:'.length));
      final catalog = subjectId == null
          ? null
          : bangumiStore?.readEpisodeCatalog(subjectId)?.value;
      final entries = catalog == null
          ? const <BangumiEpisodeEntry>[]
          : List<BangumiEpisodeEntry>.of(catalog.episodes)
        ..sort((a, b) {
          final order = a.order.compareTo(b.order);
          return order != 0 ? order : a.rawSort.compareTo(b.rawSort);
        });
      var order = 0;
      for (final entry in entries) {
        final segmentId = 'bangumi:$subjectId:ep:${entry.externalId}';
        if (!LogicalEpisodeKey.isValid(workId, segmentId)) continue;
        final title = entry.title.trim();
        final label = title.isEmpty ? entry.displayNumber : title;
        segments.add(
          SeriesGuideSegment(
            id: segmentId,
            workId: workId,
            episode: LogicalEpisodeKey(workId, segmentId),
            chapter: MediaChapter(
              index: order,
              title: label,
              start: Duration.zero,
            ),
            kind: entry.type == 0
                ? SeriesGuideSegmentKind.episode
                : SeriesGuideSegmentKind.special,
            order: order,
          ),
        );
        order++;
      }
    }
    if (works.isEmpty) return null;
    final document = SeriesGuideDocument(
      version: 1,
      works: works,
      segments: segments,
    );
    return validateSeriesGuide(document).isValid ? document : null;
  }
}
