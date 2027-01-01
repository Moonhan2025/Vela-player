import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import '../quality/vela_http_client_factory.dart';
import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_match_service.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_terms.dart';

import 'danmu_search_service.dart';
import 'sidecar_process_lifecycle.dart';

export 'danmu_request_policy.dart' show DanmuMatchRun, DanmuManualQuery;
export 'danmu_search_terms.dart' show DanmuSearchContext;
export 'danmu_api_models.dart'
    show
        DanmuServer,
        DanmuAnimeSearchResult,
        DanmuEpisodeInfo,
        DanmuMatchFetchResult,
        DanmuDirectUrlFetchResult,
        DanmuManagedSourceStatus,
        DanmuManagedSourcesSnapshot,
        DanmuEndpointBreakerSnapshot,
        DanmuBreakerResetReport,
        DanmuResolvedOutboundProxy,
        DanmuProxyApplyResult,
        DanmuHttpStatusException,
        DanmuDirectUrlRejectedException,
        DanmuAdminCapabilityUnsupportedException;
export 'sidecar_process_lifecycle.dart'
    show resolveSidecarServerEntry, SidecarProcessStarter, SidecarFailureKind,
        SidecarPortOccupied;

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
    this._portOccupied,
    this._startupTimeout = const Duration(seconds: 15),
    DanmakuOutboundProxyConfig initialOutboundProxy =
        DanmakuOutboundProxyConfig.defaults,
    Future<DanmuResolvedOutboundProxy> Function()? resolveSystemProxy,
    SidecarProcessStarter? processStarter,
    Map<String, String>? parentEnvironmentOverride,
    IOSink Function(String logPath)? logSinkFactory,
    String? sidecarLogPathOverride,
  })  : _client = httpClient ?? VelaHttpClientFactory.create(bypassLoopback: true),
        _servers = _normalizeServers(serverEndpoints, baseEndpoint),
        _clock = clock ?? DateTime.now,
        _createIdleTimer = idleTimer ?? Timer.new,
        _configuredInitialProxy = initialOutboundProxy,
        _customSystemProxyResolver = resolveSystemProxy,
        _customProcessStarter = processStarter,
        _customParentEnvironment = parentEnvironmentOverride,
        _customLogSinkFactory = logSinkFactory,
        _customSidecarLogPath = sidecarLogPathOverride;

  final String baseEndpoint;
  final String launcherPath;
  final http.Client _client;
  late final DanmuApiTransport _transport = DanmuApiTransport(
    _client, endpointFor: (url) => _lifecycle.endpointFor(url),
    managedPrimary: _managedPrimary,
  );
  bool _managedPrimary(String url) => _lifecycle.isManagedRunning && _servers.isNotEmpty &&
      _servers.first.url == url && DanmuRequestPolicy.isLoopbackUrl(_lifecycle.endpointFor(url));
  final List<DanmuServer> _servers;
  bool _servicesConfigured = false;

  /// Injectable wall clock so deterministic tests can drive the deadline and
  /// circuit-breaker budgets without real waiting.
  final DateTime Function() _clock;
  final Timer Function(Duration, void Function()) _createIdleTimer;
  final Future<Process?> Function()? _startProcess;
  final Future<bool> Function()? _probePort;
  final SidecarPortOccupied? _portOccupied;
  final Duration _startupTimeout;
  final DanmakuOutboundProxyConfig _configuredInitialProxy;
  final Future<DanmuResolvedOutboundProxy> Function()? _customSystemProxyResolver;
  final SidecarProcessStarter? _customProcessStarter;
  final Map<String, String>? _customParentEnvironment;
  final IOSink Function(String logPath)? _customLogSinkFactory;
  final String? _customSidecarLogPath;
  final Map<String, bool> _managedSourceEnabledOverrides = <String, bool>{};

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
    otherServers: _servers.skip(1),
    launcherPath: launcherPath,
    transport: _transport,
    clock: _clock,
    idleTimer: _createIdleTimer,
    startProcess: _startProcess,
    probePort: _probePort,
    portOccupied: _portOccupied,
    startupTimeout: _startupTimeout,
    resetBreaker: (url) {
      _transport.retireSearches(url);
      _policy.resetBreaker(url);
    },
    clearBreakers: () {
      cancelDirectRequests();
      _policy.clearBreakers();
    },
    closeClient: _client.close,
    initialOutboundProxy: _configuredInitialProxy,
    resolveSystemProxy: _customSystemProxyResolver,
    processStarter: _customProcessStarter,
    onManagedStarted: _syncManagedSourceOverridesOnLaunch,
    parentEnvironmentOverride: _customParentEnvironment,
    logSinkFactory: _customLogSinkFactory,
    sidecarLogPathOverride: _customSidecarLogPath,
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
  late final _match = DanmuMatchService(
    _servers, _transport, _policy, _search,
    preferDandan: _canPreferDandan,
    managedEndpoint: () => _servers.first.url,
    sessionId: () => sidecarSessionId,
  );

  // An external server owns its ordering. For a packaged server, respect
  // both inherited settings and the sidecar's config/.env. Never log values.
  Future<bool> _canPreferDandan() async =>
      launcherPath.trim().isNotEmpty &&
      state != SidecarLifecycleState.external &&
      !await _lifecycle.hasConfiguredSourceOrder() &&
      state != SidecarLifecycleState.external;

  /// Discovery work (search / hash match) stops before [matchDeadline] so a
  /// wedged endpoint cannot starve the episode/comment resolution of
  /// candidates that already arrived from a healthy endpoint.
  Duration get matchDiscoveryDeadline =>
      DanmuRequestPolicy.discoveryDeadline(matchDeadline);

  List<DanmuServer> get servers => List<DanmuServer>.unmodifiable(
    _servers.map((s) => (url: _lifecycle.endpointFor(s.url), label: s.label)),
  );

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

  DanmakuOutboundProxyConfig get currentOutboundProxy =>
      _lifecycle.outboundProxy;
  bool get isManagedRunning => _lifecycle.isManagedRunning;
  int? get activePort => _lifecycle.activePort;
  bool get usingFallbackPort => _lifecycle.usingFallbackPort;
  List<String> get missingCapabilities => _lifecycle.missingCapabilities;

  // Episode handles can be recycled after restart. Keep proof only for the
  // issuing child and original server, catalogue, episode and label.
  final _features = <(String, String?, int, String), int?>{};

  DanmuMatchFetchResult? _rememberFeature(DanmuMatchFetchResult? result) {
    if (result != null && identical(sidecarSessionId, result.sidecarSessionId)) {
      final key = (result.serverUrl, result.catalogId, result.episodeId, result.label);
      final row = DanmuSearchTerms.episodeLabel(result.label, result.bangumiTitle);
      if (result.trusted && result.verifiedFeature &&
          DanmuSearchTerms.isVerifiedFeatureEntryTitle(row, catalogue: result.bangumiTitle)) {
        final duration = DanmuMatchService.featureDuration(result);
        if (duration != null || !_features.containsKey(key)) _features[key] = duration;
        if (_features.length > 256) _features.remove(_features.keys.first);
      }
    }
    return result;
  }

  Object _session = Object();
  int _sessionGeneration = -1;
  Object get sidecarSessionId {
    if (_sessionGeneration != _policy.generation) {
      _sessionGeneration = _policy.generation;
      _features.clear();
      _session = Object();
    }
    return _session;
  }

  bool get unhardenedSidecarDetected => _lifecycle.unhardenedSidecarDetected;
  bool get inFailureBackoff => _lifecycle.inFailureBackoff;
  SidecarFailureKind get lastFailureKind => _lifecycle.lastFailureKind;
  void clearFailureBackoff() => _lifecycle.clearFailureBackoff();
  bool get isRunningOrExternal => _lifecycle.isRunningOrExternal;
  String? get adminToken => _lifecycle.adminToken;
  String? get lastProxyWarningCode => _lifecycle.lastProxyWarningCode;
  String? get lastProxyNotice => _lifecycle.lastProxyNotice;

  String redactSensitiveText(String input) =>
      _lifecycle.redactSensitiveText(input);

  Future<DanmuProxyApplyResult> applyOutboundProxy(
    DanmakuOutboundProxyConfig config,
  ) =>
      _lifecycle.applyOutboundProxy(config);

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
    DanmuSearchContext? context,
    DanmuMatchRun? execution,
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    int? fallbackSeasonNumber,
    List<String> extraTitles = const <String>[],
    Duration? deadlineOverride,
  }) =>
      _match.matchAndFetch(
        execution: execution,
        sourceId: sourceId,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        videoDurationSeconds: videoDurationSeconds,
        fallbackTitle: fallbackTitle,
        fallbackEpisodeNumber: fallbackEpisodeNumber,
        fallbackSeasonNumber: fallbackSeasonNumber,
        context: context,
        extraTitles: extraTitles,
        deadlineOverride: deadlineOverride,
      ).then(_rememberFeature);

  DanmuMatchRun? _boundSupplement;

  void cancelBoundSupplement() {
    _boundSupplement?.cancel();
    _boundSupplement = null;
  }

  /// Optional lookup for a verified pool restored from a binding or archive.
  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    DanmuSearchContext? context,
    required String sourceId,
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
  }) async {
    cancelBoundSupplement();
    final run = _boundSupplement = DanmuMatchRun();
    try {
      return await _match.fetchSupplementFor(
        primary,
        execution: run,
        sourceId: sourceId,
        fileName: fileName,
        fallbackTitle: fallbackTitle,
        episodeNumber: episodeNumber,
        seasonNumber: seasonNumber,
        context: context,
        extraTitles: extraTitles,
      );
    } finally {
      if (identical(_boundSupplement, run)) _boundSupplement = null;
    }
  }

  static final _legacyOwners = Expando<Object>();

  /// Managed receipts may expire within one child session. Recheck the
  /// catalogue for these and for external children with no visible generation.
  Future<DanmuMatchFetchResult?> fetchBinding(
    DanmakuEpisodeBinding binding, {
    required DanmuMatchRun execution,
    Duration? budget,
  }) async {
    final session = sidecarSessionId;
    final initial = identical(binding.sidecarSessionId, DanmakuEpisodeBinding.initialSession) &&
        _policy.generation == 0 && isManagedRunning &&
        identical(_legacyOwners[binding] ??= session, session);
    final scoped = binding.catalogId?.trim().startsWith('vl1.') == true &&
        _managedPrimary(DanmuRequestPolicy.resolve(_servers, binding.serverUrl)?.url ?? '');
    final fields = binding.label.split(' · ');
    final title = binding.bangumiTitle ?? fields.first;
    final row = DanmuSearchTerms.episodeLabel(binding.label, title);
    if (!scoped && state != SidecarLifecycleState.external &&
        (initial || identical(binding.sidecarSessionId, session))) {
      final comments = await fetchCommentsByEpisodeId(binding.episodeId,
        execution: execution, sourceId: 'danmu_api', server: binding.serverUrl,
        timeoutOverride: budget);
      if (comments.isEmpty || !identical(session, sidecarSessionId)) return null;
      final key = (binding.serverUrl, binding.catalogId, binding.episodeId, binding.label);
      final feature = (_features.containsKey(key) && DanmuSearchTerms.isVerifiedFeatureEntryTitle(row, catalogue: title)) ||
          DanmuSearchTerms.featureBinding(title, row,
          explicit: DanmuMatchService.expectsFeature(execution));
      return DanmuMatchService.withFeatureDuration(DanmuMatchFetchResult(
          trusted: true, label: binding.label,
          verifiedFeature: feature,
          sidecarSessionId: session,
          episodeId: binding.episodeId, comments: comments,
          serverUrl: binding.serverUrl, serverLabel: binding.serverLabel,
          catalogId: binding.catalogId, bangumiTitle: binding.bangumiTitle,
          providerEpisodeNumber: binding.providerEpisodeNumber), _features[key]);
    }
    final number = binding.providerEpisodeNumber ??
        DanmuSearchTerms.episodeEvidence(fields.last).number;
    if (number == null || title.isEmpty || (binding.bangumiTitle == null && fields.length == 1)) return null;
    if (scoped && binding.isManual && DanmuMatchService.requiresExactEpisode(row)) {
      return _match.fetchSelectedExtra(binding, title, row, number, execution, budget);
    }
    final labelled = DanmuSearchTerms.episodeEvidence(row).number;
    return fetchEpisodeByBangumiId(
      execution: execution, sourceId: 'danmu_api',
      bangumiId: binding.catalogId ?? '', episodeNumber: number,
      labelOffset: labelled == null || labelled == number ? null : labelled - number,
      bangumiTitle: title, serverUrl: binding.serverUrl, serverLabel: binding.serverLabel,
      deadlineOverride: budget,
    );
  }

  /// Fetches danmaku directly for a known `(serverUrl, bangumiId, episodeNumber)`
  /// without running anime search.
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    DanmuMatchRun? execution,
    int? labelOffset,
    required String sourceId,
    required Object bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) =>
      _match.fetchEpisodeByBangumiId(
        execution: execution,
        labelOffset: labelOffset,
        sourceId: sourceId,
        bangumiId: bangumiId,
        episodeNumber: episodeNumber,
        bangumiTitle: bangumiTitle,
        serverUrl: serverUrl,
        serverLabel: serverLabel,
        deadlineOverride: deadlineOverride,
      ).then(_rememberFeature);

  /// Searches anime candidates via `GET /api/v2/search/anime`.
  ///
  /// Without [server] every configured endpoint is queried in parallel and
  /// results are merged in configured endpoint order (same bangumiId on
  /// different servers stays distinct so binding can target the richer pool).
  /// The whole fan-out is bounded by [searchDeadline]; a slow or wedged
  /// endpoint can no longer add its own timeout on top of the others.
  ///
  /// [onPartialResults] emits each endpoint and catalog ID at most once.
  /// A managed manual search can expose committed rows before the final
  /// document. Other endpoints publish only when their JSON response settles.
  /// The returned list contains completed results in configured endpoint order.
  /// A stream interrupted after the first batch cannot claim final success.
  /// The callback is synchronous. Its exceptions cannot abort the fan-out.
  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    DanmuManualQuery? query,
    String? server,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) =>
      _servicesConfigured && DanmuRequestPolicy.resolve(_servers, server) == null ? Future.value(const []) :
      _search.searchAnime(
        keyword,
        query: query,
        server: server,
        onPartialResults: onPartialResults,
      );

  /// Fetches episode list for [bangumiId] via `GET /api/v2/bangumi/:id`.
  Future<List<DanmuEpisodeInfo>> fetchBangumiEpisodes(
    String bangumiId, {
    DanmuManualQuery? query,
    String? server,
  }) =>
      DanmuRequestPolicy.resolve(_servers, server) == null ? Future.value(const []) : _search.fetchBangumiEpisodes(
        bangumiId,
        query: query,
        server: server,
      );

  /// [timeoutOverride] lets a caller with an outer deadline (the C2 auto-load
  /// coordinator) cap a single fetch below [commentRequestTimeout]; a null value
  /// keeps the existing behaviour exactly.
  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    DanmuMatchRun? execution,
    required String sourceId,
    String? server,
    Duration? timeoutOverride,
  }) =>
      _match.fetchCommentsByEpisodeId(
        episodeId,
        execution: execution,
        sourceId: sourceId,
        server: server,
        timeoutOverride: timeoutOverride,
      );

  final _directRequests = <DanmuMatchRun>{};
  void cancelDirectRequests() {
    for (final run in _directRequests) {
      run.cancel();
    }
  }

  /// Fetches danmaku by a public streaming/video direct URL after strict
  /// client-side policy validation and sidecar SSRF protection.
  ///
  /// Rejected URLs fail locally with zero network requests and zero sidecar wakeups.
  Future<DanmuDirectUrlFetchResult> fetchCommentsByDirectUrl(
    String rawUrl, {
    required String sourceId,
    Duration? timeoutOverride,
  }) async {
    final trimmed = rawUrl.trim();
    _lifecycle.registerRedactedDirectUrl(trimmed);
    final validation = DanmakuDirectUrlPolicy.validate(trimmed);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: validation.errorCode ?? 'invalid_direct_url',
      );
    }
    if (_servers.isEmpty) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'sidecar_unconfigured',
      );
    }
    final primary = _servers.first;
    final run = DanmuMatchRun();
    _directRequests.add(run);
    final outcome = await _policy.guarded<List<DanmakuComment>>(
      _policy.generation, primary, _policy.commentBudget(timeoutOverride),
      (timeout) => _transport.fetchCommentsByDirectUrl(
        primary, validation.normalizedUrl!,
        sourceId: sourceId, timeout: timeout, cancelled: run.cancelled,
      ),
      run: run,
      countsAsBreakerFailure: (err) =>
          err is! DanmuDirectUrlRejectedException &&
          (err is! DanmuHttpStatusException || err.countsAsBreakerFailure),
    ).whenComplete(() => _directRequests.remove(run));
    return DanmuDirectUrlFetchResult(
      comments: outcome.value ?? const [],
      platformId: validation.platformId,
      canonicalTargetKey: validation.canonicalTargetKey,
      isRebuildable: validation.isRebuildable,
      serverUrl: primary.url,
      serverLabel: primary.label,
      errorCode: outcome.value == null ? outcome.errorCode ?? 'direct_fetch_failed' : null,
    );
  }

  /// The aggregate endpoint can succeed even though an upstream timed out.
  /// Read managed source health only, never probe an external admin surface.
  Future<void> readSearchHealth(DanmuManualQuery query) async {
    final token = adminToken;
    final session = query.sidecarSessionId ?? sidecarSessionId;
    bool current() => query.active && token == adminToken && identical(session, sidecarSessionId);
    if (!current()) return;
    List<DanmuManagedSourceStatus> sources = const [];
    if (isManagedRunning && token != null && !missingCapabilities.contains('来源管理接口')) {
      try {
        final snapshot = await _transport.fetchManagedSourceStatuses(
          _servers.first.url, token, timeout: const Duration(milliseconds: 300),
          cancelled: query.cancelled,
        );
        sources = snapshot.sources;
      } catch (_) {
        // Optional readback failures leave only the manual endpoint status.
      }
    }
    if (!current()) return;
    query.sourceHealth = List.unmodifiable(_buildMergedSnapshots(sources, manual: true));
    query.observeManagedSources(sources);
  }

  /// Collects local endpoint breaker states plus, when a managed sidecar is
  /// currently running, Node provider health states without waking an idle child
  /// or probing an `external` instance's private management surface.
  Future<List<DanmakuSourceStatusSnapshot>> fetchSourceHealthSnapshots() async {
    if (_servers.isEmpty || _lifecycle.isDisposed) {
      return const <DanmakuSourceStatusSnapshot>[];
    }
    if (!_lifecycle.isManagedRunning) {
      return _endpointSnapshotsOnly();
    }
    final token = _lifecycle.adminToken;
    if (token == null || token.isEmpty) {
      return _endpointSnapshotsOnly();
    }
    try {
      final snap = await _transport.fetchManagedSourceStatuses(
        _servers.first.url,
        token,
      );
      if (token != _lifecycle.adminToken) return _endpointSnapshotsOnly();
      return _buildMergedSnapshots(snap.sources);
    } on DanmuAdminCapabilityUnsupportedException {
      return _endpointSnapshotsOnly();
    } catch (_) {
      return _endpointSnapshotsOnly();
    }
  }

  /// Persists the enable/disable state for a managed source and synchronizes it
  /// immediately if the managed sidecar is running, or upon next managed launch.
  Future<void> setManagedSourceEnabled(String sourceKey, bool enabled) async {
    final key = sourceKey.trim();
    if (key.isEmpty || _lifecycle.isDisposed) return;
    _managedSourceEnabledOverrides[key] = enabled;
    if (!_lifecycle.isManagedRunning || _servers.isEmpty) return;
    final token = _lifecycle.adminToken;
    if (token == null || token.isEmpty) return;
    try {
      await _transport.setManagedSourceEnabled(
        _servers.first.url,
        token,
        key,
        enabled,
      );
    } on DanmuAdminCapabilityUnsupportedException {
      // Tolerate older sidecar builds; desired state remains tracked locally.
    } catch (_) {
      // Transient transport failure does not revert user toggle intent.
    }
  }

  /// True dual-layer breaker reset & readback:
  /// 1. Pause automatic dispatch;
  /// 2. Advance policy generation so in-flight calls cannot re-poison state;
  /// 3. Clear Dart endpoint circuit breakers;
  /// 4. If a managed process is running, call `/_vela/admin/sources/reset`
  ///    (or restart owned process if it lacks admin endpoints; never touch
  ///    `external`, never wake `idle`/`stopped`) and read back snapshots;
  /// 5. Resume automatic dispatch.
  Future<DanmuBreakerResetReport> resetBreakersAndReadBack({
    String? sourceKey,
  }) async {
    _policy.pauseAutoDispatch();
    try {
      _policy.advanceGeneration();
      _policy.clearBreakers();
      clearFailureBackoff();

      if (_lifecycle.isDisposed) {
        return const DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: false,
          statuses: <DanmakuSourceStatusSnapshot>[],
          warningCode: 'disposed',
        );
      }

      if (_servers.isEmpty) {
        return const DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: false,
          statuses: <DanmakuSourceStatusSnapshot>[],
          warningCode: 'sidecar_unconfigured',
        );
      }

      if (state == SidecarLifecycleState.external) {
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: true,
          statuses: _endpointSnapshotsOnly(),
          warningCode: 'external_sidecar_untouched',
        );
      }

      if (!_lifecycle.isManagedRunning) {
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: false,
          statuses: _endpointSnapshotsOnly(),
        );
      }

      final token = _lifecycle.adminToken;
      if (token == null || token.isEmpty) {
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: false,
          statuses: _endpointSnapshotsOnly(),
          warningCode: 'missing_admin_token',
        );
      }

      // A legacy 404 is permission to restart only the child we queried.
      DanmuBreakerResetReport superseded() => DanmuBreakerResetReport(
        clientReset: true,
        serverReset: false,
        externalUntouched: state == SidecarLifecycleState.external,
        statuses: _endpointSnapshotsOnly(),
        warningCode: 'superseded',
      );
      try {
        final snap = await _transport.resetManagedSourceBreakers(
          _servers.first.url,
          token,
          sourceKey: sourceKey,
        );
        if (token != _lifecycle.adminToken) return superseded();
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: true,
          externalUntouched: false,
          statuses: _buildMergedSnapshots(snap.sources),
        );
      } on DanmuAdminCapabilityUnsupportedException {
        if (token != _lifecycle.adminToken) return superseded();
        final restarted = await _lifecycle.restartManagedProcess();
        final statuses = await fetchSourceHealthSnapshots();
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: restarted,
          externalUntouched: false,
          statuses: statuses,
          warningCode:
              restarted ? 'restarted_legacy_sidecar' : 'legacy_restart_failed',
        );
      } catch (err) {
        if (token != _lifecycle.adminToken) return superseded();
        final statuses = await fetchSourceHealthSnapshots();
        return DanmuBreakerResetReport(
          clientReset: true,
          serverReset: false,
          externalUntouched: false,
          statuses: statuses,
          warningCode: DanmuRequestPolicy.classifyErrorCode(err),
        );
      }
    } finally {
      _policy.resumeAutoDispatch();
    }
  }

  Future<void> _syncManagedSourceOverridesOnLaunch(String adminToken) async {
    if (_servers.isEmpty || _managedSourceEnabledOverrides.isEmpty) return;
    final primary = _servers.first.url;
    for (final entry in _managedSourceEnabledOverrides.entries.toList()) {
      if (adminToken != _lifecycle.adminToken) return;
      try {
        await _transport.setManagedSourceEnabled(
          primary,
          adminToken,
          entry.key,
          entry.value,
        );
      } catch (_) {
        // Best-effort sync; individual source toggle stays independent.
      }
    }
  }

  List<DanmakuSourceStatusSnapshot> _endpointSnapshotsOnly() =>
      _buildMergedSnapshots(const <DanmuManagedSourceStatus>[]);

  List<DanmakuSourceStatusSnapshot> _buildMergedSnapshots(
    List<DanmuManagedSourceStatus> managedSources, {
    bool manual = false,
  }) {
    final now = _clock();
    final out = <DanmakuSourceStatusSnapshot>[];
    for (final (i, ep) in _policy.allEndpointBreakerSnapshots(_servers, manual: manual).indexed) {
      final host = _sanitizedHost(ep.serverUrl);
      final rawLabel = ep.serverLabel.trim().isEmpty ? host : ep.serverLabel.trim();
      out.add(
        DanmakuSourceStatusSnapshot(
          sourceKey: 'endpoint:$i',
          displayName: rawLabel != host ? '$rawLabel ($host)' : host.isEmpty ? 'endpoint:$i' : host,
          providerManaged: false,
          enabled: true,
          state: ep.isOpen ? DanmakuSourceHealthState.cooldown : ep.lastOutcome,
          hitCount: ep.hitCount,
          consecutiveFailures: ep.consecutiveFailures,
          cooldownRemainingMs: ep.cooldownRemainingMs,
          errorCode: ep.lastErrorCode,
          updatedAt: now,
        ),
      );
    }
    for (final s in managedSources) {
      out.add(
        DanmakuSourceStatusSnapshot(
          sourceKey: s.sourceKey,
          displayName: s.displayName,
          providerManaged: true,
          enabled: s.enabled,
          state: s.state,
          hitCount: s.hitCount,
          consecutiveFailures: s.consecutiveFailures,
          cooldownRemainingMs: s.cooldownRemainingMs,
          errorCode: s.errorCode,
          updatedAt: now,
        ),
      );
    }
    return out;
  }

  static String _sanitizedHost(String url) { final u = Uri.tryParse(url); return u == null || u.host.isEmpty ? 'local' : (u.hasPort ? '${u.host}:${u.port}' : u.host); }
  Future<bool> probeEndpointHealth(String url) => _transport.probeHealth(DanmuRequestPolicy.normalizeUrl(url), requireApi: false);
  Future<void> switchActiveEndpoint(String activeUrl, List<DanmuServer> remoteServers) async {
    final next = _normalizeServers(remoteServers, activeUrl);
    if (next.isEmpty) return;
    _policy.retainServers(next);
    _servicesConfigured = true;
    _servers..clear()..addAll(next);
    await _lifecycle.reconfigurePrimary(next.first.url);
  }
  Future<void> stop() => _lifecycle.stop();
  Future<void> dispose() => _lifecycle.dispose();
}
