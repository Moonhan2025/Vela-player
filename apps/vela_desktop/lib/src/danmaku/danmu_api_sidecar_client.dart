import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_match_service.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_service.dart';
import 'sidecar_process_lifecycle.dart';

export 'danmu_api_models.dart'
    show DanmuServer, DanmuAnimeSearchResult, DanmuEpisodeInfo, DanmuMatchFetchResult;
export 'sidecar_process_lifecycle.dart' show resolveSidecarServerEntry;

/// Out-of-process HTTP/IPC client for the AGPL-3.0 `danmu_api` sidecar and
/// optional dandanplay-compatible servers.
///
/// Strictly communicates over local/remote HTTP so AGPL-3.0 code never enters
/// the Vela Flutter executable.
class DanmuApiSidecarClient implements SidecarLifecycle {
  DanmuApiSidecarClient({
    required this.baseEndpoint,
    this.launcherPath = '',
    List<DanmuServer>? serverEndpoints,
    http.Client? httpClient,
    this.searchRequestTimeout = const Duration(seconds: 15),
    this.searchDeadline = const Duration(seconds: 15),
    this.matchRequestTimeout = const Duration(seconds: 10),
    this.matchDeadline = const Duration(seconds: 15),
    this.episodeRequestTimeout = const Duration(seconds: 15),
    this.commentRequestTimeout = const Duration(seconds: 20),
    this.circuitFailureThreshold = 3,
    this.circuitCooldown = const Duration(seconds: 30),
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? idleTimer,
    this._startProcess,
    this._probePort,
  })  : _client = httpClient ?? http.Client(),
        _servers = _normalizeServers(serverEndpoints, baseEndpoint),
        _clock = clock ?? DateTime.now,
        _createIdleTimer = idleTimer ?? Timer.new;

  final String baseEndpoint;
  final String launcherPath;
  final http.Client _client;
  late final _transport = DanmuApiTransport(_client);
  final List<DanmuServer> _servers;

  /// Injectable wall clock so deterministic tests can drive the deadline and
  /// circuit-breaker budgets without real waiting.
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _createIdleTimer;
  final Future<Process?> Function()? _startProcess;
  final Future<bool> Function()? _probePort;

  /// Per-endpoint timeout for a single anime search request.
  final Duration searchRequestTimeout;

  /// Hard wall-clock budget for [searchAnime] across all endpoints.
  final Duration searchDeadline;

  /// Per-endpoint timeout for a single `/api/v2/match` request.
  final Duration matchRequestTimeout;

  /// Hard wall-clock budget for the whole [matchAndFetch] flow (search, hash
  /// match and the winning comment fetch).
  final Duration matchDeadline;

  /// Per-endpoint timeout for `/api/v2/bangumi/:id`.
  final Duration episodeRequestTimeout;

  /// Per-endpoint timeout for `/api/v2/comment/:id`.
  final Duration commentRequestTimeout;

  /// Consecutive transport failures before an endpoint is circuit-opened.
  final int circuitFailureThreshold;

  /// How long an opened endpoint is skipped before a half-open probe.
  final Duration circuitCooldown;

  late final SidecarProcessLifecycle _lifecycle = SidecarProcessLifecycle(
    primary: _servers.isEmpty ? '' : _servers.first.url,
    launcherPath: launcherPath,
    transport: _transport,
    clock: _clock,
    idleTimer: _createIdleTimer,
    startProcess: _startProcess,
    probePort: _probePort,
    resetBreaker: (url) => _policy.resetBreaker(url),
    clearBreakers: () => _policy.clearBreakers(),
    closeClient: _client.close,
  );

  late final _policy = DanmuRequestPolicy(
    lifecycle: _lifecycle,
    clock: _clock,
    searchRequestTimeout: searchRequestTimeout,
    searchDeadline: searchDeadline,
    matchRequestTimeout: matchRequestTimeout,
    matchDeadline: matchDeadline,
    episodeRequestTimeout: episodeRequestTimeout,
    commentRequestTimeout: commentRequestTimeout,
    circuitFailureThreshold: circuitFailureThreshold,
    circuitCooldown: circuitCooldown,
  );
  late final _search = DanmuSearchService(_servers, _transport, _policy);
  late final _match = DanmuMatchService(_servers, _transport, _policy, _search);

  /// Discovery work (search / hash match) stops before [matchDeadline] so a
  /// wedged endpoint cannot starve the episode/comment resolution of
  /// candidates that already arrived from a healthy endpoint.
  Duration get matchDiscoveryDeadline =>
      DanmuRequestPolicy.discoveryDeadline(matchDeadline);

  List<DanmuServer> get servers => List<DanmuServer>.unmodifiable(_servers);

  bool get isConfigured => _servers.isNotEmpty;

  @override
  SidecarLifecycleState get state => _lifecycle.state;

  Stream<SidecarLifecycleState> get stateChanges => _lifecycle.stateChanges;

  void setLowMemoryMode(bool enabled) => _lifecycle.setLowMemoryMode(enabled);

  /// Human-readable reason the sidecar could not be started, empty if none.
  @override
  String get lastError => _lifecycle.lastError;

  /// Where the direct node stdout/stderr mirror is written.
  @override
  String get sidecarLogPath => _lifecycle.sidecarLogPath;

  static List<DanmuServer> _normalizeServers(
    List<DanmuServer>? input,
    String primary,
  ) {
    final out = <DanmuServer>[];
    final seen = <String>{};

    void add(String rawUrl, String rawLabel) {
      final url = DanmuRequestPolicy.normalizeUrl(rawUrl);
      if (url.isEmpty || !url.startsWith('http')) return;
      if (!seen.add(url.toLowerCase())) return;
      out.add((url: url, label: rawLabel.trim().isEmpty ? url : rawLabel.trim()));
    }

    // The local sidecar stays first so health probes and launcher flows keep
    // working even when a remote dandanplay proxy is configured first on disk.
    add(primary, 'danmu_api');
    for (final server in input ?? const <DanmuServer>[]) {
      add(server.url, server.label);
    }
    return out;
  }

  /// Whether [serverUrl] is currently circuit-open and therefore skipped.
  bool isServerCircuitOpen(String serverUrl) =>
      _policy.isServerCircuitOpen(serverUrl);

  /// Ensures the sidecar is listening, starting it directly from the bundled
  /// node runtime when needed.
  @override
  Future<bool> ensureSidecarAvailable() => _lifecycle.ensureSidecarAvailable();

  /// Resolves the best (richest) comment pool for [fileName] across
  /// all configured servers.
  /// [deadlineOverride] lets a caller that already owns a larger budget (for
  /// example the C2 auto-load coordinator's remaining 5.5 s) shrink or extend
  /// this flow so the two budgets never stack.
  Future<DanmuMatchFetchResult?> matchAndFetch({
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? deadlineOverride,
  }) =>
      _match.matchAndFetch(
        sourceId: sourceId,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        videoDurationSeconds: videoDurationSeconds,
        fallbackTitle: fallbackTitle,
        fallbackEpisodeNumber: fallbackEpisodeNumber,
        extraTitles: extraTitles,
        deadlineOverride: deadlineOverride,
      );

  /// Fetches danmaku directly for a known `(serverUrl, bangumiId, episodeNumber)`
  /// without running anime search.
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    required String sourceId,
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) =>
      _match.fetchEpisodeByBangumiId(
        sourceId: sourceId,
        bangumiId: bangumiId,
        episodeNumber: episodeNumber,
        bangumiTitle: bangumiTitle,
        serverUrl: serverUrl,
        serverLabel: serverLabel,
        deadlineOverride: deadlineOverride,
      );

  /// Searches anime candidates via `GET /api/v2/search/anime`.
  ///
  /// Without [server] every configured endpoint is queried in parallel and
  /// results are merged in configured endpoint order (same bangumiId on
  /// different servers stays distinct so binding can target the richer pool).
  /// The whole fan-out is bounded by [searchDeadline]; a slow or wedged
  /// endpoint can no longer add its own timeout on top of the others.
  ///
  /// [onPartialResults] is invoked once for each endpoint that produces
  /// results, as soon as that endpoint settles, so a fast local sidecar can be
  /// rendered without waiting for a wedged peer. Batches arrive in completion
  /// order (not configured order), so consumers must merge by
  /// `serverUrl` + `bangumiId` rather than index-align them. Each result is
  /// emitted at most once across batches and is also present exactly once in
  /// the returned list, whose order stays the configured endpoint order.
  /// Failed, skipped (circuit-open) and deadline-expired endpoints emit
  /// nothing. The callback runs synchronously on the event loop and must stay
  /// cheap; its exceptions are contained so UI errors cannot abort the fan-out.
  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    String? server,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) =>
      _search.searchAnime(
        keyword,
        server: server,
        onPartialResults: onPartialResults,
      );

  /// Fetches episode list for [bangumiId] via `GET /api/v2/bangumi/:id`.
  Future<List<DanmuEpisodeInfo>> fetchBangumiEpisodes(
    String bangumiId, {
    String? server,
  }) =>
      _search.fetchBangumiEpisodes(
        bangumiId,
        server: server,
      );

  /// [timeoutOverride] lets a caller with an outer deadline (the C2 auto-load
  /// coordinator) cap a single fetch below [commentRequestTimeout]; a null value
  /// keeps the existing behaviour exactly.
  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    required String sourceId,
    String? server,
    Duration? timeoutOverride,
  }) =>
      _match.fetchCommentsByEpisodeId(
        episodeId,
        sourceId: sourceId,
        server: server,
        timeoutOverride: timeoutOverride,
      );

  /// Withdraw the current startup or reap this client's child. A listening
  /// endpoint discovered without an owned handle stays available to its owner.
  Future<void> stop() => _lifecycle.stop();

  Future<void> dispose() => _lifecycle.dispose();
}
