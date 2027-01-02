import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import '../media/bangumi/index.dart';
import 'stream_play/index.dart';
import '../storage/index.dart';
import 'desktop_library.dart';

typedef RemoteAdapterFactory = RemoteMediaSourceAdapter? Function(
  MediaSourceEndpoint endpoint,
  CredentialStore? credentialStore,
);

@immutable
final class EpisodePlaybackPlan {
  const EpisodePlaybackPlan({
    required this.logicalKey,
    required this.candidates,
    required this.facts,
    required this.endpointsById,
    this.series,
    this.episode,
    this.preference,
    this.resumeSourceLost = false,
    this.resumeSource,
  });

  final LogicalEpisodeKey logicalKey;
  final List<SourceItemRef> candidates;
  final Map<SourceItemKey, SourceItemFacts> facts;
  final Map<String, MediaSourceEndpoint> endpointsById;
  final LibrarySeriesRecord? series;
  final LibraryEpisodeRecord? episode;
  final SeriesPreference? preference;
  final bool resumeSourceLost;
  final SourceItemKey? resumeSource;
}

final class LegacyLocalResumeProof {
  const LegacyLocalResumeProof({
    required this.sourceKey,
    this.positionMs,
    this.at,
  });

  final SourceItemKey sourceKey;
  final int? positionMs;
  final DateTime? at;
}

@immutable
final class WorkspaceScanSummary {
  const WorkspaceScanSummary({
    required this.endpointId,
    required this.succeeded,
    this.cancelled = false,
    this.itemCount = 0,
    this.relinked = 0,
    this.review = 0,
    this.connectionStatus,
    this.message,
  });

  final String endpointId;
  final bool succeeded;
  final bool cancelled;
  final int itemCount;
  final int relinked;
  final int review;
  final ConnectionStatus? connectionStatus;
  final String? message;
}

/// Lazy workspace coordinator owning M2 catalog queries, endpoint/credential
/// management, incremental local/remote scans, cover/hero lazy builders,
/// reversible 3A merge/split operations, and Sessions outbox flushing.
///
/// Cold-start safe: constructing this coordinator never opens SQLite, never
/// reads credentials, never spawns isolates, and never performs network I/O.
class WorkspaceLibraryCoordinator {
  WorkspaceLibraryCoordinator({
    DesktopLibrary? library,
    LibraryCatalogRepository? catalogRepository,
    CredentialStore? credentialStore,
    VelaDataDir? dataDir,
    RecentThumbCache? thumbCache,
    LocalLibraryScanner? localScanner,
    HeroBackdropBuilder? heroBackdropBuilder,
    LibraryCoverResolver? coverResolver,
    RemoteAdapterFactory? remoteAdapterFactory,
    DateTime Function()? nowUtc,
    this._onSeriesPreferenceUpdated,
    this._onCatalogMutated,
  }) : _library = library,
       _injectedRepository = catalogRepository,
       _injectedCredentialStore = credentialStore,
       _dataDir = dataDir ?? library?.dataDir,
       _injectedThumbCache = thumbCache,
       _injectedScanner = localScanner,
       _injectedHeroBackdropBuilder = heroBackdropBuilder,
       _injectedCoverResolver = coverResolver,
       _remoteAdapterFactory = remoteAdapterFactory ?? defaultRemoteAdapterFactory,
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  final DesktopLibrary? _library;
  final LibraryCatalogRepository? _injectedRepository;
  final CredentialStore? _injectedCredentialStore;
  final VelaDataDir? _dataDir;
  final RecentThumbCache? _injectedThumbCache;
  final LocalLibraryScanner? _injectedScanner;
  final HeroBackdropBuilder? _injectedHeroBackdropBuilder;
  LibraryCoverResolver? _injectedCoverResolver;
  final RemoteAdapterFactory _remoteAdapterFactory;
  final DateTime Function() _nowUtc;
  final FutureOr<void> Function(String resolvedSeriesId)?
      _onSeriesPreferenceUpdated;
  final void Function(List<String> seriesIds)? _onCatalogMutated;

  CredentialStore? _ownedCredentialStore;
  RecentThumbCache? _ownedThumbCache;
  LocalLibraryScanner? _ownedScanner;
  HeroBackdropBuilder? _ownedHeroBackdropBuilder;
  LibraryCoverResolver? _ownedCoverResolver;
  PlaybackReportFlushService? _flushService;
  LibraryCatalogRepository? _flushRepo;

  final Map<String, RemoteMediaSourceAdapter> _adapterCache =
      <String, RemoteMediaSourceAdapter>{};
  final Map<String, MediaSourceEndpoint> _endpointCache =
      <String, MediaSourceEndpoint>{};
  final _activeScans = <int, String>{};
  final ValueNotifier<int> _catalogRevision = ValueNotifier<int>(0);
  final _activity = ValueNotifier<({LogicalEpisodeKey episode, int seq, bool committed})?>(null);
  ValueListenable<({LogicalEpisodeKey episode, int seq, bool committed})?> get activityListenable => _activity;
  void _notifyActivity(LogicalEpisodeKey key, {required bool committed}) {
    if (!_disposed) {
      _activity.value = (episode: key, seq: (_activity.value?.seq ?? 0) + 1, committed: committed);
    }
  }

  void progressCommitted(LogicalEpisodeKey key) => _notifyActivity(key, committed: true);

  // Bounded local bookmarks, independent of watch statistics and remote reports.
  // v1 timestamp-only entries remain readable. Never persist stream URIs.
  var _opened = <String, ({int at, int? position, int duration, int? revision, bool ed, String? source})>{};
  final _digests = <LogicalEpisodeKey, String>{};
  late final _openedPath = _dataDir == null ? null : File(_effectiveDataDir.child('recent_opens.json'));
  late final _openedFile = _openedPath == null ? null : VersionedFileStore(
      fileName: 'recent_opens.json', schemaVersion: 1, file: _openedPath);
  Future<void>? _loadedOpens;
  Future<void> loadRecentOpens() => _loadedOpens ??= () async {
    // A fresh profile can render its catalog without pending disk work.
    if (_openedPath?.existsSync() != true) return;
    final Map<String, Object?>? saved;
    try {
      saved = await _openedFile?.read();
    } on FileSystemException {
      return;
    }
    if (saved == null) return;
    for (final entry in saved.entries.take(200)) {
      final value = entry.value;
      final at = value is Map ? value['at'] : value;
      if (at is! int || at <= 0 || at > 8640000000000000) continue;
      final pos = value is Map ? value['positionMs'] : null;
      final dur = value is Map ? value['durationMs'] : null;
      final revision = value is Map ? value['revision'] : null;
      _opened[entry.key] = (
        at: at, revision: revision is int ? revision : null,
        ed: value is Map && value['terminalEd'] == true,
        source: value is Map && value['source'] is String ? value['source'] as String : null,
        position: pos is int && pos >= 0 ? pos : null,
        duration: dur is int && dur > 0 ? dur : 0,
      );
    }
  }();

  String _openKey(LogicalEpisodeKey key) {
    if (_digests.length >= 4096) _digests.clear();
    return _digests.putIfAbsent(key, () => deriveThumbnailCacheKey(
      '${key.resolvedSeriesId.length}:${key.resolvedSeriesId}${key.episodeKey}'));
  }

  String _sourceDigest(SourceItemKey key, [SourceItemFacts? facts]) {
    final id = deriveThumbnailCacheKey('${key.endpointId.length}:${key.endpointId}${key.providerItemId}');
    if (facts?.fileSizeBytes == null && facts?.modifiedAt == null && facts?.etag == null) return id;
    return '$id.${deriveThumbnailCacheKey('${facts?.fileSizeBytes}:${facts?.modifiedAt?.millisecondsSinceEpoch}:${facts?.etag}')}';
  }

  int? bookmarkRevision(LogicalEpisodeKey key) => _opened[_openKey(key)]?.revision;

  // Size and time can veto a resume. They never establish a shared timeline.
  bool matchesBookmark(LogicalEpisodeKey key, SourceItemRef source, SourceItemFacts? facts) {
    final mark = _opened[_openKey(key)];
    if (mark?.source?.contains('.') == true) return mark!.source == _sourceDigest(source.key, facts);
    return (mark?.source == null || mark!.source == _sourceDigest(source.key)) &&
        (mark == null || (facts?.modifiedAt?.millisecondsSinceEpoch ?? 0) <= mark.at);
  }

  Future<void> recordOpened(LogicalEpisodeKey key, DateTime at, {
    int? positionMs, int durationMs = 0, int? revision, bool terminalEd = false,
    SourceItemKey? source, SourceItemFacts? sourceFacts,
  }) async {
    await loadRecentOpens();
    return _updateOpened(key, at.millisecondsSinceEpoch, positionMs, durationMs, revision, terminalEd,
        source == null ? null : _sourceDigest(source, sourceFacts));
  }

  // Serialize snapshot creation as well as file writes. Never expose a
  // relocation before it is durable or leak it into the next episode's save.
  Future<void>? _savingOpens;
  Future<void> _updateOpened(LogicalEpisodeKey key, int at, int? positionMs, int durationMs, int? revision,
      bool terminalEd, String? source, {bool Function()? canRelocate}) async {
    final prior = _savingOpens, done = Completer<void>();
    _savingOpens = done.future;
    try {
      if (prior != null) await prior;
      if (canRelocate != null && !canRelocate()) return;
      final digest = _openKey(key);
      final next = Map.of(_opened);
      if (canRelocate == null) next.remove(digest);
      next[digest] = (at: at, position: positionMs, duration: durationMs, revision: revision,
          ed: terminalEd, source: source ?? _opened[digest]?.source);
      if (next.length > 200) next.remove(next.keys.first);
      await _openedFile?.write(next.map((k, v) => MapEntry(k, v.position == null
          ? v.at : {'at': v.at, 'positionMs': v.position, 'durationMs': v.duration, 'revision': v.revision,
            if (v.ed) 'terminalEd': true, if (v.source != null) 'source': v.source})));
      _opened = next;
      if (canRelocate == null) _notifyActivity(key, committed: false);
    } finally {
      done.complete();
      if (_savingOpens == done.future) _savingOpens = null;
    }
  }

  Future<DateTime? Function(LogicalEpisodeKey)> openedSnapshot() async {
    await loadRecentOpens();
    // A read following first output observes the completed save or its rollback.
    if (_savingOpens != null) await _savingOpens;
    final opened = _opened.map((k, v) => MapEntry(k, v.at));
    return (LogicalEpisodeKey key) {
      final t = opened[_openKey(key)];
      return t == null ? null : DateTime.fromMillisecondsSinceEpoch(t);
    };
  }

  /// Read-only resume view. Never commit these rows or use them for reports.
  /// A newer catalog commit (including completion) supersedes the bookmark.
  List<LibraryEpisodeRecord> resumeProjection(List<LibraryEpisodeRecord> rows) {
    if (_opened.isEmpty) return rows;
    return rows.map(resumeEpisode).toList(growable: false);
  }

  LibraryEpisodeRecord resumeEpisode(LibraryEpisodeRecord row) {
    if (_opened.isEmpty) return row;
    final id = row.seriesCanonicalId;
    if (!LogicalEpisodeKey.isValid(id, row.episodeKey)) return row;
    final mark = _opened[_openKey(LogicalEpisodeKey(id, row.episodeKey))];
    if (mark == null || (mark.revision != null && row.revision != mark.revision) ||
        mark.at < (row.lastWatchedAt?.millisecondsSinceEpoch ?? 0) ||
        (mark.at == row.lastWatchedAt?.millisecondsSinceEpoch &&
            !(mark.ed && mark.revision == row.revision && mark.position == row.lastPositionMs))) {
      return row;
    }
    final duration = mark.duration > 0 ? mark.duration : row.durationMs;
    final position = mark.position ?? (row.completed ? 0 : row.lastPositionMs);
    // Scrubbing to the credits without watching cannot complete a feature.
    final nearEnd = EffectiveWatchPolicy.completed(positionMs: position, durationMs: duration);
    return LibraryEpisodeRecord(
      seriesCanonicalId: id, episodeKey: row.episodeKey, title: row.title,
      seasonNumber: row.seasonNumber, episodeNumber: row.episodeNumber,
      updatedAt: row.updatedAt, revision: row.revision,
      lastWatchedAt: DateTime.fromMillisecondsSinceEpoch(mark.at, isUtc: true),
      lastPositionMs: nearEnd ? 0 : position, durationMs: duration,
      recommendNext: mark.ed && !nearEnd && !row.completed,
    );
  }

  Future<DateTime?> lastOpened(LogicalEpisodeKey key) async =>
      (await openedSnapshot())(key);

  int _scanSeq = 0;
  int _overrideSeqSalt = 0;
  bool _disposed = false;

  ValueListenable<int> get catalogRevisionListenable => _catalogRevision;

  static RemoteMediaSourceAdapter? defaultRemoteAdapterFactory(
    MediaSourceEndpoint endpoint,
    CredentialStore? credentialStore,
  ) {
    if (endpoint.kind != MediaSourceKind.privateCloud) return null;
    return switch (endpoint.protocol) {
      MediaSourceProtocol.webdav => WebdavMediaSourceAdapter(
        endpoint: endpoint,
        credentialStore: credentialStore,
      ),
      MediaSourceProtocol.emby => EmbyMediaSourceAdapter(
        endpoint: endpoint,
        credentialStore: credentialStore,
      ),
      MediaSourceProtocol.jellyfin => JellyfinMediaSourceAdapter(
        endpoint: endpoint,
        credentialStore: credentialStore,
      ),
      _ => null,
    };
  }

  VelaDataDir get _effectiveDataDir => _dataDir ?? VelaDataDir.current();

  CredentialStore get credentialStore =>
      _injectedCredentialStore ??
      (_ownedCredentialStore ??= Win32DpapiCredentialStore(
        dataDir: _effectiveDataDir,
      ));

  RecentThumbCache get thumbCache =>
      _injectedThumbCache ??
      (_ownedThumbCache ??= RecentThumbCache(dataDir: _effectiveDataDir));

  HeroBackdropBuilder get heroBackdropBuilder =>
      _injectedHeroBackdropBuilder ??
      (_ownedHeroBackdropBuilder ??= HeroBackdropBuilder());

  @visibleForTesting
  void overrideCoverResolverForTesting(LibraryCoverResolver? resolver) {
    _injectedCoverResolver = resolver;
  }

  LibraryCoverResolver getCoverResolver({String? libmpvPath}) =>
      _injectedCoverResolver ??
      (_ownedCoverResolver ??= LibraryCoverResolver(
        thumbCache: thumbCache,
        heroFrameCache: RecentThumbCache(dataDir: _effectiveDataDir, maxImageDimension: 1920, heroFrames: true),
        libmpvPath: libmpvPath,
        remoteCoverFetcher: fetchRemoteCover,
      ));

  /// Downloads a remote cover URL into [cache]. Emby/Jellyfin `/Items/<id>/Images/Primary`
  /// URLs are fetched via authenticated header requests inside the endpoint's
  /// transient credential lifecycle (M2-R05); all other URLs use [cache.ensureRemoteCover].
  Future<File?> fetchRemoteCover(
    RecentThumbCache cache,
    String key,
    String url,
  ) async {
    if (_disposed) return null;
    final uri = Uri.tryParse(url);
    if (uri?.host == 'lain.bgm.tv') return cache.ensureRemoteCover(key, url);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      final matched = await _findMediaServerImageTarget(uri);
      if (matched != null) {
        if (!matched.endpoint.enabled) return null;
        final adapter = adapterForEndpoint(matched.endpoint);
        if (adapter is! MediaServerAdapterBase) return null;
        try {
          final bytes = await adapter.fetchPrimaryImageBytes(
            matched.itemId,
            maxWidth: cache.maxImageDimension,
          );
          if (bytes == null || bytes.isEmpty || _disposed) return null;
          return await cache.store(key, (tempPath) async {
            await File(tempPath).writeAsBytes(bytes, flush: true);
            return true;
          });
        } on PlaybackConnectionFailure {
          return null;
        } catch (_) {
          return null;
        }
      }
    }
    return cache.ensureRemoteCover(key, url);
  }

  Future<({MediaSourceEndpoint endpoint, String itemId})?>
      _findMediaServerImageTarget(Uri uri) async {
    final direct = _matchMediaServerImageInEndpoints(uri, _endpointCache.values);
    if (direct != null) return direct;
    final repo = await ensureRepository();
    if (repo == null || _disposed) return null;
    final endpoints = await repo.readCatalogSnapshot((v) => v.endpoints());
    for (final ep in endpoints) {
      _endpointCache.putIfAbsent(ep.endpointId, () => ep);
    }
    return _matchMediaServerImageInEndpoints(uri, endpoints);
  }

  static ({MediaSourceEndpoint endpoint, String itemId})?
      _matchMediaServerImageInEndpoints(
    Uri uri,
    Iterable<MediaSourceEndpoint> endpoints,
  ) {
    for (final ep in endpoints) {
      if (ep.kind != MediaSourceKind.privateCloud ||
          (ep.protocol != MediaSourceProtocol.emby &&
              ep.protocol != MediaSourceProtocol.jellyfin)) {
        continue;
      }
      final Uri baseHttp;
      try {
        baseHttp = MediaServerAuth.normalizeHttpBaseUri(ep.baseUri);
      } on FormatException {
        continue;
      }
      if (uri.scheme.toLowerCase() != baseHttp.scheme ||
          uri.host.toLowerCase() != baseHttp.host.toLowerCase() ||
          uri.port != baseHttp.port) {
        continue;
      }
      final prefix = '${baseHttp.path}/Items/';
      const suffix = '/Images/Primary';
      if (!uri.path.startsWith(prefix) || !uri.path.endsWith(suffix)) {
        continue;
      }
      final rawId = uri.path.substring(
        prefix.length,
        uri.path.length - suffix.length,
      );
      if (rawId.isEmpty || rawId.contains('/')) continue;
      return (endpoint: ep, itemId: rawId);
    }
    return null;
  }

  late final negativeCache = BangumiNegativeCache(dataDir: _dataDir);
  HttpBangumiSearchClient? _chapterClient;
  @visibleForTesting
  Future<Map<int, String>> Function(int)? episodeLookupOverride;

  Future<Map<int, String>> episodeTitles(int id, Future<void> abort) =>
      episodeLookupOverride?.call(id) ??
      (_chapterClient ??= HttpBangumiSearchClient()).episodeTitles(id, abortTrigger: abort);

  int _matchGeneration = 0;
  int get matchGeneration => _matchGeneration;

  // Called by the shell only after DesktopLibrary.ready (first frame +
  // recovery). The common path is a read-only classifier revision check.
  Future<void> upgradeLocalLibrary() async {
    final repo = currentRepository;
    if (_disposed || repo is! LocalLibraryMaintenance) return;
    if (await (repo as LocalLibraryMaintenance).reclassifyLocalLibrary()) {
      _matchGeneration++;
      await negativeCache.clearAll();
    }
  }

  Future<void> resetAutoMatchedMetadata() async {
    final repo = await ensureRepository();
    if (repo is! LibraryM4Repository || _disposed) return;
    // Invalidate pending matches before the transaction can yield to SQLite.
    _matchGeneration++;
    try {
      if (repo is LocalLibraryMaintenance) {
        await (repo as LocalLibraryMaintenance).reclassifyLocalLibrary(force: true, resetAll: true);
      } else {
        await repo.m4Transaction((tx) =>
            tx.resetAutoMatchedBangumiMetadata(updatedAt: _nowUtc()));
      }
      await negativeCache.clearAll();
    } finally {
      if (!_disposed) _catalogRevision.value++;
    }
  }

  LibraryCatalogRepository? get currentRepository =>
      _injectedRepository ?? _library?.catalogRepository;

  Future<LibraryCatalogRepository?> ensureRepository() async {
    if (_disposed) return null;
    final direct = currentRepository;
    if (direct != null) return direct;
    final lib = _library;
    if (lib == null) return null;
    await lib.ready();
    return _disposed ? null : lib.catalogRepository;
  }

  Future<LocalLibraryScanner?> ensureLocalScanner() async {
    if (_disposed) return null;
    if (_injectedScanner != null) return _injectedScanner;
    if (_ownedScanner != null) return _ownedScanner;
    final repo = await ensureRepository();
    if (repo == null || _disposed) return null;
    return _ownedScanner ??= LocalLibraryScanner(
      repository: repo,
      verifyMovedFile: LocalFileMediaSourceProvider.computePartial16MbMd5,
    );
  }

  RemoteMediaSourceAdapter? adapterForEndpoint(MediaSourceEndpoint endpoint) {
    if (_disposed || endpoint.kind == MediaSourceKind.localFile) return null;
    final cachedEndpoint = _endpointCache[endpoint.endpointId];
    final cached = _adapterCache[endpoint.endpointId];
    if (cached != null &&
        cachedEndpoint != null &&
        cachedEndpoint.baseUri == endpoint.baseUri &&
        cachedEndpoint.protocol == endpoint.protocol &&
        cachedEndpoint.credentialRef == endpoint.credentialRef &&
        cachedEndpoint.enabled == endpoint.enabled) {
      return cached;
    }
    final created = _remoteAdapterFactory(endpoint, credentialStore);
    if (created != null) {
      _endpointCache[endpoint.endpointId] = endpoint;
      _adapterCache[endpoint.endpointId] = created;
    }
    return created;
  }

  Future<RemoteMediaSourceAdapter?> adapterForEndpointId(
    String endpointId,
  ) async {
    final cached = _adapterCache[endpointId];
    final cachedEndpoint = _endpointCache[endpointId];
    if (cached != null && cachedEndpoint != null) return cached;
    final endpoint = (await listEndpoints()).where((ep) => ep.endpointId == endpointId).firstOrNull;
    if (endpoint == null) return null;
    return adapterForEndpoint(endpoint);
  }

  PlaybackReporter? reporterForEndpoint(MediaSourceEndpoint endpoint) {
    final adapter = adapterForEndpoint(endpoint);
    if (adapter is PlaybackReporter) return adapter as PlaybackReporter;
    if (endpoint.kind == MediaSourceKind.privateCloud &&
        (endpoint.protocol == MediaSourceProtocol.emby ||
            endpoint.protocol == MediaSourceProtocol.jellyfin)) {
      return SessionsPlaybackReporter(
        endpoint: endpoint,
        credentialStore: credentialStore,
      );
    }
    return null;
  }

  PlaybackReporter? cachedReporterForEndpointId(String endpointId) {
    final endpoint = _endpointCache[endpointId];
    if (endpoint == null) return null;
    return reporterForEndpoint(endpoint);
  }

  Future<PlaybackReporter?> reporterForEndpointId(String endpointId) async {
    final cached = cachedReporterForEndpointId(endpointId);
    if (cached != null) return cached;
    final endpoint = (await listEndpoints()).where((ep) => ep.endpointId == endpointId).firstOrNull;
    if (endpoint == null) return null;
    return reporterForEndpoint(endpoint);
  }

  Future<PlaybackReportFlushSummary?> flushPendingReports({
    String? endpointId,
  }) async {
    if (_disposed) return null;
    final repo = await ensureRepository();
    if (repo == null) return null;
    // Prime endpoint cache for any endpoint with pending reports without
    // making any pre-existing network requests.
    final endpoints = await repo.readCatalogSnapshot((v) => v.endpoints());
    for (final ep in endpoints) {
      if (ep.enabled) adapterForEndpoint(ep);
    }
    if (!identical(_flushRepo, repo) || _flushService == null) {
      _flushRepo = repo;
      _flushService = PlaybackReportFlushService(
        repository: repo,
        reporterForEndpoint: (id) {
          final ep = _endpointCache[id];
          if (ep == null || !ep.enabled) return null;
          return reporterForEndpoint(ep);
        },
      );
    }
    return _flushService!.flushPending(endpointId: endpointId);
  }

  Future<List<MediaSourceEndpoint>> listEndpoints() async {
    final repo = await ensureRepository();
    if (repo == null) return const [];
    return repo.readCatalogSnapshot((v) => v.endpoints());
  }

  Future<LibrarySeriesPage> querySeries(LibrarySeriesQuery query) async {
    final repo = await ensureRepository();
    if (repo == null) return LibrarySeriesPage(items: const []);
    return repo.readCatalogSnapshot((v) => v.querySeries(query));
  }

  Future<List<LibraryEpisodeRecord>> episodesForResolvedSeries(
    String seriesCanonicalId,
  ) async {
    final repo = await ensureRepository();
    if (repo == null) return const [];
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      return _loadProjectedEpisodes(view, engine, resolvedId);
    });
  }

  Future<List<SourceItemRef>> sourcesForEpisode(
    String seriesCanonicalId,
    String episodeKey,
  ) async {
    final repo = await ensureRepository();
    if (repo == null) return const [];
    return repo.readCatalogSnapshot(
      (view) => view.sourcesForEpisode(seriesCanonicalId, episodeKey),
    );
  }

  /// Never reinterpret a vanished source as the last remaining version.
  Future<LegacyLocalResumeProof?> resolveLegacyLocalResumeSource(
    LogicalEpisodeKey episode, {
    SourceItemRef? preferredSource,
    bool preferPreferredSource = false,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) return null;
    await loadRecentOpens();
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(episode.resolvedSeriesId);
      if (!LogicalEpisodeKey.isValid(resolvedId, episode.episodeKey)) {
        return null;
      }
      final key = LogicalEpisodeKey(resolvedId, episode.episodeKey);
      final episodes = await _loadProjectedEpisodes(view, engine, resolvedId);
      final episodeRow = episodes.where((row) => row.episodeKey == episode.episodeKey).firstOrNull;
      final sources = (await view.sourcesForEpisode(
        resolvedId,
        episode.episodeKey,
      )).where((source) =>
          source.kind == MediaSourceKind.localFile ||
          source.kind == MediaSourceKind.privateCloud).toList(growable: false);
      if (sources.isEmpty) return null;
      final facts = await view.factsForKeys(sources.map((s) => s.key));
      final preferred = preferPreferredSource ? preferredSource?.key : null;
      final available = sources.where((s) => matchesBookmark(key, s, facts[s.key]));
      final source = preferred != null ? sources.where((s) => s.key == preferred).singleOrNull
          : available.singleOrNull;
      if (source == null || preferred == null && sources.length > 1 && _opened[_openKey(key)]?.source == null) {
        return null;
      }
      final row = episodeRow == null ? null : resumeEpisode(episodeRow);
      final evidenceRevision = _opened[_openKey(key)]?.revision;
      final resume = row != null && !row.completed && row.lastPositionMs > 0 && available.contains(source) &&
          (evidenceRevision == null || evidenceRevision == row.revision);
      return LegacyLocalResumeProof(sourceKey: source.key,
          positionMs: resume ? row.lastPositionMs : null, at: resume ? row.lastWatchedAt ?? row.updatedAt : null);
    });
  }

  Future<SeriesPlaybackAction> resolveSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    Set<SourceItemKey> failedSources = const {},
  }) async {
    final repo = await ensureRepository();
    if (repo == null) {
      return SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: seriesCanonicalId,
        episodes: [
          LibraryEpisodeRecord(
            seriesCanonicalId: seriesCanonicalId,
            episodeKey: 'ep-unavailable',
            title: '',
            episodeNumber: 1,
            updatedAt: _nowUtc(),
          ),
        ],
        sources: const [],
        selection: SourceSelectionPolicy(
          identity: IdentityResolutionEngine(const []),
        ),
      );
    }
    await loadRecentOpens();
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      final allSeries = await view.series();
      final episodes = await _loadProjectedEpisodes(
        view, engine, resolvedId, series: allSeries,
      );
      final allSources = await view.sourceItems();
      final matchingSources = [
        for (final item in allSources)
          if (item.episodeKey != null && engine.resolve(item) == resolvedId) item,
      ];
      final facts = await view.factsForKeys(matchingSources.map((s) => s.key));
      final endpoints = await view.endpoints();
      final disabledEndpoints = {
        for (final ep in endpoints)
          if (!ep.enabled) ep.endpointId,
      };
      final series = allSeries.where((s) => s.canonicalId == resolvedId).firstOrNull;
      final movie = isMovie ?? SeriesPlaybackActionResolver.inferIsMovie(
        episodes: episodes, seriesTitle: series?.displayTitle,
      );
      return SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: resolvedId,
        episodes: resumeProjection(episodes),
        sources: matchingSources,
        isMovie: movie,
        selection: SourceSelectionPolicy(
          identity: engine,
          facts: facts,
          disabledEndpoints: disabledEndpoints,
          failed: failedSources,
        ),
      );
    });
  }

  Future<EpisodePlaybackPlan?> resolveEpisodePlaybackPlan(
    String seriesCanonicalId,
    String episodeKey, {
    Set<SourceItemKey> failedSources = const {},
    SourceItemRef? preferredSource,
    SourceItemRef? previousSource,
    bool preferQuality = false,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) return null;
    await loadRecentOpens();
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final engine = IdentityResolutionEngine(overrides);
      final resolvedId = engine.resolveSeries(seriesCanonicalId);
      if (!LogicalEpisodeKey.isValid(resolvedId, episodeKey)) return null;
      final logicalKey = LogicalEpisodeKey(resolvedId, episodeKey);
      final allSeries = await view.series();
      final series = allSeries
          .where((s) => s.canonicalId == resolvedId)
          .firstOrNull;
      final episodes = await _loadProjectedEpisodes(view, engine, resolvedId, series: allSeries);
      final episode = episodes
          .where((e) => e.episodeKey == episodeKey)
          .firstOrNull;
      final sources = await view.sourcesForEpisode(resolvedId, episodeKey);
      final facts = await view.factsForKeys(sources.map((s) => s.key));
      final endpoints = await view.endpoints();
      final endpointsById = {for (final ep in endpoints) ep.endpointId: ep};
      final disabledEndpoints = endpoints.where((ep) => !ep.enabled).map((ep) => ep.endpointId).toSet();
      final mark = _opened[_openKey(logicalKey)];
      final progress = episode == null ? null : resumeEpisode(episode);
      final resume = mark?.source != null && progress != null && !progress.completed && progress.lastPositionMs > 0;
      final previous = mark?.source == null ? null :
          sources.where((s) => matchesBookmark(logicalKey, s, facts[s.key])).firstOrNull;
      final candidates = SourceSelectionPolicy(
        manualSource: preferredSource?.key,
        lastSource: previous?.key,
        previousSource: previousSource,
        preferQuality: preferQuality,
        identity: engine,
        facts: facts,
        disabledEndpoints: disabledEndpoints,
        failed: failedSources,
      ).candidates(logicalKey, sources);
      final preference = await view.resolvedPreference(resolvedId);
      return EpisodePlaybackPlan(
        logicalKey: logicalKey,
        candidates: candidates,
        facts: facts,
        endpointsById: endpointsById,
        resumeSource: resume ? previous?.key : null,
        resumeSourceLost: resume && (previous == null || !candidates.any((s) => s.key == previous.key) ||
            mark?.revision != null && mark?.revision != episode?.revision),
        series: series,
        episode: episode,
        preference: preference,
      );
    });
  }

  Future<void> saveEndpoint(
    MediaSourceEndpoint endpoint, {
    RemoteCredentialPayload? credential,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) {
      throw StateError('Library repository unavailable');
    }
    // Only the SQLite commit publishes the new reference, including when
    // concurrent edits target the same id. Never overwrite a live secret.
    String? staged;
    String? retired;
    late MediaSourceEndpoint saved;
    try {
      if (credential != null) {
        final random = math.Random.secure();
        staged = 'cred-${List.generate(16, (_) =>
            random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        await writeEndpointCredential(credentialStore, staged, credential,
            endpoint: endpoint);
      }
      await repo.catalogTransaction((tx) async {
        final endpoints = await tx.endpoints();
        final existing = endpoints.where((ep) =>
            ep.endpointId == endpoint.endpointId).firstOrNull;
        final previous = existing?.credentialRef;
        if (credential == null && previous != null &&
            endpoint.kind == MediaSourceKind.privateCloud &&
            !matchesCredentialScope(existing!, endpoint.protocol, endpoint.baseUri)) {
          throw ArgumentError('Credentials required for changed server');
        }
        // Never take a reference from an imported or stale draft.
        final ref = staged ?? (endpoint.kind == MediaSourceKind.privateCloud
            ? previous : null);
        saved = MediaSourceEndpoint.fromJson({
          ...endpoint.toJson(), 'credentialRef': ref,
        });
        await tx.putEndpoint(saved);
        if (previous != null && previous != ref && !endpoints.any((ep) =>
            ep.endpointId != endpoint.endpointId && ep.credentialRef == previous)) {
          retired = previous;
        }
      });
    } catch (_) {
      if (staged != null) await _discardCredential(staged);
      rethrow;
    }
    _adapterCache.remove(endpoint.endpointId);
    _endpointCache[endpoint.endpointId] = saved;
    if (retired != null) await _discardCredential(retired!);
    _notifyCatalogChanged(const []);
  }

  Future<void> _discardCredential(String ref) async {
    try {
      await retireEndpointCredential(credentialStore, ref);
    } catch (_) {
      // A vault cleanup error cannot undo a commit or mask its failure.
    }
  }

  Future<void> setEndpointEnabled(String endpointId, bool enabled) async {
    final repo = await ensureRepository();
    if (repo == null) return;
    await repo.catalogTransaction((tx) async {
      final endpoints = await tx.endpoints();
      final existing = endpoints
          .where((ep) => ep.endpointId == endpointId)
          .firstOrNull;
      if (existing == null || existing.enabled == enabled) return;
      final updated = MediaSourceEndpoint(
        endpointId: existing.endpointId,
        kind: existing.kind,
        displayName: existing.displayName,
        baseUri: existing.baseUri,
        readOnly: existing.readOnly,
        supportsSearch: existing.supportsSearch,
        supportsBrowse: existing.supportsBrowse,
        credentialRef: existing.credentialRef,
        protocol: existing.protocol,
        enabled: enabled,
        lastScannedAt: existing.lastScannedAt,
      );
      await tx.putEndpoint(updated);
      _endpointCache[endpointId] = updated;
      _adapterCache.remove(endpointId);
    });
    _notifyCatalogChanged(const []);
  }

  Future<void> removeEndpoint(
    String endpointId, {
    bool deleteCredential = true,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) return;
    MediaSourceEndpoint? removed;
    var refStillUsed = false;
    await repo.catalogTransaction((tx) async {
      final endpoints = await tx.endpoints();
      removed = endpoints
          .where((ep) => ep.endpointId == endpointId)
          .firstOrNull;
      if (removed == null) return;
      await tx.removeEndpoint(endpointId);
      if (removed!.credentialRef != null) {
        refStillUsed = endpoints.any(
          (ep) =>
              ep.endpointId != endpointId &&
              ep.credentialRef == removed!.credentialRef,
        );
      }
    });
    _adapterCache.remove(endpointId);
    _endpointCache.remove(endpointId);
    if (deleteCredential &&
        !refStillUsed &&
        removed?.credentialRef != null) {
      await _discardCredential(removed!.credentialRef!);
    }
    _notifyCatalogChanged(const []);
  }

  Future<ConnectionReport> testEndpointConnection(
    MediaSourceEndpoint endpoint,
  ) async {
    if (endpoint.kind == MediaSourceKind.localFile) {
      final sw = Stopwatch()..start();
      try {
        final dir = Directory.fromUri(endpoint.baseUri);
        final exists = await dir.exists();
        sw.stop();
        return ConnectionReport(
          status: exists ? ConnectionStatus.ok : ConnectionStatus.notFound,
          latencyMs: sw.elapsedMilliseconds,
        );
      } catch (_) {
        sw.stop();
        return ConnectionReport(
          status: ConnectionStatus.notFound,
          latencyMs: sw.elapsedMilliseconds,
        );
      }
    }
    final adapter = adapterForEndpoint(endpoint);
    if (adapter is ConnectionDiagnostics) {
      return (adapter as ConnectionDiagnostics).testConnectionReport();
    }
    if (adapter != null) {
      final sw = Stopwatch()..start();
      try {
        final ok = await adapter.testConnection();
        sw.stop();
        return ConnectionReport(
          status: ok ? ConnectionStatus.ok : ConnectionStatus.unreachable,
          latencyMs: sw.elapsedMilliseconds,
        );
      } on PlaybackConnectionFailure catch (error) {
        return error.report;
      } catch (_) {
        return ConnectionReport(status: ConnectionStatus.unknown);
      }
    }
    return ConnectionReport(status: ConnectionStatus.unsupported);
  }

  // Only completed scans return moves. A repeated copy of the same old file
  // cannot resolve its original timeline, even if both content probes passed.
  Future<void> _relocateBookmarks(LibraryCatalogRepository repo, void Function() check,
      List<(SourceItemRef, SourceItemFacts, SourceItemRef, SourceItemFacts)> moves) async {
    await loadRecentOpens();
    for (final (old, before, next, after) in moves) {
      final id = old.seriesCanonicalId, ep = old.episodeKey;
      if (id == null || ep == null || id != next.seriesCanonicalId || ep != next.episodeKey ||
          old.endpointId != next.endpointId || before.modifiedAt != after.modifiedAt ||
          moves.where((m) => m.$1.key == old.key).length != 1) {
        continue;
      }
      final key = LogicalEpisodeKey(id, ep), digest = _sourceDigest(old.key, before);
      final mark = _opened[_openKey(key)];
      if (mark == null || mark.source != digest || mark.revision == null) continue;
      final verified = await repo.readCatalogSnapshot((v) async {
        final rows = await v.sourcesForEpisode(id, ep);
        final facts = await v.factsForKeys(rows.map((s) => s.key));
        final live = rows.where((s) => facts[s.key]?.availability == SourceItemAvailability.available);
        return facts[old.key]?.availability == SourceItemAvailability.missing && live.singleOrNull?.key == next.key &&
            _sourceDigest(next.key, facts[next.key]) == _sourceDigest(next.key, after) &&
            (await v.episodes(id)).where((e) => e.episodeKey == ep).singleOrNull?.revision == mark.revision;
      });
      check();
      if (!verified) continue;
      await _updateOpened(key, mark.at, mark.position, mark.duration, mark.revision, mark.ed,
          _sourceDigest(next.key, after), canRelocate: () {
            check();
            return _opened[_openKey(key)] == mark;
          });
    }
  }

  Future<WorkspaceScanSummary> scanEndpoint(String endpointId) async {
    // Register before the first await. A retry gets its own ID even if an
    // earlier request is still waiting for the repository or the network.
    final scanId = ++_scanSeq;
    _activeScans[scanId] = endpointId;
    try {
      return await _runEndpointScan(endpointId, scanId);
    } catch (_) {
      if (!_disposed && _activeScans.containsKey(scanId)) rethrow;
      return WorkspaceScanSummary(
        endpointId: endpointId,
        succeeded: false,
        cancelled: true,
        message: '已取消扫描',
      );
    } finally {
      _activeScans.remove(scanId);
    }
  }

  Future<WorkspaceScanSummary> _runEndpointScan(String endpointId, int scanId) async {
    WorkspaceScanSummary failure(String message, [ConnectionStatus? status]) =>
        WorkspaceScanSummary(endpointId: endpointId, succeeded: false, message: message, connectionStatus: status);

    void checkActive() {
      if (_disposed || !_activeScans.containsKey(scanId)) {
        throw StateError('Scan cancelled');
      }
    }

    final repo = await ensureRepository();
    checkActive();
    if (repo == null) return failure('媒体库未就绪');
    final endpoints = await repo.readCatalogSnapshot((v) => v.endpoints());
    checkActive();
    final endpoint = endpoints.where((ep) => ep.endpointId == endpointId).firstOrNull;
    if (endpoint == null) return failure(ConnectionStatus.notFound.safeMessage, ConnectionStatus.notFound);
    if (!endpoint.enabled) return failure('片源已禁用');
    if (endpoint.kind == MediaSourceKind.localFile) {
      final scanner = await ensureLocalScanner();
      checkActive();
      if (scanner == null) return failure('扫描器不可用');
      // Fence old poster jobs before the scanner rewrites their source keys.
      _matchGeneration++;
      await negativeCache.clearAll();
      await loadRecentOpens();
      checkActive();
      final result = await scanner.scanEndpoint(endpoint, knownEndpoints: endpoints, hasPendingBookmark: (old, before) {
        final id = old.seriesCanonicalId, ep = old.episodeKey, mark = (id == null || ep == null) ? null : _opened[_openKey(LogicalEpisodeKey(id, ep))];
        return mark != null && mark.revision != null && mark.source == _sourceDigest(old.key, before);
      });
      if (result.completed && !result.cancelled && result.moves.isNotEmpty) {
        try {
          await _relocateBookmarks(repo, checkActive, result.moves);
        } on FileSystemException {
          checkActive();
          _notifyCatalogChanged(result.affectedSeriesIds);
          return failure('已扫描，移动文件的续播记录未能保存，请重新选择来源');
        }
      }
      _notifyCatalogChanged(result.affectedSeriesIds);
      return WorkspaceScanSummary(
        endpointId: endpointId,
        succeeded: result.completed && !result.cancelled,
        cancelled: result.cancelled,
        itemCount: result.scannedFiles,
        relinked: result.relinkedFiles,
        review: result.relinkReviewFiles,
        message: result.cancelled
            ? '已取消扫描'
            : result.errorCode ?? (result.completed ? '扫描完成' : '扫描未完成'),
      );
    }

    _activeScans.removeWhere((id, target) => id < scanId && target == endpointId);
    final adapter = adapterForEndpoint(endpoint);
    void checkRemote() {
      if (!identical(adapter, _adapterCache[endpointId])) _activeScans.remove(scanId);
      checkActive();
    }

    final session = 'remote_${scanId}_${_nowUtc().microsecondsSinceEpoch}';
    try {
      final scan = switch (adapter) {
        WebdavMediaSourceAdapter() => await adapter.scanToBatches(
          scanSessionId: session,
          checkActive: checkRemote,
          unseen: (seen) => repo.readCatalogSnapshot((view) async {
            final prior = (await view.sourceItems()).where((s) =>
                s.endpointId == endpointId && !seen.contains(s.providerItemId));
            final facts = await view.factsForKeys(prior.map((s) => s.key));
            return prior.where((s) =>
                facts[s.key]?.availability != SourceItemAvailability.missing).toList();
          }),
        ),
        MediaServerAdapterBase() => await adapter.scanToBatches(
          scanSessionId: session, checkActive: checkRemote,
        ),
        _ => throw PlaybackConnectionFailure(
          ConnectionReport(status: ConnectionStatus.unsupported),
        ),
      };

      checkRemote();
      final complete = scan.completion.mayMarkMissing;
      final affected = <String>{};
      if (complete || scan.batches.isNotEmpty || scan.series.isNotEmpty) {
        await repo.catalogTransaction((tx) async {
          checkRemote();
          final current = (await tx.endpoints()).where((ep) =>
              ep.endpointId == endpointId).firstOrNull;
          if (current == null || !mapEquals(current.toJson(), endpoint.toJson())) {
            _activeScans.remove(scanId);
          }
          checkRemote();
          final existing = (await tx.series()).map((s) => s.canonicalId).toSet();
          checkRemote();
          for (final record in scan.series) {
            if (existing.add(record.canonicalId)) {
              await tx.putSeries(record);
              checkRemote();
              affected.add(record.canonicalId);
            }
          }
          for (var batch in scan.batches) {
            if (adapter is MediaServerAdapterBase) {
              final unknown = batch.items.where((i) => i.facts.directPlay == null);
              if (unknown.isNotEmpty) {
                final known = await tx.factsForKeys(unknown.map((i) => i.item.key));
                checkRemote();
                batch = scan.withPriorPlayHints(batch, known);
              }
            }
            await tx.applyScanBatch(batch);
            checkRemote();
            for (final item in batch.items) {
              final sid = item.item.seriesCanonicalId;
              if (sid != null) affected.add(sid);
            }
          }
          // finishScan also advances last_scanned_at, even for partial input.
          if (complete) await tx.finishScan(scan.completion);
          checkRemote();
        });
        _notifyCatalogChanged(affected.toList(growable: false));
      }
      return WorkspaceScanSummary(
        endpointId: endpointId,
        succeeded: complete,
        itemCount: scan.itemCount,
        connectionStatus: scan.status,
        message: complete ? '扫描完成' :
            '${scan.status.safeMessage}，已保留原有片源，请重试扫描',
      );
    } on PlaybackConnectionFailure catch (error) {
      checkRemote();
      return failure('${error.report.safeMessage}，请重试扫描', error.report.status);
    } catch (_) {
      checkRemote();
      return failure(ConnectionStatus.unknown.safeMessage, ConnectionStatus.unknown);
    }
  }

  Future<void> cancelEndpointScan(String endpointId) async {
    _activeScans.removeWhere((_, id) => id == endpointId);
    final scanner = _injectedScanner ?? _ownedScanner;
    if (scanner != null) {
      await scanner.cancelEndpoint(endpointId);
    }
  }

  /// Reversible 3A merge: maps [fromSeriesId] into [toSeriesId] without
  /// deleting source preferences, history, episodes, or identity evidence.
  Future<IdentityOverride> mergeSeries({
    required String fromSeriesId,
    required String toSeriesId,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) throw StateError('Library repository unavailable');
    final decision = await repo.catalogTransaction((tx) async {
      final existing = await tx.overrides();
      final nextSeq = existing.isEmpty
          ? 1
          : existing.map((o) => o.sequence).reduce(math.max) + 1;
      final now = _nowUtc();
      final override = IdentityOverride(
        overrideId: 'merge-${now.microsecondsSinceEpoch}-${++_overrideSeqSalt}',
        sequence: nextSeq,
        kind: IdentityOverrideKind.merge,
        fromSeriesId: fromSeriesId,
        toSeriesId: toSeriesId,
        createdAt: now,
      );
      // Validate acyclic override graph before appending.
      final engine = IdentityResolutionEngine([...existing, override]);
      await tx.appendOverride(override);
      return (override: override, resolvedTarget: engine.resolveSeries(toSeriesId));
    });
    await _onSeriesPreferenceUpdated?.call(decision.resolvedTarget);
    _notifyCatalogChanged([fromSeriesId, toSeriesId, decision.resolvedTarget]);
    return decision.override;
  }

  // Only a newly created split target depends on projected sources for
  // visibility. Existing catalog rows may legitimately have no sources.
  static const splitTargetKey = '_vela_split_target_v1';

  Future<IdentityOverride> splitSourceItem({
    required SourceItemKey sourceKey,
    required String fromSeriesId,
    required String toSeriesId,
    String? targetSeriesTitle,
  }) async {
    final repo = await ensureRepository();
    if (repo == null) throw StateError('Library repository unavailable');
    final decision = await repo.catalogTransaction((tx) async {
      final allSeries = await tx.series();
      if (!allSeries.any((s) => s.canonicalId == toSeriesId)) {
        final now = _nowUtc();
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: toSeriesId,
            externalIds: const {splitTargetKey: '1'},
            displayTitle:
                (targetSeriesTitle?.trim().isNotEmpty ?? false)
                    ? targetSeriesTitle!.trim()
                    : p.basenameWithoutExtension(sourceKey.providerItemId),
            createdAt: now,
            updatedAt: now,
          ),
        );
      }
      final existing = await tx.overrides();
      final nextSeq = existing.isEmpty
          ? 1
          : existing.map((o) => o.sequence).reduce(math.max) + 1;
      final now = _nowUtc();
      final override = IdentityOverride(
        overrideId: 'split-${now.microsecondsSinceEpoch}-${++_overrideSeqSalt}',
        sequence: nextSeq,
        kind: IdentityOverrideKind.split,
        fromSeriesId: fromSeriesId,
        toSeriesId: toSeriesId,
        sourceKey: sourceKey,
        createdAt: now,
      );
      final engine = IdentityResolutionEngine([...existing, override]);
      final source = (await tx.sourceItems())
          .where((item) => item.key == sourceKey)
          .firstOrNull;
      final key = source?.episodeKey;
      if (source == null || key == null) {
        throw StateError('Cannot split an item without an episode key');
      }
      // A split redirects just this source. Leave the original row intact
      // for undo and never overwrite a target episode or its watch history.
      final target = await tx.episodes(toSeriesId);
      if (!target.any((row) => row.episodeKey == key)) {
        final original = (await tx.episodes(source.seriesCanonicalId ?? fromSeriesId))
            .where((row) => row.episodeKey == key)
            .firstOrNull;
        await tx.patchEpisodeMetadata(EpisodeMetadataPatch(
          seriesCanonicalId: toSeriesId,
          episodeKey: key,
          title: original?.title,
          seasonNumber: original?.seasonNumber,
          episodeNumber: original?.episodeNumber,
          durationMs: original?.durationMs,
        ));
      }
      await tx.appendOverride(override);
      return (override: override, resolvedTarget: engine.resolveSeries(toSeriesId));
    });
    await _onSeriesPreferenceUpdated?.call(decision.resolvedTarget);
    _notifyCatalogChanged([fromSeriesId, toSeriesId, decision.resolvedTarget]);
    return decision.override;
  }

  Future<void> revertIdentityOverride(String overrideId) async {
    final repo = await ensureRepository();
    if (repo == null) return;
    final affected = await repo.catalogTransaction((tx) async {
      final existing = await tx.overrides();
      final target = existing
          .where((o) => o.overrideId == overrideId)
          .firstOrNull;
      if (target == null) return const <String>[];
      final now = _nowUtc();
      final at = now.isBefore(target.createdAt) ? target.createdAt : now;
      await tx.revertOverride(overrideId, at);
      return <String>[target.fromSeriesId, target.toSeriesId];
    });
    for (final seriesId in affected) {
      await _onSeriesPreferenceUpdated?.call(seriesId);
    }
    _notifyCatalogChanged(affected);
  }

  Future<SeriesPreference?> readResolvedPreference(
    String seriesCanonicalId,
  ) async {
    final repo = await ensureRepository();
    if (repo == null) return null;
    return repo.readCatalogSnapshot(
      (view) => view.resolvedPreference(seriesCanonicalId),
    );
  }

  Future<SeriesPreference?> readRawPreference(String seriesCanonicalId) async {
    final repo = await ensureRepository();
    if (repo == null) return null;
    return repo.readCatalogSnapshot((view) => view.preference(seriesCanonicalId));
  }

  Future<void> saveSeriesPreference(
    String seriesCanonicalId,
    SeriesPreference? preference,
  ) async {
    final repo = await ensureRepository();
    if (repo == null) return;
    final resolvedTarget = await repo.catalogTransaction((tx) async {
      await tx.setPreference(seriesCanonicalId, preference);
      final engine = IdentityResolutionEngine(await tx.overrides());
      return engine.resolveSeries(seriesCanonicalId);
    });
    await _onSeriesPreferenceUpdated?.call(resolvedTarget);
    _notifyCatalogChanged([seriesCanonicalId, resolvedTarget]);
  }

  void _notifyCatalogChanged(List<String> seriesIds) {
    if (!_disposed) {
      _catalogRevision.value++;
      _onCatalogMutated?.call(seriesIds);
    }
  }

  static Future<List<LibraryEpisodeRecord>> _loadProjectedEpisodes(
    LibraryCatalogSnapshot view,
    IdentityResolutionEngine engine,
    String resolvedId, {
    List<LibrarySeriesRecord>? series,
  }) async {
    final allSeries = series ?? await view.series();
    final memberIds = <String>{
      resolvedId,
      for (final s in allSeries)
        if (engine.resolveSeries(s.canonicalId) == resolvedId) s.canonicalId,
    };
    final raw = <LibraryEpisodeRecord>[];
    for (final id in memberIds) {
      raw.addAll(await view.episodes(id));
    }
    return projectMergedEpisodes(resolvedId, raw);
  }

  static List<LibraryEpisodeRecord> projectMergedEpisodes(
    String resolvedSeriesId,
    Iterable<LibraryEpisodeRecord> rawEpisodes,
  ) {
    final byKey = <String, List<LibraryEpisodeRecord>>{};
    for (final ep in rawEpisodes) {
      byKey.putIfAbsent(ep.episodeKey, () => <LibraryEpisodeRecord>[]).add(ep);
    }
    final projected = <LibraryEpisodeRecord>[];
    for (final entry in byKey.entries) {
      final group = entry.value;
      if (group.length == 1 && group.single.seriesCanonicalId == resolvedSeriesId) {
        projected.add(group.single);
        continue;
      }
      group.sort(_compareEpisodeProgress);
      final winner = group.last;
      String title = winner.title;
      int? seasonNumber = winner.seasonNumber;
      int? episodeNumber = winner.episodeNumber;
      int durationMs = winner.durationMs;
      for (final candidate in group.reversed) {
        if (title.trim().isEmpty && candidate.title.trim().isNotEmpty) {
          title = candidate.title;
        }
        seasonNumber ??= candidate.seasonNumber;
        episodeNumber ??= candidate.episodeNumber;
        if (durationMs <= 0 && candidate.durationMs > 0) {
          durationMs = candidate.durationMs;
        }
      }
      projected.add(
        LibraryEpisodeRecord(
          seriesCanonicalId: resolvedSeriesId,
          episodeKey: entry.key,
          title: title,
          episodeNumber: episodeNumber,
          lastPositionMs: winner.lastPositionMs,
          durationMs: durationMs,
          completed: winner.completed,
          seasonNumber: seasonNumber,
          watchedMs: winner.watchedMs,
          lastWatchedAt: winner.lastWatchedAt,
          revision: winner.revision,
          updatedAt: winner.updatedAt,
        ),
      );
    }
    return projected;
  }

  static int _compareEpisodeProgress(
    LibraryEpisodeRecord a,
    LibraryEpisodeRecord b,
  ) {
    final revCmp = a.revision.compareTo(b.revision);
    if (revCmp != 0) return revCmp;
    final aHasWatch = a.completed || a.lastPositionMs > 0 || a.lastWatchedAt != null;
    final bHasWatch = b.completed || b.lastPositionMs > 0 || b.lastWatchedAt != null;
    if (aHasWatch != bHasWatch) return aHasWatch ? 1 : -1;
    final aTime = a.lastWatchedAt ?? a.updatedAt;
    final bTime = b.lastWatchedAt ?? b.updatedAt;
    return aTime.compareTo(bTime);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final pendingEndpoints = _activeScans.values.toSet();
    _activeScans.clear();
    _adapterCache.clear();
    _endpointCache.clear();
    _activity.dispose();
    _catalogRevision.dispose();
    if (_injectedScanner != null) {
      await Future.wait(pendingEndpoints.map(_injectedScanner.cancelEndpoint));
    }
    if (_ownedScanner != null) {
      await _ownedScanner!.dispose();
      _ownedScanner = null;
    }
    if (_ownedCoverResolver != null) {
      await _ownedCoverResolver!.dispose();
      _ownedCoverResolver = null;
    }
    (_ownedThumbCache ?? _injectedThumbCache)?.close();
    _chapterClient?.close();
    _ownedHeroBackdropBuilder?.clear();
  }
}
