import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'bangumi/catalog_models.dart';
import 'bangumi/discovery_feeds.dart';
import 'bangumi/discovery_store.dart' show BangumiDiscoveryStore;
import 'bangumi/episode_catalog.dart';
import 'bangumi/episode_stills.dart';
import 'bangumi/metadata_readers.dart';
import 'bangumi/proxy_transport.dart';
import 'bangumi/request_transport.dart';
import 'bangumi/subject_details.dart';
import 'bangumi_data_fallback_client.dart';
import 'bangumi_series_graph.dart';
import 'episode_still_cache.dart';

export 'bangumi/catalog_models.dart'
    show
        EpisodeStillTargets,
        BangumiSubjectLookup,
        BangumiFetchStatus,
        BangumiFetchIssue,
        BangumiEpisodeEntry,
        BangumiEpisodeCatalog,
        BangumiSubjectPage,
        BangumiCalendarDay,
        BangumiCalendarResult,
        BangumiConnectivityResult,
        BangumiSearchMetadata;
export 'bangumi/discovery_store.dart'
    show
        BangumiDiscoverySnapshot,
        BangumiDiscoveryRefresh,
        BangumiDiscoveryScope,
        BangumiDiscoveryStore,
        StreamSeasonRelations,
        loadStreamSeasonRelations;
export 'bangumi/proxy_transport.dart' show ProxyAwareHttpClientProvider;
export 'bangumi/subject_details.dart'
    show
        BangumiSubjectRating,
        BangumiSubjectTag,
        BangumiSubjectCollectionStats,
        BangumiSubjectDetail,
        mergeSearchResults;

// A discovery reset drops only the projections in memory, without invalidating
// individual subjects or deleting their persisted mappings.
void clearDiscoveryStillMemory(HttpBangumiSearchClient client) => client._stills.clearMemory();

/// Thin HTTP adapter for the official Bangumi subject search API.
///
/// Reuse audit (AGENTS.md §7): `package:http` is already a dependency and the
/// injectable-client + `.timeout()` + silent-failure pattern mirrors
/// `ReleaseUpdateChecker` (`src/app/release_update_check.dart`). The
/// `DanmuApiSidecarClient` request chain targets local danmu_api sidecar
/// servers for danmaku binding and cannot be reused for official `api.bgm.tv`
/// title lookups.
///
/// Privacy: only the path-free `cleanKeyword` produced by
/// [BangumiTitleMatcher] / `MediaTitleSanitizer` is ever transmitted; this
/// adapter never inspects or concatenates local file paths.
class HttpBangumiSearchClient implements AbortableBangumiSearchClient {
  HttpBangumiSearchClient({
    BangumiDataFallbackClient? fallback,
    Directory? stillDirectory,
    http.Client? client,
    String? baseUrl,
    this.timeout = const Duration(seconds: 15),
    DateTime Function()? clock,
    ProxyAwareHttpClientProvider? proxyClientProvider,
  }) {
    final source = fallback ?? (client == null ? BangumiDataFallbackClient.shared : null);
    offlineSource = source;
    final disk = client == null || stillDirectory != null ? EpisodeStillCache(stillDirectory) : null;
    final now = clock ?? DateTime.now;
    _transport = BangumiProxyTransport(
      client: client,
      explicitBaseUrl: baseUrl,
      readBaseUrl: () => this.baseUrl,
      isOfficial: () => officialDefault,
      allowsUri: allowsUri,
      requestTimeout: () => timeout,
      parseCandidate: parseCandidate,
      clock: clock,
      proxyClientProvider: proxyClientProvider,
    );
    final requests = BangumiRequests(_transport);
    _details = BangumiSubjectDetails(requests, now, _transport);
    _feeds = BangumiDiscoveryFeeds(requests, now, () => searchUri, cachedSeriesGraph);
    _episodes = BangumiEpisodeRequests(requests, _details);
    _stills = BangumiEpisodeStills(requests, _details, now, source, disk);
    _metadata = BangumiMetadataReaders(_transport, _details, source);
  }

  late final BangumiDataFallbackClient? offlineSource;
  // Graph and pages arrive in either order. Keep only this client's bounded
  // working set. A new network policy, file or external withdrawal retires it.
  final _pages = <int, BangumiEpisodeCatalog>{};
  final _pendingEvidence = <(bool, int), Object>{};
  BangumiSeriesGraph? _graph;
  (int, int)? _scope;

  (int, int) get _currentScope => (bangumiNetwork.bangumiScopeRevision, offlineSource!.catalogRevision);

  bool Function() _observe(int id, {bool graph = false}) {
    if (offlineSource == null) return () => false;
    if (_scope != _currentScope) {
      _pages.clear();
      _pendingEvidence.clear();
      _graph = null;
      _scope = _currentScope;
    }
    final key = (graph, id);
    final ticket = _pendingEvidence[key] = Object();
    return () {
      if (_pendingEvidence[key] != ticket) return false;
      _pendingEvidence.remove(key);
      return _scope == _currentScope;
    };
  }

  void _publishEvidence(BangumiSeriesGraph graph) {
    final source = offlineSource!;
    source.replaceOfflineEvidence(
      identityVersion: source.catalogRevision + 2,
      graph: graph,
      catalogs: graph.nodes.map((n) => _pages[n.subject.id]).nonNulls,
    );
    _scope = _currentScope;
  }
  late final BangumiMetadataReaders _metadata;
  late final BangumiProxyTransport _transport;
  late final BangumiSubjectDetails _details;
  late final BangumiDiscoveryFeeds _feeds;
  late final BangumiEpisodeRequests _episodes;
  late final BangumiEpisodeStills _stills;

  /// The effective API root follows network settings unless explicitly overridden.
  String get baseUrl => _transport.configuredBaseUrl;

  bool get officialDefault => _transport.usesOfficialRoot;

  bool allowsUri(Uri uri) => _transport.acceptsUri(uri);

  /// Per-request upper bound, defaulting to 15 seconds.
  final Duration timeout;

  static const String userAgent = BangumiProxyTransport.userAgent;
  static bool get searchUnavailable => BangumiRequests.searchUnavailable;
  static String get requestDiagnostics => BangumiRequests.requestDiagnostics;

  static Future<http.Client> createProxiedClient() => BangumiProxyTransport.createProxiedClient();

  /// The exact endpoint queried; exposed so tests can assert the contract.
  Uri get searchUri => Uri.parse('$baseUrl/v0/search/subjects?limit=10');

  Future<BangumiConnectivityResult> testConnectivity({Duration? timeout}) =>
      _transport.testConnectivity(timeout: timeout);

  /// Create once per policy/session, after network settings have loaded.
  /// Subject keys are `bangumi:<id>` or canonical positive decimal IDs.
  /// Episode chains use `bangumi:<subjectId>:episode:<externalId>`.
  /// [source] must only inspect the already available media catalogue.
  MetadataChain metadataChain({
    BangumiDiscoveryStore? store,
    bool episodes = false,
    MetadataPatch? Function(String key)? source,
    MetadataRead? secondary,
    Duration budget = const Duration(seconds: 2),
  }) {
    if (store != null && !identical(store.client, this)) {
      throw ArgumentError('The discovery store belongs to another client');
    }
    return _metadata.chain(
      client: this,
      store: store,
      episodes: episodes,
      source: source,
      secondary: secondary,
      budget: budget,
    );
  }

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) => _feeds.searchAnime(cleanKeyword, abortTrigger: abortTrigger, bypassCache: bypassCache);

  Future<Map<int, String>> episodeTitles(int id, {Future<void>? abortTrigger}) async {
    final catalog = await fetchEpisodeCatalog(id, mainOnly: true, abortTrigger: abortTrigger);
    if (!catalog.isComplete) {
      if (abortTrigger != null) throw const HttpException('Episode list unavailable');
      return {};
    }
    final result = <int, String>{};
    for (final item in catalog.episodes.where((e) => e.type == 0)) {
      final sort = item.rawSort;
      if (sort != sort.toInt() || result.containsKey(sort)) return {};
      result[sort.toInt()] = item.title;
    }
    return result;
  }

  /// Redirects are evidence of an obsolete binding. Never follow Location.
  Future<BangumiSubjectLookup> lookupAnimeSubject(int id, {Future<void>? abortTrigger}) =>
      _details.lookupAnimeSubject(id, abortTrigger: abortTrigger);

  Future<BangumiSubjectDetail?> streamSubjectDetail(
    int id, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) => _details.streamSubjectDetail(
    id,
    abortTrigger: abortTrigger,
    bypassCache: bypassCache,
    fetchDetail: fetchSubjectDetail,
  );

  /// Fetches rich subject detail (summary, rating distribution, tags,
  /// collection stats, studio) with a session-level memory cache. Returns
  /// `null` silently on any error so detail view & playback never block.
  Future<BangumiSubjectDetail?> fetchSubjectDetail(
    int subjectId, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) => _details.fetchSubjectDetail(subjectId, abortTrigger: abortTrigger, bypassCache: bypassCache);

  /// On-demand cast or staff. A valid empty list is distinct from a failed request.
  Future<List<({String name, String role, String? imageUrl, String? actor})>?> fetchSubjectCredits(
    int subjectId, {
    required bool characters,
    Future<void>? abortTrigger,
  }) => _details.fetchSubjectCredits(subjectId, characters: characters, abortTrigger: abortTrigger);

  /// Full typed episode catalogue with paging. All episode types are returned
  /// (no `type` query filter); duplicate sorts are preserved. Partial/failed
  /// results are reported explicitly and never masquerade as complete.
  Future<BangumiEpisodeCatalog> fetchEpisodeCatalog(
    int subjectId, {
    int pageSize = 100,
    int maxPages = 20,
    int? knownCount,
    int trustedTotal = 0,
    bool mainOnly = false,
    Future<void>? abortTrigger,
  }) async {
    final current = _observe(subjectId);
    final page = await _episodes.fetchEpisodeCatalog(
      subjectId,
      pageSize: pageSize,
      maxPages: maxPages,
      knownCount: knownCount,
      trustedTotal: trustedTotal,
      mainOnly: mainOnly,
      abortTrigger: abortTrigger,
    );
    if (current() && page.isComplete && page.issue == null) {
      _pages.remove(subjectId);
      _pages[subjectId] = page;
      if (_pages.length > 40) _pages.remove(_pages.keys.first);
      final graph = _graph;
      if (graph != null && graph.nodes.any((n) => n.subject.id == subjectId)) {
        _publishEvidence(graph);
      }
    }
    return page;
  }

  Future<BangumiSubjectPage> searchAnimePage(
    String cleanKeyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) => _feeds.searchPage(
    cleanKeyword,
    baseOnly: false,
    bypassCache: bypassCache,
    limit: limit,
    offset: offset,
    abortTrigger: abortTrigger,
  );

  Future<BangumiSubjectPage> searchAnimeBasePage(
    String cleanKeyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) => _feeds.searchPage(
    cleanKeyword,
    baseOnly: true,
    bypassCache: bypassCache,
    limit: limit,
    offset: offset,
    abortTrigger: abortTrigger,
  );

  BangumiSeriesGraph? cachedSeriesGraph(int subjectId) => _feeds.cachedSeriesGraph(subjectId);

  Future<BangumiSeriesGraph?> fetchSeriesGraph(
    BangumiSubjectCandidate root, {
    bool bypassCache = false,
    Future<void>? abortTrigger,
  }) async {
    final current = _observe(0, graph: true);
    final graph = await _feeds.fetchSeriesGraph(root, bypassCache: bypassCache, abortTrigger: abortTrigger);
    if (current() && graph != null && !identical(graph, _graph)) {
      _graph = graph;
      _publishEvidence(graph);
    }
    return graph;
  }

  Future<BangumiSubjectPage> fetchCurrentSeason({
    int limit = 20,
    int offset = 0,
    DateTime? now,
    Future<void>? abortTrigger,
  }) => _feeds.fetchCurrentSeason(limit: limit, offset: offset, now: now, abortTrigger: abortTrigger);

  Future<BangumiSubjectPage> fetchPopular({int limit = 20, int offset = 0, Future<void>? abortTrigger}) =>
      _feeds.fetchPopular(limit: limit, offset: offset, abortTrigger: abortTrigger);

  Future<BangumiCalendarResult> fetchCalendar({Future<void>? abortTrigger}) =>
      _feeds.fetchCalendar(abortTrigger: abortTrigger);

  void clearEpisodeStillsCache(int subjectId) => _stills.clearEpisodeStillsCache(subjectId);

  Future<Map<int, String>> fetchEpisodeStills(
    int subjectId, {
    String? name,
    String? nameCn,
    List<String> aliases = const [],
    int? year,
    int? episodeCount,
    String? format,
    Map<int, DateTime?> airDates = const {},
    bool catalogComplete = false,
    int? seasonNumber,
    Future<void>? abortTrigger,
  }) => _stills.fetchEpisodeStills(
    subjectId,
    name: name,
    nameCn: nameCn,
    aliases: aliases,
    year: year,
    episodeCount: episodeCount,
    format: format,
    airDates: airDates,
    catalogComplete: catalogComplete,
    seasonNumber: seasonNumber,
    abortTrigger: abortTrigger,
  );

  /// Releases the client owned by this adapter (no-op for injected clients).
  void close() {
    _pendingEvidence.clear();
    _pages.clear();
    _graph = null;
    _metadata.close();
    _episodes.cancelAll();
    _feeds.cancelSeriesFlights();
    _transport.close();
  }
}
