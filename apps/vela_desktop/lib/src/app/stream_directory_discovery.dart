import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_transport.dart';
import '../quality/windows_proxy_resolver.dart';
import '../quality/network_settings.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/stream_rules/resolution/models.dart'
    show validateRuleOutbound, fetchRuleHttp, ruleHttpException, fallbackHttpStatus;
import '../media/stream_rules/resolution/tls_fallback.dart';
import '../media/stream_rules/resolution/webview_bridge.dart' show WebViewChallengePolicy;
import '../media/stream_search_query_planner.dart';
import '../media/stream_source_probe_pool.dart';
import '../media/webview_media_sniffer.dart';
import 'stream_open_budget.dart';
import 'stream_play/site_policy.dart' show pageRoute;
import 'stream_discovery/episode_tokens.dart' show candidateRemake, remakeConflict, workParts;
export '../media/stream_episode_match.dart' show stripStreamSeasonBaseAlias;

@immutable
final class StreamPlayChapter {
  const StreamPlayChapter({
    required this.episode,
    required this.query,
    required this.displayTitle,
    required this.seriesTitle,
    this.subjectId,
    this.subjectYear,
    this.subjectEpisodeCount,
    this.resolveLocalEpisode,
    this.catalogComplete = false,
    this.year,
    this.originalTitle,
    this.seasonEpisodeNumber,
    this.absoluteEpisodeNumber,
    this.resumePreferredRuleId,
    this.seasonNumber,
    this.episodeNumber,
    this.isNonMainFeature = false,
    this.duration,
  });

  final LogicalEpisodeKey episode;
  final StreamEpisodeQuery query;
  final String displayTitle;
  final String seriesTitle;
  final int? subjectId;
  final int? subjectYear;
  final int? subjectEpisodeCount;
  final Future<LogicalEpisodeKey?> Function()? resolveLocalEpisode;
  final bool catalogComplete;
  final String? year;
  final String? originalTitle;
  final int? seasonEpisodeNumber;
  final int? absoluteEpisodeNumber;
  final String? resumePreferredRuleId;
  final int? seasonNumber;
  final int? episodeNumber;
  final bool isNonMainFeature;
  final Duration? duration;
}

/// Expands aliases by placing stripped base aliases first, then raw trimmed
/// aliases, preserving order and uniqueness.
List<String> expandStreamSearchAliases(Iterable<String?> rawAliases) {
  final values = rawAliases.toList(growable: false);
  final seen = <String>{};
  final aliases = <String>[];
  void add(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    if (seen.add(trimmed)) aliases.add(trimmed);
  }

  for (final raw in values) {
    add(stripStreamSeasonBaseAlias(raw));
  }
  values.forEach(add);
  return List<String>.unmodifiable(aliases);
}

String encodeStreamRuleSourceId(String ruleId, String version) =>
    'stream-rule:${Uri.encodeComponent(ruleId)}:${Uri.encodeComponent(version)}';

({String ruleId, String version})? decodeStreamRuleSourceId(String? sourceId) {
  if (sourceId == null) return null;
  const prefix = 'stream-rule:';
  if (!sourceId.startsWith(prefix)) return null;
  final rest = sourceId.substring(prefix.length);
  final split = rest.indexOf(':');
  if (split <= 0 || split >= rest.length - 1) return null;
  try {
    final ruleId = Uri.decodeComponent(rest.substring(0, split));
    final version = Uri.decodeComponent(rest.substring(split + 1));
    if (ruleId.trim().isEmpty || version.trim().isEmpty) return null;
    return (ruleId: ruleId, version: version);
  } catch (_) {
    return null;
  }
}

String encodeStreamRoadRouteId(String roadName) => 'stream-road:${base64Url.encode(utf8.encode(roadName.trim()))}';

String? decodeStreamRoadRouteId(String? routeId) {
  if (routeId == null || !routeId.startsWith('stream-road:')) return null;
  try {
    final value = utf8.decode(base64Url.decode(base64Url.normalize(routeId.substring('stream-road:'.length)))).trim();
    return value.isEmpty ? null : value;
  } catch (_) {
    return null;
  }
}

@immutable
base class StreamEpisodeProbeInput {
  StreamEpisodeProbeInput({
    required Iterable<CompiledStreamRule> rules,
    required this.work,
    required this.episode,
    this.manualRuleId,
    this.manualRoadName,
    this.manualRoadIndex,
    this.manualWorkKeyword,
    Iterable<String> rememberedQueries = const [],
    this.manualWorkIndex,
    this.manualWorkItem,
    this.confirmedRuleId,
    this.onRoads,
    this.httpClient,
    this.transport,
    StreamAddressPolicy addressPolicy = const StreamAddressPolicy.desktop(),
    this.resolveProxyForTesting,
    this.budgetConfig = const StreamOpenBudgetConfig(),
    this.clock,
    this.webViewTimeout = const Duration(seconds: 90),
    this.onWebViewChallengeRequired,
    this.httpRequestTimeout,
    this.next,
  }) : addressPolicy = addressPolicy.forRace([
         for (final rule in rules)
           if (addressPolicy.routeFor(rule) != null ||
               addressPolicy.useSystemProxy && resolveProxyForTesting == null ||
               VelaNetworkSettingsStore.instance.value.routeForRule(rule.document.id) ==
                   StreamSourceNetworkRoute.proxy)
             addressPolicy.routeFor(rule) ?? StreamRuleRoute(rule),
       ], interactive: (manualRuleId?.trim().isNotEmpty ?? false) || rules.length == 1),
       rememberedQueries = List.unmodifiable(rememberedQueries),
       rules = List<CompiledStreamRule>.unmodifiable(rules);
  final List<String> rememberedQueries;
  List<String> queriesFor(CompiledStreamRule rule) => rememberedQueries;
  final List<CompiledStreamRule> rules;
  final StreamEpisodeQuery work;
  final LogicalEpisodeKey episode;
  final String? manualRuleId;
  final String? manualRoadName;
  final int? manualRoadIndex;
  final String? manualWorkKeyword;
  final int? manualWorkIndex;
  final StreamRuleSearchItem? manualWorkItem;
  final String? confirmedRuleId;
  final void Function(String, List<StreamRuleChapterRoad>)? onRoads;
  final StreamRuleHttpClient? httpClient;
  final StreamTransport? transport;
  final StreamAddressPolicy addressPolicy;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  final StreamOpenBudgetConfig budgetConfig;
  final DateTime Function()? clock;
  final Duration webViewTimeout;
  final WebViewChallengeCallback? onWebViewChallengeRequired;
  final Duration? httpRequestTimeout;
  final ({LogicalEpisodeKey episode, StreamEpisodeQuery work})? next;
}

// The native scheduler also checks its live candidate count. A filtered
// automatic race must keep the stricter admission decision on both bridges.
final class _SilentProbe extends StreamWebViewSniffer implements WebViewChallengePolicy {
  _SilentProbe(this.inner);
  final WebViewChallengePolicy inner;
  @override
  bool get fastStart => inner.fastStart;
  @override
  bool get allowInteractiveChallenge => false;
  @override
  bool beginVerification(String id) => false;
  @override
  void recordCaptureFailure(StreamRulePageCaptureResult failure) => inner.recordCaptureFailure(failure);
  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) => inner.capturePage(request);
  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) => inner.sniff(request);
  @override
  Future<void> cancelSession(String id) => inner.cancelSession(id);
  @override
  Future<bool> showChallengeWindow(String id) async => false;
  @override
  Future<void> hideChallengeWindow(String id) => inner.hideChallengeWindow(id);
}

/// Shared static pipeline. Foreground calls can additionally supply a sniffer.
final class StreamEpisodeProbe {
  StreamEpisodeProbe(this.request, StreamWebViewSniffer? browser)
      : sniffer = !request.addressPolicy.allowInteractiveChallenge &&
            browser is WebViewChallengePolicy && browser.allowInteractiveChallenge
          ? _SilentProbe(browser) : browser;
  final StreamEpisodeProbeInput request;
  final StreamWebViewSniffer? sniffer;

  Future<StreamRuleResolutionResult> resolvePage(
    StreamProbeSource b,
    StreamEpisodeProbeMatch match,
    StreamRuleChapterSelection selection,
    StreamRequestCancellation cancellation, {
    bool force = false,
    bool silent = false,
    Set<String> excludedMediaUrls = const {},
  }) async {
    final rule = match.rule;
    final timeout = request.httpRequestTimeout ?? request.budgetConfig.resolveTimeout;
    const fast = Duration(milliseconds: 2500);
    final route = pageRoute(rule, force: force, hasBrowser: sniffer != null);
    Future<StreamRuleResolutionResult> run() =>
        StreamRuleResolver(
          adapter: const StreamRuleAdapter(preferDirectMedia: true),
          transport: b.session._client,
          approvedHosts: b.approvedHosts,
          requestTimeout: rule.requiresWebview && timeout > fast ? fast : timeout,
          clock: request.clock,
          webViewSniffer: silent ? null : sniffer,
          webViewTimeout: request.webViewTimeout,
          onWebViewChallengeRequired: silent ? null : request.onWebViewChallengeRequired,
        ).resolve(
          rule: rule, tls: b.tls,
          keyword: match.keyword,
          workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => match.workIndex),
          chapterSelection: selection,
          cancellation: cancellation,
          mode: silent ? StreamResolutionMode.staticOnly : StreamResolutionMode.automatic,
          tryStaticFirst: route.tryStatic,
          forceWebViewSniff: !silent && route.sniff && !route.tryStatic,
          excludedMediaUrls: excludedMediaUrls,
          preloadedWorkItem: match.selectedItem,
          preloadedChapterRoads: match.chapterRoads,
        );
    try {
      return await runZoned(run, zoneValues: {StreamAddressPolicy: b.addressPolicy});
    } finally {
      if (cancellation.isCancelled) b.tls.clear();
    }
  }

  Future<StreamEpisodeProbeOutcome> runProbe(StreamProbeSource binding, StreamRequestCancellation cancellation) =>
      _discover(binding, cancellation).whenComplete(() {
        if (cancellation.isCancelled) binding.tls.clear();
      });

  StreamEpisodeProbeMatch selectRoad(StreamEpisodeProbeMatch match, StreamRuleChapterSelection selection, {
    List<StreamRuleChapterSelection>? remainingRoads,
  }) {
    final road = match.chapterRoads[selection.roadIndex];
    final chapter = road.episodes[selection.episodeIndex];
    final remaining = [match.chapterSelection, ...match.fallbackChapterSelections].skipWhile((e) => e != selection).skip(1);
    return StreamEpisodeProbeMatch(
      rule: match.rule,
      keyword: match.keyword,
      workIndex: match.workIndex,
      selectedItem: match.selectedItem,
      chapterRoads: match.chapterRoads,
      chapterSelection: selection,
      preloadedHit: match.preloadedHit,
      chapterMs: match.chapterMs,
      queryFallbackTier: match.queryFallbackTier,
      fallbackChapterSelections: remainingRoads ?? remaining.toList(),
      sourceRef: _buildSourceRef(
        rule: match.rule,
        selected: match.selectedItem,
        road: road,
        roadIndex: selection.roadIndex,
        chapter: chapter,
        chapterIndex: selection.episodeIndex,
      ),
    );
  }

  SourceItemRef _buildSourceRef({
    required CompiledStreamRule rule,
    required StreamRuleSearchItem selected,
    required StreamRuleChapterRoad road,
    required int roadIndex,
    required StreamRuleChapter chapter,
    required int chapterIndex,
  }) {
    // Preserve existing partitions for plain, unambiguous detail paths.
    final workIdentity = _stableWorkIdentity(selected);
    final sourceItemId = _stableItemField(selected.source ?? selected.id);
    final roadIdentity = _stableRoadIdentity(road, roadIndex);
    final chapterIdentity = _stableChapterIdentity(chapter, chapterIndex);
    final seed = <String>['v1', rule.document.id, workIdentity, sourceItemId, roadIdentity, chapterIdentity].join('\u0000');
    return SourceItemRef(
      endpointId: 'stream-rule:${rule.document.id}',
      providerItemId: 'stream:${streamIdentityDigest(seed)}',
      kind: MediaSourceKind.communityExtension,
      locator: null,
      seriesCanonicalId: request.episode.resolvedSeriesId,
      episodeKey: request.episode.episodeKey,
    );
  }

  Future<_ProbeStageFetchResult> _fetchForProbeStage(
    StreamProbeSource binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat, {
    required bool allowWebViewCapture,
    (String, int)? searchKey,
  }) async {
    final client = binding.session._client;
    final blocked = client.validateOutbound(request);
    if (blocked != null) return _ProbeStageFetchResult(StreamRuleHttpResult.failure(blocked));
    final clock = Stopwatch()..start();
    final tls = binding.tls;
    final prefer = tls.prefersBrowser(request.uri) && tls.rejection(request, available: sniffer != null) == null;
    Future<_ProbeStageFetchResult> retry(bool reuse) async {
      if (!allowWebViewCapture) {
        return const _ProbeStageFetchResult(StreamRuleHttpResult.failure(StreamFetchStatus.tlsError));
      }
      final captured = await _captureForProbeStage(binding, request, cancellation,
          timeout - clock.elapsed, responseFormat, tlsRetry: true, reuse: reuse);
      return _ProbeStageFetchResult(captured, usedWebView: true, tlsRetry: true);
    }
    if (cancellation.isCancelled || !tls.current || !identical(tls.rule, binding.rule)) {
      return const _ProbeStageFetchResult(StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    if (prefer) return retry(true);
    Future<StreamRuleHttpResult> fetch(StreamRequestCancellation token) =>
        fetchRuleHttp(client, request, token, timeout);
    final initial = searchKey == null
        ? await fetch(cancellation)
        : await StreamSearchFlights.send(
            scope: (this.request.httpClient ?? this.request.transport ?? binding.session, timeout),
            rule: binding.rule,
            query: searchKey.$1,
            page: searchKey.$2,
            cancellation: cancellation,
            fetch: fetch,
          );
    if (initial.status == StreamFetchStatus.tlsError) return retry(false);
    if (cancellation.isCancelled || !tls.current) {
      return const _ProbeStageFetchResult(StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    final response = initial.response;
    final block = response == null ? initial.blockCode : streamRuleBlockCode(
        response.headers, response.bodyText, statusCode: response.statusCode);
    final status = response?.statusCode ?? initial.statusCode;
    if (block != null || status == 403) {
      final code = block ?? 'site_blocked';
      binding.accessCode = code;
      if (this.request.addressPolicy.manualVerification != null) {
        return _ProbeStageFetchResult(StreamRuleHttpResult.failure(
            StreamFetchStatus.httpError, statusCode: status, blockCode: code));
      }
    }
    final canUseWebView = sniffer != null;
    if (!canUseWebView || !allowWebViewCapture || !_probeBlocked(initial, request)) {
      return _ProbeStageFetchResult(initial);
    }
    final captured = await _captureForProbeStage(binding, request, cancellation, timeout, responseFormat);
    return _ProbeStageFetchResult(captured, usedWebView: true);
  }

  Future<StreamRuleHttpResult> _captureForProbeStage(
    StreamProbeSource binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat, {
    bool tlsRetry = false, bool reuse = false,
  }) async {
    final tls = binding.tls;
    if (cancellation.isCancelled || !tls.current) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    if (tlsRetry) {
      final code = tls.rejection(request, available: sniffer != null);
      if (code != null) {
        StreamTlsFallbackState.reportRejection(request.stage, code);
        binding.recordCaptureFailure(StreamRulePageCaptureResult.failure(
          StreamRuleResolutionStatus.transportFailure, fetchStatus: StreamFetchStatus.tlsError, diagnosticCode: code));
        return const StreamRuleHttpResult.failure(StreamFetchStatus.tlsError);
      }
    }
    if (sniffer == null || !StreamTlsFallbackState.readOnly(request)) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.invalidRequest);
    }
    final limit = this.request.webViewTimeout;
    final active = tlsRetry && sniffer is! BudgetedWebViewSniffer && timeout < limit ? timeout : limit;
    if (active <= Duration.zero) return const StreamRuleHttpResult.failure(StreamFetchStatus.timeout);
    final control = binding.captureControl ?? binding.session._client.directoryControl;
    if (control?.reserveDirectoryRequest(request.stage == StreamRuleStageKind.search) == false) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    (reuse ? StreamBrowserEvent.reuseTls : tlsRetry ? StreamBrowserEvent.retryTls : StreamBrowserEvent.capture)
        .report(request.stage);
    final capture = await runZoned(() => captureStreamRulePage(
      sniffer: sniffer,
      url: request.uri,
      approvedHosts: binding.approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: request.headers,
      timeout: active, tlsRetry: tlsRetry,
      cancel: cancellation,
      sessionId: nextPageCaptureSessionId(binding.rule),
      onChallengeRequired: this.request.onWebViewChallengeRequired,
    ), zoneValues: {StreamAddressPolicy: binding.addressPolicy});
    if (cancellation.isCancelled || !tls.current) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    if (capture.ok) {
      if (tlsRetry) StreamBrowserEvent.verified.report(request.stage);
      return StreamRuleHttpResult.success(capture.response!);
    }
    if (tlsRetry) {
      StreamBrowserEvent.failure(capture.status).report(request.stage);
    }
    // The bridge already notifies WebViewChallengePolicy once. Preserve the
    // same failure on this directory before reducing it to an HTTP status.
    binding.recordCaptureFailure(capture);
    final status = capture.status;
    if (status == StreamRuleResolutionStatus.timeout) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.timeout);
    }
    if (status == StreamRuleResolutionStatus.cancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    if (status == StreamRuleResolutionStatus.challengeDetected || status == StreamRuleResolutionStatus.siteBlocked) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError);
    }
    return StreamRuleHttpResult.failure(capture.fetchStatus ??
        (tlsRetry ? StreamFetchStatus.tlsError : StreamFetchStatus.protocolError));
  }

  bool _probeBlocked(StreamRuleHttpResult result, StreamRuleTransportRequest request) {
    if (!StreamTlsFallbackState.readOnly(request) ||
        !{StreamFetchStatus.ok, StreamFetchStatus.httpError, StreamFetchStatus.unreachable,
          StreamFetchStatus.protocolError}.contains(result.status)) {
      return false;
    }
    if (result.blockCode == 'challenge_detected') return true;
    if (result.ok && result.response != null) {
      final response = result.response!;
      if (fallbackHttpStatus(response.statusCode)) {
        return true;
      }
      return streamRuleLooksLikeChallenge(response.headers, response.bodyText, statusCode: response.statusCode);
    }
    final statusCode = result.statusCode;
    if (statusCode != null && fallbackHttpStatus(statusCode)) {
      return true;
    }
    return result.status == StreamFetchStatus.unreachable ||
        result.status == StreamFetchStatus.protocolError;
  }

}

base class StreamProbeSource {
  StreamProbeSource(StreamEpisodeProbeInput request, this.rule, {StreamTlsFallbackState? tls}) {
    final route = request.addressPolicy.routeFor(rule);
    addressPolicy = route == null ? request.addressPolicy : request.addressPolicy.forRule(route);
    this.tls = tls ?? StreamTlsFallbackState(rule, route);
    final supplied = request.transport;
    final reuse = supplied != null && identical(supplied.ruleRoute, route);
    final transport = reuse ? supplied : StreamTransport(
          allowedHosts: {...approvedHosts, ...rule.declaredPlayHosts},
          redirectHosts: approvedHosts,
          addressPolicy: addressPolicy,
          resolveProxyForTesting: request.resolveProxyForTesting,
        );
    final client = request.httpClient ?? StreamTransportRuleHttpClient(transport);
    session = StreamRuleHttpSession._(
      approvedHosts: approvedHosts,
      transport: transport,
      ownsTransport: !reuse, onClose: tls == null ? this.tls.clear : null,
      client: _RuleScopedHttpClient(client, approvedHosts, rule.declaredPlayHosts, rule.stages[StreamRuleStageKind.play]),
    );
  }
  final CompiledStreamRule rule;
  late final StreamTlsFallbackState tls;
  StreamOpenTaskControl? captureControl;
  late final StreamAddressPolicy addressPolicy;
  late final Set<String> approvedHosts = _ruleApprovedHosts(rule);
  late final StreamRuleHttpSession session;
  String? accessCode;
  StreamRulePageCaptureResult? captureFailure;
  // Access restrictions can win the whole probe even after another HTTP
  // request. Keep their evidence separate from the current request.
  StreamRulePageCaptureResult? accessCapture;
  void recordCaptureFailure(StreamRulePageCaptureResult failure) {
    captureFailure = failure;
    if (failure.status == StreamRuleResolutionStatus.challengeDetected ||
        failure.diagnosticCode?.split(':').first == 'challenge_window_closed' ||
        failure.status == StreamRuleResolutionStatus.siteBlocked && accessCapture == null) {
      accessCapture = failure;
    }
  }

  final chapter = Stopwatch();
  final search = Stopwatch();
  int queryTier = -1;
  bool fetchedSearch = false, fetchedChapter = false;
}

final class StreamRuleHttpSession {
  StreamRuleHttpSession._({
    required this.approvedHosts,
    required this._client,
    required this.transport,
    required this.ownsTransport, required this.onClose,
  });

  final Set<String> approvedHosts;
  final _RuleScopedHttpClient _client;
  // Share the validated transport, but leave the original page intact for
  // the static resolver, which has its own extractor and exclusion list.
  late final StreamRuleHttpClient playClient = _RuleScopedHttpClient(
    _client._inner, approvedHosts, _client._playHosts, _client.play,
    synthesizeVideo: false,
  );
  set directoryControl(StreamOpenTaskControl control) => _client.directoryControl = control;
  final StreamTransport transport;
  final bool ownsTransport;
  final void Function()? onClose;
  bool _leaseTransferred = false;
  bool _closed = false;

  bool get hasTransferredLease => _leaseTransferred;

  void markLeaseTransferred() {
    _leaseTransferred = true;
  }

  void closeOwnedOnce() {
    if (_closed) return;
    _closed = true;
    onClose?.call();
    if (ownsTransport) transport.close();
  }
}

final class _RuleScopedHttpClient implements StreamRuleHttpClient {
  StreamOpenTaskControl? directoryControl;
  _RuleScopedHttpClient(this._inner, this._approvedHosts, this._playHosts, this.play,
      {this.synthesizeVideo = true});
  final bool synthesizeVideo;
  final CompiledStreamRuleStage? play;

  final StreamRuleHttpClient _inner;
  final Set<String> _approvedHosts;
  final Set<String> _playHosts;
  final Map<String, StreamRuleHttpResult> _cache = <String, StreamRuleHttpResult>{};

  StreamFetchStatus? validateOutbound(StreamRuleTransportRequest request) =>
      validateRuleOutbound(request, _approvedHosts, _playHosts);

  @override
  Future<StreamRuleHttpResult> send(StreamRuleTransportRequest request, {required StreamRequestCancellation cancellation}) {
    if (cancellation.isCancelled) {
      return Future<StreamRuleHttpResult>.value(const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    final invalid = validateOutbound(request);
    if (invalid != null) {
      return Future<StreamRuleHttpResult>.value(StreamRuleHttpResult.failure(invalid));
    }
    final cacheable = request.stage == StreamRuleStageKind.search || request.stage == StreamRuleStageKind.chapter;
    final key = cacheable ? _requestKey(request) : null;
    if (key != null) {
      final cached = _cache[key];
      if (cached != null) {
        return Future<StreamRuleHttpResult>.value(cached);
      }
    }
    if (cacheable && directoryControl?.reserveDirectoryRequest(request.stage == StreamRuleStageKind.search) == false) {
      return Future.value(const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    return Future<StreamRuleHttpResult>.sync(() => _inner.send(request, cancellation: cancellation)).then((result) {
      final checked = _checkFinalAuthority(request, result);
      // Non-declarative resolver pages bypass parsePlayResponse. Feed the
      // same validated candidate through its HTML5 media and lease checks.
      final response = checked.response;
      if (synthesizeVideo && request.stage == StreamRuleStageKind.play &&
          response != null &&
          play?.listPlan == null &&
          (play?.fieldPlans.isEmpty ?? true) &&
          streamRuleBlockCode(response.headers, response.bodyText, statusCode: response.statusCode) == null) {
        final direct = const StreamRuleAdapter().directMediaUri(response, baseUri: request.uri);
        if (direct != null) {
          final url = const HtmlEscape(HtmlEscapeMode.attribute).convert(direct.toString());
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(
              statusCode: response.statusCode,
              bodyText: '<video src="$url"></video>',
              headers: response.headers,
              finalUri: response.finalUri,
            ),
          );
        }
      }
      if (key != null && checked.ok) _cache[key] = checked;
      return checked;
    }, onError: (Object error, StackTrace stackTrace) => ruleHttpException(error));
  }

  StreamRuleHttpResult _checkFinalAuthority(StreamRuleTransportRequest request, StreamRuleHttpResult result) {
    if (!result.ok || result.response == null) return result;
    final response = result.response!;
    final finalUri = response.finalUri ?? request.uri;
    final finalScheme = finalUri.scheme.toLowerCase();
    if ((finalScheme != 'http' && finalScheme != 'https') || finalUri.userInfo.isNotEmpty || finalUri.hasFragment) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.blockedRedirect);
    }
    final host = finalUri.host.toLowerCase();
    final declared = request.stage == StreamRuleStageKind.play &&
        finalUri.origin == request.uri.origin && _playHosts.contains(host);
    if (host.endsWith('.') || (!_approvedHosts.contains(host) && !declared)) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.blockedRedirect);
    }
    return result;
  }

  static String _requestKey(StreamRuleTransportRequest request) {
    final headers = request.headers.entries.map((entry) => '${entry.key.toLowerCase()}:${entry.value}').toList(growable: false)
      ..sort();
    return <String>[
      request.stage.name,
      request.format.name,
      request.method,
      request.uri.toString(),
      headers.join(';'),
      request.bodyText ?? '',
    ].join('\u0000');
  }
}

final class _ProbeStageFetchResult {
  const _ProbeStageFetchResult(this.result, {this.usedWebView = false, this.tlsRetry = false});

  final StreamRuleHttpResult result;
  final bool usedWebView, tlsRetry;
}

final class StreamEpisodeProbeMatch {
  const StreamEpisodeProbeMatch({
    required this.rule,
    required this.keyword,
    required this.workIndex,
    required this.selectedItem,
    required this.chapterRoads,
    required this.chapterSelection,
    required this.sourceRef,
    this.fallbackChapterSelections = const <StreamRuleChapterSelection>[],
    this.preloadedHit = false,
    this.chapterMs = 0,
    this.queryFallbackTier = -1,
  });

  final CompiledStreamRule rule;
  final String keyword;
  final int workIndex;
  final StreamRuleSearchItem selectedItem;
  final List<StreamRuleChapterRoad> chapterRoads;
  final StreamRuleChapterSelection chapterSelection;
  final SourceItemRef sourceRef;
  final List<StreamRuleChapterSelection> fallbackChapterSelections;
  final bool preloadedHit;
  final int chapterMs;
  final int queryFallbackTier;
}

final class _SelectedWorkMatch {
  const _SelectedWorkMatch({required this.keyword, required this.index, required this.item, required this.confirmedSeasonNumber});

  final String keyword;
  final int index;
  final StreamRuleSearchItem item;
  final int? confirmedSeasonNumber;
}

final class StreamEpisodeProbeOutcome {
  const StreamEpisodeProbeOutcome._(this.probe, this.match, [this.captureFailure]);

  const StreamEpisodeProbeOutcome.failure(StreamProbeResult result, {StreamRulePageCaptureResult? captureFailure})
      : this._(result, null, captureFailure);
  const StreamEpisodeProbeOutcome.matched(StreamEpisodeProbeMatch match) : this._(const StreamProbeResult.matched(), match);

  final StreamProbeResult probe;
  final StreamEpisodeProbeMatch? match;
  final StreamRulePageCaptureResult? captureFailure;
}

Set<String> _ruleApprovedHosts(CompiledStreamRule rule) {
  final hosts = <String>{};
  final baseUri = rule.baseUri;
  if (baseUri != null) {
    final host = baseUri.host.toLowerCase();
    if (_isValidHost(host)) hosts.add(host);
  }
  // Follow-up API hosts are playback-only, never directory authorities.
  for (final stage in rule.stages.byKind.values) {
    final templateHost = _literalTemplateHost(stage.urlTemplate);
    if (templateHost != null) hosts.add(templateHost);
    final itemHost = _literalTemplateHost(stage.itemUrlTemplate);
    if (itemHost != null) hosts.add(itemHost);
  }
  return Set<String>.unmodifiable(hosts);
}

String? _literalTemplateHost(String? template) {
  if (template == null) return null;
  final trimmed = template.trim();
  if (trimmed.isEmpty) return null;
  final match = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)').firstMatch(trimmed);
  if (match == null) return null;
  final scheme = match.group(1)!.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  final authority = match.group(2)!;
  if (authority.contains('{') ||
      authority.contains('}') ||
      authority.contains('@') ||
      authority.contains('\\') ||
      authority.contains('%')) {
    return null;
  }
  final uri = Uri.tryParse('$scheme://$authority');
  if (uri == null || uri.host.isEmpty) return null;
  final host = uri.host.toLowerCase();
  if (!_isValidHost(host)) return null;
  return host;
}

bool _isValidHost(String host) {
  if (host.isEmpty ||
      host.length > 253 ||
      host.endsWith('.') ||
      host.contains(':') ||
      host.contains('/') ||
      host.contains('@') ||
      host.contains(' ')) {
    return false;
  }
  final labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  return host.split('.').every(labelPattern.hasMatch);
}

/// Bind a rule-only series to a stable work, without persisting signed URLs.
String streamRuleWorkId(CompiledStreamRule rule, StreamRuleSearchItem item, int? season) {
  final stable = _workDiscriminator(item);
  final seed = [
    rule.document.id,
    rule.document.version,
    stable,
    item.name.trim(),
    season,
    RegExp(r'\b(?:19|20)\d{2}\b').firstMatch(item.name)?[0],
  ];
  return 'stream:v1:${streamIdentityDigest(seed.join('\u0000'))}';
}

// Opaque, ambiguous results are scoped to their selection. Never persist a
// credential or infer equality from a generic endpoint and a display title.
final _unidentified = Expando<String>();

String _stableItemField(String? raw) {
  final value = raw?.trim() ?? '';
  if (value.isEmpty || value.contains('@')) return '';
  if (!value.contains('?') && !value.contains('#')) return value;
  final uri = Uri.tryParse(value);
  return uri == null ? '' : _stablePath(uri);
}

String _workDiscriminator(StreamRuleSearchItem item) {
  const idKeys = {'id','vid','vod_id','vodid','mid','sid','aid','workid','work_id',
    'subject_id','series_id','item_id','itemid','anime_id','book_id','slug','code'};
  String? identifier(String? raw) {
    final text = raw?.trim() ?? '';
    return RegExp(r'^[a-zA-Z0-9_.:-]{1,128}$').hasMatch(text) ? text : null;
  }
  String? stableUrl(Uri? uri) {
    if (uri == null || uri.userInfo.isNotEmpty) return null;
    final ids = <String>[];
    for (final e in uri.queryParametersAll.entries) {
      final key = e.key.toLowerCase();
      if (!idKeys.contains(key) || e.value.length != 1) continue;
      final value = identifier(e.value.single);
      if (value != null) ids.add('$key=$value');
    }
    ids.sort();
    final path = uri.path.trim();
    if (ids.isEmpty) {
      if (uri.hasQuery) {
        // A numbered resource path remains stable across signature rotation.
        // Unknown parameters can instead select a different work.
        const transient = {'token', 'sign', 'signature', 'expires'};
        if (!RegExp(r'/[0-9]+/?$').hasMatch(path) ||
            uri.queryParametersAll.keys.any((k) => !transient.contains(k.toLowerCase()))) {
          return null;
        }
      }
      if (const {'', '/', '/detail', '/detail/', '/index', '/index.php'}.contains(path)) return null;
      return path;
    }
    return jsonEncode([uri.host, path, ids]);
  }

  final primary = identifier(item.id);
  if (primary != null) return primary;
  final reference = stableUrl(Uri.tryParse(item.id ?? ''));
  final source = identifier(item.source) ?? stableUrl(Uri.tryParse(item.source ?? ''));
  final url = stableUrl(item.url) ?? reference;
  if (source != null && source != url) return jsonEncode([source, url]);
  if (url != null) return url;
  return _unidentified[item] ??= 'selection:${Random.secure().nextInt(1 << 32)}:${Random.secure().nextInt(1 << 32)}';
}

String _stableWorkIdentity(StreamRuleSearchItem item) {
  final stable = _workDiscriminator(item);
  return [
    _stableItemField(item.id),
    _stableItemField(item.source),
    _stablePath(item.url),
    if (stable != item.id && stable != item.source && stable != _stablePath(item.url)) stable,
    item.name.trim(),
  ].where((part) => part.isNotEmpty).join('|');
}

String _stableRoadIdentity(StreamRuleChapterRoad road, int roadIndex) {
  final name = road.name.trim();
  return <String>[name.isNotEmpty ? name : 'road:$roadIndex', '${road.number}'].join('|');
}

String _stableChapterIdentity(StreamRuleChapter chapter, int chapterIndex) {
  final id = (chapter.id ?? '').trim();
  final name = chapter.name.trim();
  final path = _stablePathFromRaw(chapter.rawUrl);
  final resolvedPath = _stablePath(chapter.url);
  final parts = <String>[if (id.isNotEmpty) id, if (name.isNotEmpty) name, if (path.isNotEmpty) path else resolvedPath];
  if (parts.isEmpty) parts.add('chapter:$chapterIndex');
  return parts.join('|');
}

String _stablePath(Uri? uri) {
  if (uri == null) return '';
  return uri.path.trim();
}

String _stablePathFromRaw(String? raw) {
  if (raw == null) return '';
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return '';
  return parsed.path.trim();
}

String streamIdentityDigest(String value) => sha256.convert(utf8.encode(value)).toString().substring(0, 24);

int? _confirmedSearchSeason(StreamSearchMatch match, StreamEpisodeQuery work) {
  final expectedSeason = work.inferredSeason ?? 1;
  final parsed = match.parsedSeasonNumber;
  if (parsed != null) return parsed == expectedSeason ? parsed : null;
  return expectedSeason == 1 ? 1 : null;
}

({int? season, bool conflict}) _confirmedLockedWorkSeason(StreamRuleSearchItem item, StreamEpisodeQuery work) {
  final expected = work.inferredSeason;
  final seasons = extractExplicitStreamSeasonNumbers(item.name);
  final parts = workParts(item.name);
  final candidate = streamSearchCandidate(item);
  final conflict =
      remakeConflict(work.remake, [candidate.title, ...candidate.alternateTitles], candidate.subtitle) ||
      seasons.length > 1 ||
      (expected != null && seasons.any((n) => n != expected)) ||
      parts.length > 1 ||
      (work.inferredPart != null && parts.any((n) => n != work.inferredPart));
  return (season: expected ?? seasons.firstOrNull, conflict: conflict);
}

StreamProbeResult _probeFetchFailure(StreamFetchStatus status) {
  if (status == StreamFetchStatus.timeout) {
    return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
  }
  if (status == StreamFetchStatus.httpError) {
    return StreamProbeResult.business(StreamOpenBusinessFailure.unavailable);
  }
  return const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport);
}

StreamOpenBusinessFailure _classifySearchFailure(StreamSearchMatchResult result) {
  if (result.ambiguousIndexes.isNotEmpty) return StreamOpenBusinessFailure.selectionRequired;
  if (result.matches.any(
    (match) =>
        match.reason == StreamMatchReason.seasonMismatch ||
        match.reason == StreamMatchReason.seasonUnconfirmed ||
        match.reason == StreamMatchReason.seasonConflict,
  )) {
    return StreamOpenBusinessFailure.wrongSeason;
  }
  if (result.matches.any((match) => match.reason == StreamMatchReason.queryInvalid)) {
    return StreamOpenBusinessFailure.rejected;
  }
  return StreamOpenBusinessFailure.wrongWork;
}

StreamOpenBusinessFailure _classifyChapterFailure(List<StreamRoadMatchResult> roads) {
  if (roads.any(
    (road) =>
        road.tier == StreamMatchTier.ambiguousConfirm &&
        (road.numberingConflict ||
            road.allowedChapterIndexes.length > 1 ||
            road.matches.any(
              (m) => m.reason == StreamMatchReason.seasonUnconfirmed || m.reason == StreamMatchReason.episodeNumberConflict,
            )),
  )) {
    return StreamOpenBusinessFailure.selectionRequired;
  }
  final reasons = <StreamMatchReason>[
    for (final road in roads)
      for (final match in road.matches) match.reason,
  ];
  if (reasons.any(
    (reason) =>
        reason == StreamMatchReason.seasonMismatch ||
        reason == StreamMatchReason.seasonUnconfirmed ||
        reason == StreamMatchReason.seasonConflict,
  )) {
    return StreamOpenBusinessFailure.wrongSeason;
  }
  if (reasons.contains(StreamMatchReason.queryInvalid)) {
    return StreamOpenBusinessFailure.rejected;
  }
  return StreamOpenBusinessFailure.wrongEpisode;
}

extension _DirectoryDiscovery on StreamEpisodeProbe {
  Future<StreamEpisodeProbeOutcome> _discover(StreamProbeSource binding, StreamRequestCancellation cancellation) async {
    final rule = binding.rule;
    if (!rule.compatible ||
        (!rule.playReady && !rule.requiresWebview) ||
        !rule.stages.containsKey(StreamRuleStageKind.search) ||
        !rule.stages.containsKey(StreamRuleStageKind.chapter) ||
        binding.approvedHosts.isEmpty) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
    }
    final lockedKeyword = request.manualWorkKeyword == null ? null : StreamSearchQueryPlanner.sanitize(request.manualWorkKeyword!);
    final lockedWorkIndex = request.manualWorkIndex;
    final hasLockedWork =
        lockedKeyword != null &&
        lockedKeyword.isNotEmpty &&
        lockedWorkIndex != null &&
        lockedWorkIndex >= 0 &&
        rule.document.id == (request.manualRuleId ?? request.confirmedRuleId);
    final timeout = request.httpRequestTimeout ?? request.budgetConfig.queryTimeout;
    final seen = <String>{};
    final lockedItem = hasLockedWork ? request.manualWorkItem : null;
    final preload = lockedItem != null && (lockedItem.url != null || (lockedItem.source ?? '').trim().isNotEmpty);
    if (!preload) binding.search.start();
    final aliases = hasLockedWork
        ? [lockedKeyword]
        : request.work.primaryTitle == null
        ? StreamSearchQueryPlanner.fromAliases(request.work.aliases, rememberedQueries: request.queriesFor(rule))
        : StreamSearchQueryPlanner.plan(
            title: request.work.primaryTitle!,
            aliases: request.work.aliases,
            rememberedQueries: request.queriesFor(rule),
          );
    if (aliases.isEmpty) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
    }
    var webViewCapturesUsed = 0;
    var best = const StreamEpisodeProbeOutcome.failure(StreamProbeResult.wrongWork());
    int priority(StreamProbeResult result) {
      if (result.shardFailure != null) return 6;
      return switch (result.businessFailure) {
        StreamOpenBusinessFailure.selectionRequired => 5,
        StreamOpenBusinessFailure.unavailable || StreamOpenBusinessFailure.rejected => 4,
        StreamOpenBusinessFailure.wrongEpisode => 3,
        StreamOpenBusinessFailure.wrongSeason => 2,
        _ => 1,
      };
    }

    void remember(StreamProbeResult result) {
      if (priority(result) > priority(best.probe)) {
        best = StreamEpisodeProbeOutcome.failure(result, captureFailure: binding.captureFailure);
      }
    }

    final search = rule.stages[StreamRuleStageKind.search]!;
    final paged =
        !hasLockedWork &&
        RegExp(r'@page\b|\{\s*page\s*\}').hasMatch([search.urlTemplate, search.queryTemplate, search.bodyTemplate].join(' '));
    for (final (i, alias) in aliases.take(StreamSourceProbePool.defaultMaxKeywords).indexed) {
      for (var page = 1; page <= (paged && i == 0 ? 2 : 1); page++) {
        if (cancellation.isCancelled || seen.length >= 3) break;
        binding.captureFailure = null;
        List<StreamRuleSearchItem> items;
        if (preload) {
          items = [lockedItem];
        } else {
          try {
            items = await _search(
              binding,
              cancellation,
              alias,
              page,
              timeout,
              webViewCapturesUsed == 0,
              () => webViewCapturesUsed++,
            );
          } on StreamProbeResult catch (failure) {
            return StreamEpisodeProbeOutcome.failure(failure, captureFailure: binding.captureFailure);
          } on StreamRuleFormatException {
            return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
          }
        }
        var qualified = hasLockedWork;
        final choices = <_SelectedWorkMatch>[];
        if (hasLockedWork) {
          if (request.manualRuleId == null && request.work.remake == null) {
            return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.business(StreamOpenBusinessFailure.selectionRequired));
          }
          if (!preload && lockedWorkIndex >= items.length) break;
          final item = items[preload ? 0 : lockedWorkIndex];
          final season = _confirmedLockedWorkSeason(item, request.work);
          if (season.conflict) return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.wrongSeason());
          choices.add(
            _SelectedWorkMatch(keyword: alias, index: lockedWorkIndex, item: item, confirmedSeasonNumber: season.season),
          );
        } else {
          final result = matchStreamSearchResults(
            work: request.work,
            candidates: items.map(streamSearchCandidate).toList(growable: false),
          );
          qualified = result.allowedIndexes.isNotEmpty;
          final unconfirmed =
              result.matches
                  .where(
                    (e) =>
                        (e.reason == StreamMatchReason.seasonUnconfirmed || e.reason == StreamMatchReason.segmentUnconfirmed) &&
                        e.strength >= 200,
                  )
                  .toList()
                ..sort((a, b) => b.strength.compareTo(a.strength));
          for (final index in [...result.rankedAllowedIndexes, ...unconfirmed.map((e) => e.index)]) {
            choices.add(
              _SelectedWorkMatch(
                keyword: alias,
                index: index,
                item: items[index],
                confirmedSeasonNumber: _confirmedSearchSeason(result.matches[index], request.work),
              ),
            );
          }
          if (!qualified) remember(StreamProbeResult.business(_classifySearchFailure(result)));
        }
        for (final choice in choices) {
          if (cancellation.isCancelled || seen.length >= 3) break;
          if (!seen.add([choice.item.id, choice.item.source, choice.item.url, choice.item.name].join('|'))) continue;
          binding.search.stop();
          binding.queryTier = aliases is StreamSearchQueryPlan ? aliases.steps[i].tier : -1;
          binding.chapter.start();
          binding.captureFailure = null;
          final StreamEpisodeProbeOutcome found;
          try {
            found = await _chapters(binding, cancellation, choice, preload, timeout);
          } finally {
            binding.chapter.stop();
          }
          if (found.match == null && !preload) binding.search.start();
          if (found.match != null) return found;
          remember(found.probe);
        }
        if (qualified) return best;
      }
    }
    return best;
  }

  Future<List<StreamRuleSearchItem>> _search(
    StreamProbeSource binding,
    StreamRequestCancellation cancellation,
    String alias,
    int page,
    Duration timeout,
    bool allowCapture,
    void Function() capturedPage,
  ) async {
    const adapter = StreamRuleAdapter();
    final rule = binding.rule;
    final searchRequest = adapter.buildSearchRequest(rule, keyword: alias, page: page);
    final searchStage = await _fetchForProbeStage(
      binding,
      searchRequest,
      cancellation,
      timeout,
      rule.stages[StreamRuleStageKind.search]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      allowWebViewCapture: allowCapture,
      searchKey: (alias, page),
    );
    if (searchStage.usedWebView) capturedPage();
    final searchOutcome = searchStage.result;
    if (!searchOutcome.ok || searchOutcome.response == null) {
      throw _probeFetchFailure(searchOutcome.status);
    }
    final searchResponse = searchOutcome.response!;
    if (searchResponse.statusCode < 200 || searchResponse.statusCode >= 300) {
      throw const StreamProbeResult.business(StreamOpenBusinessFailure.unavailable);
    }
    var items = <StreamRuleSearchItem>[];
    try {
      items = adapter.parseSearchResponse(rule, searchResponse);
    } on StreamRuleFormatException catch (error) {
      throw StreamProbeResult.business(
        error.code == 'challenge_detected' ? StreamOpenBusinessFailure.unavailable : StreamOpenBusinessFailure.rejected,
      );
    }
    if (items.isEmpty && rule.requiresWebview && !searchStage.usedWebView && allowCapture) {
      capturedPage();
      final captured = await _captureForProbeStage(
        binding,
        searchRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.search]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      );
      final capturedResponse = captured.response;
      if (captured.ok && capturedResponse != null && capturedResponse.statusCode >= 200 && capturedResponse.statusCode < 300) {
        try {
          final reparsed = adapter.parseSearchResponse(rule, capturedResponse);
          if (reparsed.isNotEmpty) items = reparsed;
        } catch (_) {}
      }
    }
    if (searchStage.tlsRetry && items.isNotEmpty && !cancellation.isCancelled) binding.tls.confirmBrowser(searchRequest.uri);
    return items;
  }

  Future<StreamEpisodeProbeOutcome> _chapters(
    StreamProbeSource binding,
    StreamRequestCancellation cancellation,
    _SelectedWorkMatch workMatch,
    bool preloadedHit,
    Duration timeout,
  ) async {
    final rule = binding.rule;
    const adapter = StreamRuleAdapter();
    final selected = workMatch.item;
    final owner = request.episode.resolvedSeriesId;
    if (owner.startsWith('stream:v1:') &&
        owner != streamRuleWorkId(rule, selected, request.work.seasonNumber)) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.wrongWork());
    }
    final StreamRuleTransportRequest chapterRequest;
    try {
      chapterRequest = adapter.buildChapterRequest(
        rule,
        source: selected.source,
        detailUrl: selected.url,
        keyword: workMatch.keyword,
      );
    } on StreamRuleFormatException {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
    } catch (_) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
    }
    final chapterStage = await _fetchForProbeStage(
      binding,
      chapterRequest,
      cancellation,
      timeout,
      rule.stages[StreamRuleStageKind.chapter]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      allowWebViewCapture: true,
    );
    final chapterOutcome = chapterStage.result;
    if (!chapterOutcome.ok || chapterOutcome.response == null) {
      return StreamEpisodeProbeOutcome.failure(_probeFetchFailure(chapterOutcome.status));
    }
    final chapterResponse = chapterOutcome.response!;
    if (chapterResponse.statusCode < 200 || chapterResponse.statusCode >= 300) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.unavailable));
    }
    var roads = <StreamRuleChapterRoad>[];
    try {
      roads = adapter.parseChapterRoadsResponse(rule, chapterResponse);
    } on StreamRuleFormatException catch (error) {
      return StreamEpisodeProbeOutcome.failure(
        error.code == 'challenge_detected'
            ? StreamProbeResult.business(StreamOpenBusinessFailure.unavailable)
            : const StreamProbeResult.business(StreamOpenBusinessFailure.rejected),
      );
    } catch (_) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
    }
    if (roads.isEmpty && rule.requiresWebview && !chapterStage.usedWebView) {
      final captured = await _captureForProbeStage(
        binding,
        chapterRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.chapter]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      );
      final capturedResponse = captured.response;
      if (captured.ok && capturedResponse != null && capturedResponse.statusCode >= 200 && capturedResponse.statusCode < 300) {
        try {
          final reparsed = adapter.parseChapterRoadsResponse(rule, capturedResponse);
          if (reparsed.isNotEmpty) roads = reparsed;
        } catch (_) {}
      }
    }
    if (roads.isEmpty) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode));
    }
    if (chapterStage.tlsRetry && !cancellation.isCancelled) binding.tls.confirmBrowser(chapterRequest.uri);
    roads = StreamRuleAdapter.indexedRoads(roads);
    final chapterRoads = <StreamChapterRoad>[
      for (var i = 0; i < roads.length; i++)
        StreamChapterRoad(
          roadIndex: roads[i].index,
          roadNumber: roads[i].number,
          roadName: roads[i].name,
          chapterNames: <String>[for (final episode in roads[i].episodes) episode.name],
          chapterTargets: [
            for (final chapter in roads[i].episodes)
              chapter.url?.toString() ?? ((chapter.rawUrl ?? '').isNotEmpty ? chapter.rawUrl : null),
          ],
        ),
    ];
    if (!cancellation.isCancelled) request.onRoads?.call(rule.document.id, List.unmodifiable(roads));
    final roadMatches = matchStreamChapterRoads(
      work: request.work,
      roads: chapterRoads,
      confirmedSeasonNumber: workMatch.confirmedSeasonNumber,
      confirmedPartNumber: workParts(workMatch.item.name).firstOrNull,
      confirmedRemake: request.manualRuleId == rule.document.id
          ? candidateRemake(workMatch.item.name, streamSearchCandidate(workMatch.item).subtitle) : null,
    );
    final qualifying = <({int roadIndex, int episodeIndex})>[];
    for (final result in roadMatches) {
      if (result.tier == StreamMatchTier.exactAllowed) {
        final episodeIndex = result.uniqueAllowedChapterIndex;
        if (episodeIndex != null) {
          qualifying.add((roadIndex: result.roadIndex, episodeIndex: episodeIndex));
        }
      }
    }
    ({int roadIndex, int episodeIndex})? selectedChapter;
    qualifying.sort((a, b) {
      int score(({int roadIndex, int episodeIndex}) e) => roadMatches[e.roadIndex].matches[e.episodeIndex].strength;
      final order = score(b).compareTo(score(a));
      return order == 0 ? a.roadIndex.compareTo(b.roadIndex) : order;
    });
    final manualIndex = request.manualRoadIndex;
    final manualName = request.manualRoadName?.trim();
    if (manualIndex != null) {
      final index = qualifying.indexWhere((entry) => entry.roadIndex == manualIndex);
      if (index < 0) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
      }
      selectedChapter = qualifying[index];
    } else if (manualName != null && manualName.isNotEmpty) {
      final wanted = manualName.toLowerCase();
      final names = <int>[];
      for (var i = 0; i < roads.length; i++) {
        if (roads[i].name.trim().toLowerCase() == wanted) names.add(i);
      }
      if (names.length != 1) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode));
      }
      final index = qualifying.indexWhere((entry) => entry.roadIndex == names.single);
      if (index < 0) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
      }
      selectedChapter = qualifying[index];
    } else if (qualifying.isNotEmpty) {
      selectedChapter = qualifying.first;
    }
    if (selectedChapter == null) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
    }
    final isManualRoad = manualIndex != null || (manualName != null && manualName.isNotEmpty);
    final fallbackChapterSelections = isManualRoad
        ? const <StreamRuleChapterSelection>[]
        : qualifying
              .skip(1)
              .take(2)
              .map((entry) => StreamRuleChapterSelection(roadIndex: entry.roadIndex, episodeIndex: entry.episodeIndex))
              .toList(growable: false);
    final selectedRoad = roads[selectedChapter.roadIndex];
    final selectedEpisode = selectedRoad.episodes[selectedChapter.episodeIndex];
    final sourceRef = _buildSourceRef(
      rule: rule,
      selected: selected,
      road: selectedRoad,
      roadIndex: selectedChapter.roadIndex,
      chapter: selectedEpisode,
      chapterIndex: selectedChapter.episodeIndex,
    );
    return StreamEpisodeProbeOutcome.matched(
      StreamEpisodeProbeMatch(
        rule: rule,
        keyword: workMatch.keyword,
        workIndex: workMatch.index,
        selectedItem: selected,
        chapterRoads: List<StreamRuleChapterRoad>.unmodifiable(roads),
        chapterSelection: StreamRuleChapterSelection(
          roadIndex: selectedChapter.roadIndex,
          episodeIndex: selectedChapter.episodeIndex,
        ),
        sourceRef: sourceRef,
        fallbackChapterSelections: fallbackChapterSelections,
        preloadedHit: preloadedHit,
        chapterMs: binding.chapter.elapsedMilliseconds,
        queryFallbackTier: binding.queryTier,
      ),
    );
  }
}
