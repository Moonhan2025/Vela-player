import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show Listenable, ValueNotifier;
import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../../storage/index.dart' show SqliteLibraryRepository, StreamFavorite;
import '../bangumi_data_fallback_client.dart';
import '../bangumi_discovery_cache.dart';
import '../bangumi_search_client.dart' show HttpBangumiSearchClient, clearDiscoveryStillMemory;
import 'catalog_models.dart';
import 'discovery_filter_query.dart';
import 'offline_discovery.dart';
import 'proxy_transport.dart';

class BangumiDiscoverySnapshot<T> {
  const BangumiDiscoverySnapshot({required this.value, required this.fetchedAt, required this.expiresAt});

  final T value;
  final DateTime fetchedAt;
  final DateTime expiresAt;

  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);
}

class BangumiDiscoveryRefresh<T> {
  const BangumiDiscoveryRefresh({
    required this.status,
    required this.issue,
    required this.httpStatus,
    required this.snapshot,
    required this.attemptedValue,
    required this.preservedPrevious,
    required this.stale,
  });

  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;
  final BangumiDiscoverySnapshot<T>? snapshot;
  final T? attemptedValue;
  final bool preservedPrevious;
  final bool stale;

  bool get isComplete => status == BangumiFetchStatus.complete;
  T? get value => snapshot?.value;
}

typedef BangumiDiscoveryScope = (int, int, String, int, int);

/// On-demand TTL cache for discovery reads. Nothing is fetched at startup;
/// expired snapshots stay readable, and partial/failed refreshes never
/// overwrite a previously stored complete value.
class BangumiDiscoveryStore {
  static void Function(BangumiFetchStatus, BangumiFetchIssue?, BangumiCalendarResult?)? onFeed;
  BangumiDiscoveryStore({
    required this.client,
    DateTime Function()? clock,
    this.ttl = const Duration(minutes: 30),
    this.diskCache,
    Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})>
      Function(LibraryM4Repository repository, {String? cursor, required int limit})? favoritePageReader,
  }) : _favoritePageReader = favoritePageReader ?? _sqliteReader,
       _clock = clock ?? DateTime.now;

  /// Read only. Never signal connectivity or start a remote refresh.
  Future<LocalDiscovery?> localDiscovery({
    DateTime? season, DateTime? week, bool popular = false, String keyword = '',
    List<List<String>> tagGroups = const [], DateTime? from, DateTime? until,
    double? minScore, String? platform, String sort = 'default',
    int limit = 20, int offset = 0, BangumiDataFallbackClient? fallback,
  }) => readLocalDiscovery(this, _clock(), season, week, popular, fallback, DiscoveryFilterQuery(
    keyword: keyword, tagGroups: tagGroups, from: from, until: until, minScore: minScore,
    platform: platform, sort: sort, limit: limit, offset: offset, policy: _feedPolicy,
  ));

  final HttpBangumiSearchClient client;
  final DateTime Function() _clock;
  final Duration ttl;
  final BangumiDiscoveryCache? diskCache;
  static Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})> _sqliteReader(
    SqliteLibraryRepository repo, {String? cursor, required int limit}
  ) => repo.queryFavoritesPage(cursor: cursor, limit: limit);
  final Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})>
      Function(SqliteLibraryRepository repository, {String? cursor, required int limit})? _favoritePageReader;

  bool supportsFavoritesPage(LibraryM4Repository repository) =>
      repository is SqliteLibraryRepository && _favoritePageReader != null;

  Future<({List<StreamFavorite> items, String? nextCursor, bool invalidated})> queryFavoritesPage({
    required LibraryM4Repository repository,
    String? cursor,
    int limit = 20,
  }) async {
    final reader = _favoritePageReader;
    if (repository is! SqliteLibraryRepository || reader == null) {
      throw UnsupportedError('This repository has no favorites cursor');
    }
    if (limit <= 0) throw ArgumentError.value(limit, 'limit');
    return reader(repository, cursor: cursor, limit: limit);
  }

  final _memory = <String, Object>{};
  Object? _memoryScope;
  Map<String, Object> get _cache {
    final current = scope;
    if (_memoryScope != current) {
      _memory.clear();
      _memoryScope = current;
    }
    return _memory;
  }

  // Feed pages follow the same 64-entry LRU policy as search, apart from the
  // episode catalogue quota and of the TTL used for offline fallback.
  BangumiDiscoverySnapshot<T>? _recallFeed<T>(String key) {
    final cache = _cache;
    final hit = cache.remove(key) as BangumiDiscoverySnapshot<T>?;
    if (hit != null) cache[key] = hit;
    return hit;
  }

  void _rememberFeed(String key, Object snapshot) {
    final cache = _cache;
    cache.remove(key);
    cache[key] = snapshot;
    final feeds = cache.keys.where((k) => !k.startsWith('episodes:'));
    if (feeds.length > 64) cache.remove(feeds.first);
  }

  static String _weekKey(DateTime date) =>
      'calendar:${DateTime.utc(date.year, date.month, date.day + 1 - date.weekday)}';

  int _epoch = 0;
  int _nextRefresh = 0;
  final _commits = <String, int>{};
  BangumiDiscoveryScope get scope => (
    _epoch,
    bangumiNetwork.bangumiScopeRevision,
    _policy,
    diskCache?.generation ?? 0,
    BangumiDiscoveryCache.instance.generation,
  );

  String get _feedPolicy =>
      BangumiDiscoveryCache.sourcePolicyHash(baseUrl: client.baseUrl, official: client.officialDefault);

  String get _policy =>
      deriveThumbnailCacheKey('episode-catalog-v1:all:${client.officialDefault}:${client.baseUrl}');
  String _episodeKey(int id) =>
      'episodes:${diskCache?.directory.absolute.path}:$_policy:${diskCache?.generation}:$id';
  final _pending =
      <
        String,
        ({
          Completer<void> stop,
          Set<Object> readers,
          Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> result,
        })
      >{};

  Future<BangumiDiscoverySnapshot<BangumiEpisodeCatalog>?> readCachedEpisodeCatalog(int subjectId) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final key = _episodeKey(subjectId);
    final initial = scope;
    final memory = readEpisodeCatalog(subjectId);
    if (memory != null && !memory.isExpiredAt(_clock()) && _clock().difference(memory.fetchedAt) < ttl) {
      return memory;
    }
    final epoch = _epoch;
    final revision = bangumiNetwork.bangumiScopeRevision;
    final disk = await diskCache?.readEpisodes(subjectId, _policy);
    if (epoch != _epoch ||
        initial != scope ||
        key != _episodeKey(subjectId) ||
        revision != bangumiNetwork.bangumiScopeRevision) {
      return null;
    }
    final latest = readEpisodeCatalog(subjectId);
    if (disk == null || (latest != null && !latest.fetchedAt.isBefore(disk.cachedAt))) return latest;
    final value = BangumiDiscoverySnapshot(
      value: disk.value,
      fetchedAt: disk.cachedAt,
      expiresAt: disk.expiresAt,
    );
    _rememberEpisodes(key, value);
    return value;
  }

  void _rememberEpisodes(String key, BangumiDiscoverySnapshot<BangumiEpisodeCatalog> value) {
    _cache.remove(key);
    _cache[key] = value;
    final keys = _cache.keys.where((k) => k.startsWith('episodes:')).toList();
    if (keys.length > 256) _cache.remove(keys.first);
  }

  final _memoryChanges = ValueNotifier<int>(0);
  Listenable get memoryChanges => _memoryChanges;

  void clearMemoryCache() {
    _epoch++;
    for (final task in _pending.values) {
      if (!task.stop.isCompleted) task.stop.complete();
    }
    _pending.clear();
    _commits.clear();
    _cache.clear();
    clearDiscoveryStillMemory(client);
    _memoryChanges.value++;
  }

  BangumiDiscoverySnapshot<BangumiEpisodeCatalog>? readEpisodeCatalog(int subjectId) {
    final key = _episodeKey(subjectId);
    final value = _cache[key] as BangumiDiscoverySnapshot<BangumiEpisodeCatalog>?;
    if (value != null && _clock().difference(value.fetchedAt) >= const Duration(days: 30)) {
      _cache.remove(key);
      return null;
    }
    return value;
  }

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readCurrentSeason({int limit = 20, int offset = 0}) =>
      _recallFeed(_seasonKey(_clock(), limit, offset));

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readPopular({int limit = 20, int offset = 0}) =>
      _recallFeed('popular:$limit:$offset');

  BangumiSubjectCandidate? cachedSubject(int id) {
    for (final snapshot in _cache.values.toList().reversed) {
      final items = switch (snapshot) {
        BangumiDiscoverySnapshot<BangumiSubjectPage>() => snapshot.value.items,
        BangumiDiscoverySnapshot<BangumiCalendarResult>() => snapshot.value.days.expand((d) => d.items),
        _ => const <BangumiSubjectCandidate>[],
      };
      for (final item in items) {
        if (item.id == id && item.type == 2) return item;
      }
    }
    return null;
  }

  BangumiDiscoverySnapshot<BangumiCalendarResult>? readCalendar() =>
      _recallFeed(_weekKey(_clock()));

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readSearchPage(
    String keyword, {
    int limit = 20,
    int offset = 0,
  }) => _recallFeed(_searchKey(keyword, limit, offset));

  Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> refreshEpisodeCatalog(
    int subjectId, {
    int pageSize = 100,
    int maxPages = 20,
    int? knownCount,
    Future<void>? abortTrigger,
  }) {
    final network = bangumiNetwork;
    if (network.loading) {
      return network.ensureLoaded().then(
        (_) => refreshEpisodeCatalog(
          subjectId,
          pageSize: pageSize,
          maxPages: maxPages,
          knownCount: knownCount,
          abortTrigger: abortTrigger,
        ),
      );
    }
    final key = _episodeKey(subjectId);
    final epoch = _epoch;
    final revision = bangumiNetwork.bangumiScopeRevision;
    final sequence = ++_nextRefresh;
    final initial = scope;
    final flight = '$key:$revision:$pageSize:$maxPages:$knownCount';
    final stop = Completer<void>();
    bool current() =>
        !stop.isCompleted &&
        sequence >= (_commits[key] ?? 0) &&
        epoch == _epoch &&
        initial == scope &&
        key == _episodeKey(subjectId) &&
        revision == bangumiNetwork.bangumiScopeRevision;
    Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> run() async {
      final previous = readEpisodeCatalog(subjectId) ?? await readCachedEpisodeCatalog(subjectId);
      final prior = previous?.value.episodes ?? const <BangumiEpisodeEntry>[];
      final mains = prior.where((e) => e.type == 0).length;
      var result = current()
          ? await client.fetchEpisodeCatalog(
              subjectId,
              pageSize: pageSize,
              maxPages: maxPages,
              knownCount: mains > (knownCount ?? 0) ? mains : knownCount,
              trustedTotal: prior.length,
              abortTrigger: stop.future,
            )
          : null;
      const cancelled = BangumiDiscoveryRefresh<BangumiEpisodeCatalog>(
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.cancelled,
        httpStatus: null,
        snapshot: null,
        attemptedValue: null,
        preservedPrevious: false,
        stale: false,
      );
      if (!current() || result == null) return cancelled;
      final now = _clock();
      // Another flight may have committed while Legacy was in progress.
      final latest = readEpisodeCatalog(subjectId) ?? previous;
      if (latest != null && result.weakerThan(latest.value)) {
        result = result.truncated(latest.value.episodes.length);
      }
      var snapshot = latest;
      var save = result.isComplete && result.episodes.isNotEmpty;
      if (save) {
        _commits[key] = sequence;
        snapshot = BangumiDiscoverySnapshot(value: result, fetchedAt: now, expiresAt: now.add(ttl));
        _rememberEpisodes(key, snapshot);
        final retained = await diskCache?.writeEpisodes(result, _policy, now, current);
        if (!current()) return cancelled;
        if (retained != null) {
          result = result.truncated(retained.value.episodes.length);
          snapshot = BangumiDiscoverySnapshot(
            value: retained.value,
            fetchedAt: retained.cachedAt,
            expiresAt: retained.expiresAt,
          );
          _rememberEpisodes(key, snapshot);
          save = false;
        }
      }
      return BangumiDiscoveryRefresh(
        status: result.status,
        issue: result.issue,
        httpStatus: result.httpStatus,
        snapshot: snapshot,
        attemptedValue: result.isFailed ? null : result,
        preservedPrevious: !save && snapshot != null,
        stale: !save && snapshot?.isExpiredAt(now) == true,
      );
    }

    final task = _pending.putIfAbsent(
      flight,
      () => (
        stop: stop,
        readers: <Object>{},
        result: run().whenComplete(() {
          if (identical(_pending[flight]?.stop, stop)) _pending.remove(flight);
          if (!_pending.keys.any((k) => k.startsWith('$key:'))) _commits.remove(key);
        }),
      ),
    );
    final reader = Object();
    task.readers.add(reader);
    if (abortTrigger == null) return task.result;
    return Future.any([
      task.result,
      abortTrigger.then((_) {
        task.readers.remove(reader);
        if (task.readers.isEmpty && identical(_pending[flight]?.stop, task.stop)) {
          _pending.remove(flight);
          if (!task.stop.isCompleted) task.stop.complete();
        }
        final prior = readEpisodeCatalog(subjectId);
        return BangumiDiscoveryRefresh<BangumiEpisodeCatalog>(
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.cancelled,
          httpStatus: null,
          snapshot: prior,
          attemptedValue: null,
          preservedPrevious: prior != null,
          stale: prior?.isExpiredAt(_clock()) ?? false,
        );
      }),
    ]);
  }

  static ({BangumiSubjectPage? attemptedValue, BangumiFetchStatus status,
    BangumiFetchIssue? issue, int? httpStatus}) _pageResult(BangumiSubjectPage page) => (
    attemptedValue: page.status == BangumiFetchStatus.failed ? null : page,
    status: page.status, issue: page.issue, httpStatus: page.httpStatus,
  );

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshCurrentSeason({
    int limit = 20,
    int offset = 0,
    DateTime? now,
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final date = now ?? _clock();
    final cache = diskCache;
    final key = _seasonKey(date, limit, offset);
    return _refresh<BangumiSubjectPage>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : () => cache.readSubjectPage(key, policy: _feedPolicy),
      writeDisk: cache == null
          ? null
          : (value, stamp) => cache.writeSubjectPage(key, value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () => client.fetchCurrentSeason(
        limit: limit, offset: offset, now: date, abortTrigger: abortTrigger,
      ).then(_pageResult),
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshPopular({
    int limit = 20,
    int offset = 0,
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final cache = diskCache;
    final key = 'popular:$limit:$offset';
    return _refresh<BangumiSubjectPage>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : () => cache.readSubjectPage(key, policy: _feedPolicy),
      writeDisk: cache == null
          ? null
          : (value, stamp) => cache.writeSubjectPage(key, value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () => client.fetchPopular(limit: limit, offset: offset, abortTrigger: abortTrigger).then(_pageResult),
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiCalendarResult>> refreshCalendar({
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final cache = diskCache;
    final key = _weekKey(_clock());
    // Keep the shared disk slot for title lookup. A weekday-only response
    // cannot identify any week other than the one in which it was fetched.
    Future<BangumiDiscoveryCacheEntry<BangumiCalendarResult>?> readWeek() async {
      final entry = await cache?.readCalendar('calendar', policy: _feedPolicy);
      return entry != null && _weekKey(entry.cachedAt) == key ? entry : null;
    }
    return _refresh<BangumiCalendarResult>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : readWeek,
      writeDisk: cache == null
          ? null
          : (value, stamp) => cache.writeCalendar('calendar', value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () async {
        final result = await client.fetchCalendar(abortTrigger: abortTrigger);
        return (
          attemptedValue: result.isComplete ? result : null,
          status: result.status,
          issue: result.issue,
          httpStatus: result.httpStatus,
        );
      },
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshSearchPage(
    String keyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) {
    return _refresh<BangumiSubjectPage>(
      key: _searchKey(keyword, limit, offset),
      fetch: () => client.searchAnimeBasePage(
        keyword, bypassCache: bypassCache, limit: limit, offset: offset, abortTrigger: abortTrigger,
      ).then(_pageResult),
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshIndex({
    String keyword = '',
    List<List<String>> tagGroups = const [],
    DateTime? from,
    DateTime? until,
    double? minScore,
    String? platform,
    String sort = 'default',
    int limit = 20,
    int offset = 0,
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final query = DiscoveryFilterQuery(
      keyword: keyword, tagGroups: tagGroups, from: from, until: until,
      minScore: minScore, platform: platform, sort: sort, limit: limit, offset: offset,
      policy: _feedPolicy,
    );
    // Keep text searches in memory only, as in refreshSearchPage.
    final cache = query.discovery ? diskCache : null;
    final key = query.key;
    return _refresh<BangumiSubjectPage>(
      key: key,
      forceRefresh: forceRefresh,
      memoryFirst: true,
      readDisk: cache == null ? null : () => cache.readSubjectPage(key, policy: query.policy),
      writeDisk: cache == null ? null :
          (value, stamp) => cache.writeSubjectPage(key, value, policy: query.policy, requestStamp: stamp),
      fetch: () async {
        final page = query.discovery
            ? await client.fetchPopular(limit: limit, offset: offset, abortTrigger: abortTrigger)
            : await client.searchAnimeBasePage(query.keyword, bypassCache: forceRefresh,
                limit: limit, offset: offset, abortTrigger: abortTrigger);
        return _pageResult(query.project(page));
      },
    );
  }

  Future<BangumiDiscoveryRefresh<T>> _refresh<T>({
    required String key,
    bool memoryFirst = false,
    bool forceRefresh = false,
    Future<BangumiDiscoveryCacheEntry<T>?> Function()? readDisk,
    Future<void> Function(T value, int stamp)? writeDisk,
    required Future<
      ({T? attemptedValue, BangumiFetchStatus status, BangumiFetchIssue? issue, int? httpStatus})
    >
    Function()
    fetch,
  }) async {
    if (bangumiNetwork.loading) await bangumiNetwork.ensureLoaded();
    final before = scope;
    final sample = writeDisk == null ? null : await diskCache!.sampleFeedGeneration();
    final requestStamp = sample?.$1;
    final initial = scope;
    BangumiDiscoveryRefresh<T> cancelled() => BangumiDiscoveryRefresh<T>(
      status: BangumiFetchStatus.failed,
      issue: BangumiFetchIssue.cancelled,
      httpStatus: null,
      snapshot: null,
      attemptedValue: null,
      preservedPrevious: false,
      stale: false,
    );
    // A remote marker change observed by this sample may advance the cache
    // generation. Any independent scope change still retires the request.
    final shared = diskCache?.sharesDirectory(BangumiDiscoveryCache.instance) ?? false;
    final expected = (before.$1, before.$2, before.$3, sample?.$2 ?? before.$4,
        shared ? sample?.$2 ?? before.$5 : before.$5);
    bool retired() => initial != scope || key.startsWith('calendar:') && _weekKey(_clock()) != key;
    if (expected != initial || retired()) return cancelled();
    var previous = requestStamp == -1 ? null : _recallFeed<T>(key);
    final nowBeforeFetch = _clock();
    if ((memoryFirst || readDisk != null) && !forceRefresh) {
      if (requestStamp != -1 && previous != null && !previous.isExpiredAt(nowBeforeFetch)) {
        return BangumiDiscoveryRefresh<T>(
          status: BangumiFetchStatus.complete,
          issue: null,
          httpStatus: 200,
          snapshot: previous,
          attemptedValue: previous.value,
          preservedPrevious: true,
          stale: false,
        );
      }
    }
    if (readDisk != null && !forceRefresh && requestStamp != -1) {
      final diskEntry = await readDisk();
      if (retired()) return cancelled();
      if (diskEntry != null) {
        final diskSnapshot = BangumiDiscoverySnapshot<T>(
          value: diskEntry.value,
          fetchedAt: diskEntry.cachedAt,
          expiresAt: diskEntry.expiresAt,
        );
        previous ??= diskSnapshot;
        if (!diskEntry.isExpiredAt(nowBeforeFetch)) {
          _rememberFeed(key, diskSnapshot);
          return BangumiDiscoveryRefresh<T>(
            status: BangumiFetchStatus.complete,
            issue: null,
            httpStatus: 200,
            snapshot: diskSnapshot,
            attemptedValue: diskSnapshot.value,
            preservedPrevious: true,
            stale: false,
          );
        }
      }
    }
    final report = onFeed;
    final attempt = await fetch();
    if (retired()) return cancelled();
    if (attempt.status != BangumiFetchStatus.complete && requestStamp != null &&
        await diskCache!.captureFeedStamp() != requestStamp) {
      return cancelled();
    }
    final now = _clock();
    if (retired()) return cancelled();
    final feed = attempt.attemptedValue;
    report?.call(attempt.status, attempt.issue, feed is BangumiCalendarResult ? feed : null);
    if (attempt.status == BangumiFetchStatus.complete && attempt.attemptedValue != null) {
      final value = attempt.attemptedValue as T;
      final effectiveTtl = writeDisk != null ? (diskCache?.ttl ?? ttl) : ttl;
      final snapshot = BangumiDiscoverySnapshot<T>(
        value: value,
        fetchedAt: now,
        expiresAt: now.add(effectiveTtl),
      );
      if (writeDisk != null) {
        await writeDisk(value, requestStamp!);
        if (retired()) return cancelled();
      }
      _rememberFeed(key, snapshot);
      return BangumiDiscoveryRefresh<T>(
        status: attempt.status,
        issue: attempt.issue,
        httpStatus: attempt.httpStatus,
        snapshot: snapshot,
        attemptedValue: attempt.attemptedValue,
        preservedPrevious: false,
        stale: false,
      );
    }
    if (previous == null && readDisk != null && requestStamp != -1) {
      final diskEntry = await readDisk();
      if (retired()) return cancelled();
      if (diskEntry != null) {
        previous = BangumiDiscoverySnapshot<T>(
          value: diskEntry.value,
          fetchedAt: diskEntry.cachedAt,
          expiresAt: diskEntry.expiresAt,
        );
      }
    }
    return BangumiDiscoveryRefresh<T>(
      status: attempt.status,
      issue: attempt.issue,
      httpStatus: attempt.httpStatus,
      snapshot: previous,
      attemptedValue: attempt.attemptedValue,
      preservedPrevious: previous != null,
      stale: previous != null && previous.isExpiredAt(now),
    );
  }

  static String _seasonKey(DateTime date, int limit, int offset) {
    final quarter = ((date.month - 1) ~/ 3) + 1;
    return 'season:${date.year}-$quarter:$limit:$offset';
  }

  static String _searchKey(String keyword, int limit, int offset) =>
      'search:${keyword.trim().toLowerCase()}:$limit:$offset';
}

// Bangumi serves relations separately from /v0/subjects/{id}. Only anime
// season links count. Adaptations, remakes and spin-offs are distinct works.
typedef StreamSeasonRelations = ({Set<int> ids, bool hasPrequel});

Future<StreamSeasonRelations?> loadStreamSeasonRelations(
  HttpBangumiSearchClient client,
  int subjectId, {
  Future<void>? abortTrigger,
  http.Client? transport,
}) async {
  if (subjectId <= 0) return null;
  final network = bangumiNetwork;
  if (network.loading) await network.ensureLoaded();
  final revision = network.revision;
  http.Client? owned;
  try {
    final connection = transport ?? (owned = await HttpBangumiSearchClient.createProxiedClient());
    final request =
        http.AbortableRequest(
            'GET',
            Uri.parse('${client.baseUrl}/v0/subjects/$subjectId/subjects'),
            abortTrigger: abortTrigger,
          )
          ..followRedirects = false
          ..headers['User-Agent'] = HttpBangumiSearchClient.userAgent;
    if (network.revision != revision || !client.allowsUri(request.url)) return null;
    final response = await connection.send(request).then(http.Response.fromStream).timeout(client.timeout);
    if (revision != network.revision || response.statusCode != 200) return null;
    final rows = jsonDecode(utf8.decode(response.bodyBytes));
    if (rows is! List) return null;
    final ids = <int>{};
    var prequel = false;
    for (final row in rows.whereType<Map<String, Object?>>()) {
      final id = row['id'];
      if (row['type'] != 2 || id is! int || id <= 0 || id == subjectId) continue;
      switch (row['relation']?.toString().trim().toLowerCase()) {
        case '前传' || '前傳' || 'prequel':
          prequel = true;
          ids.add(id);
        case '续集' || '續集' || '续作' || 'sequel' || '关联系列' || 'series':
          ids.add(id);
      }
    }
    return (ids: Set<int>.unmodifiable(ids), hasPrequel: prequel);
  } catch (_) {
    return null;
  } finally {
    owned?.close();
  }
}
