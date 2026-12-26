import 'dart:async';
import 'dart:convert';

import 'package:vela_core/vela_core.dart';

import '../../media/remote/auth/stream_media_lease.dart';
import '../../media/remote/auth/stream_range_lease.dart';
import '../../media/stream_catalog_cache.dart';
import '../../quality/network_settings.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../../media/stream_rules/resolution/tls_fallback.dart';
import '../../media/stream_rules/resolution/webview_bridge.dart' show WebViewChallengePolicy;
import '../../media/stream_source_health_store.dart';
import '../../media/webview_media_sniffer.dart';
import '../stream_discovery/play_models.dart';
import '../stream_next_episode_prefetcher.dart';
import '../stream_open_budget.dart';
import 'play_models.dart';

final class StreamProbeCoordinator {
  StreamProbeCoordinator(this.request);

  final StreamPlayRequest request;
  late final catalog = request.catalogCache ?? catalogFor(request);
  late final workKey = catalogWorkKey(request);
  final Stopwatch _totalWatch = Stopwatch()..start();
  int get elapsedMs => (_totalWatch.elapsed + request.elapsedBeforeOpen).inMilliseconds;
  final List<RuleCandidate> order = <RuleCandidate>[];
  final Map<SourceItemKey, StreamEpisodeProbeMatch> matches = <SourceItemKey, StreamEpisodeProbeMatch>{};
  final Set<SourceItemKey> _cancelledKeys = <SourceItemKey>{};

  SourceItemRef? finalSourceFor(SourceItemKey initialKey) => matches[initialKey]?.sourceRef;

  late final health = request.healthStore ?? _healthFor(request);

  void announce(RuleCandidate b, String stage) {
    if (b.cancel.isCancelled) return;
    // A queued background probe must not overwrite the active native owner.
    if (!b.nativeTime.isRunning && stage != '代理租约' && stage != '准备播放' && order.any((other) => other.nativeTime.isRunning)) {
      return;
    }
    final doc = b.rule.document;
    final label = doc.name.trim().isEmpty ? doc.id : doc.name;
    request.onSourceAttempt?.call('$label · $stage', order.indexOf(b) + 1, order.length);
  }

  StreamEpisodeProbe probeFor(RuleCandidate b) {
    final inner = request.webViewSniffer;
    return StreamEpisodeProbe(request, inner == null ? null : _ExclusiveSniffer(inner, this, b));
  }

  void cancel(RuleCandidate b) {
    if (b.cancel.isCancelled) return;
    b.cancel.cancel();
    if (!b.admitted.isCompleted) b.admitted.complete();
    if (b.watch.isRunning) {
      report(b, false, 'cancelled');
      notifyCancelled(b);
    }
  }

  void report(RuleCandidate b, bool success, [String? error]) {
    if (!b.watch.isRunning) return;
    b.watch.stop();
    final frame = success ? b.frameAtMs : null;
    final end = frame ?? elapsedMs;
    final directory = b.catalogSource;

    final id = b.rule.document.id;
    // A superseded request is not a failed source.
    if (error != 'cancelled' &&
        !(error == 'noMedia' && b.rule.requiresWebview) &&
        error != 'browser_unavailable' &&
        error != kWebViewRuntimeMissingErrorCode) {
      final failure = switch (error) {
        'wrongWork' || 'wrongSeason' || 'wrongEpisode' || 'selectionRequired' => StreamSourceFailure.catalogMiss,
        'noMedia' || 'webview_no_media' || 'rejected' || 'parseFailed' || 'invalidRule' => StreamSourceFailure.rule,
        'open_failed' => StreamSourceFailure.playback,
        _ => StreamSourceFailure.network,
      };
      health
        ..registerRuleName(id, b.rule.document.name)
        ..record(id, succeeded: success, elapsedMs: b.watch.elapsedMilliseconds - b.queueTime.elapsedMilliseconds, failure: failure);
    }
    try {
      request.onStartupTiming?.call(
        StreamStartupTimingRecord(
          ruleId: RegExp(r'^rule_[a-f0-9]{16}$').hasMatch(id) ? id : 'rule_${streamIdentityDigest(id)}',
          searchMs: b.directories.fold(0, (n, d) => n + (d.fetchedSearch ? d.search.elapsedMilliseconds : 0)),
          firstFrameMs: frame == null ? -1 : frame - b.openedAtMs!,
          catalogCacheHit: b.catalogHit,
          queryFallbackTier: b.match?.queryFallbackTier ?? directory?.queryTier ?? -1,
          fastPathKind: b.fastPath,
          raceWinnerIndex: success ? request.originalRules.indexOf(b.rule) : -1,
          leaseHeaderCacheHit: b.headerCacheHit,
          preloadedHit: b.catalogHit || b.cached != null || (b.match?.preloadedHit ?? false),
          chapterMs: b.directories.fold(0, (n, d) => n + (d.fetchedChapter ? d.chapter.elapsedMilliseconds : 0)),
          sniffMs: b.sniff.elapsedMilliseconds,
          leaseMs: b.issue.elapsedMilliseconds,
          totalMs: end,
          succeeded: success,
          sniffCode: safeResolutionCode(b.sniffCode),
          failureCode: safeResolutionCode(error),
        ),
      );
    } catch (_) {}
  }

  void notifyCancelled(RuleCandidate binding) {
    if (!_cancelledKeys.add(binding.candidate.key)) return;
    final source = finalSourceFor(binding.candidate.key) ?? binding.candidate;
    request.onCancel?.call(source);
  }
}

final _codes = <String>{
  for (final status in StreamRuleResolutionStatus.values) status.name,
  for (final failure in StreamOpenBusinessFailure.values) failure.name,
  for (final failure in StreamOpenShardFailure.values) failure.name,
  for (final error in StreamMediaLeaseError.values) 'hls:${error.name}',
  for (final error in StreamRangeLeaseError.values) 'mp4:${error.name}',
  'cancelled',
  'open_failed',
  'resolve_error',
  'lease_error',
  'challenge_window_closed',
  'challenge_detected',
  'site_blocked',
  'webview_sniff_failed',
  'webview_timeout',
  'webview_iframe_failed',
  'navigation_failed',
  'webview_invalid_media_url',
  'invalid_page_url',
  'webview_page_failed',
  'webview_empty_page',
  'webview_no_media',
  'browser_unavailable', 'browser_headers_unsupported', 'tls_replay_denied', 'invalid_tls_page',
  'certificate_error',
  kWebViewRuntimeMissingErrorCode,
};

final _depthSuffix = RegExp(r':iframe:(?:[0-9]|1[0-6])$');
final _navigationCode = RegExp(
  r'^navigation_failed\((?:web_error=[0-9]{1,2}(?:,http=[0-9]{1,3})?|http=[0-9]{1,3})\)$',
);
final _playlistCode = RegExp(r'^hls:http:[1-5][0-9]{2}$');

String? safeResolutionCode(String? code) {
  if (code == null) return null;
  final suffix = _depthSuffix.firstMatch(code);
  final base = suffix == null ? code : code.substring(0, suffix.start);
  return _codes.contains(base) || _navigationCode.hasMatch(base) || _playlistCode.hasMatch(base)
      ? code : 'unknown';
}

// Dispatch by underlying browser, including separate Dart owners of a channel.
final class _BrowserPool {
  _BrowserPool(this.capacity);

  static final _hosts = Expando<_BrowserPool>();
  static final _channels = Expando<Map<String, _BrowserPool>>();

  static _BrowserPool forHost(StreamWebViewSniffer host) {
    final limit = host is ConcurrentWebViewSniffer ? host.maxConcurrentSessions.clamp(1, 2) : 1;
    if (host is MethodChannelWebViewSniffer) {
      final (messenger, name) = host.hostKey;
      return (_channels[messenger] ??= {})[name] ??= _BrowserPool(limit);
    }
    return _hosts[host] ??= _BrowserPool(limit);
  }

  final int capacity;
  int used = 0;
  final media = <Completer<void>>[], pages = <Completer<void>>[];

  Completer<void> acquire(bool sniff) {
    final ticket = Completer<void>();
    if (used < capacity) {
      used++;
      ticket.complete();
    } else {
      (sniff ? media : pages).add(ticket);
    }
    return ticket;
  }

  void release(Completer<void> ticket) {
    if (!ticket.isCompleted) {
      media.remove(ticket);
      pages.remove(ticket);
      return;
    }
    final queue = media.isNotEmpty ? media : pages;
    if (queue.isEmpty) {
      used--;
    } else {
      queue.removeAt(0).complete();
    }
  }
}

final class _BrowserCall {
  final stopped = Completer<void>();
  bool started = false;
  bool Function()? verify;
  Future<void>? closing;
  Future<void>? finished;
}

final class _ExclusiveSniffer extends StreamWebViewSniffer implements WebViewChallengePolicy {
  _ExclusiveSniffer(this.inner, this.owner, this.source);
  final StreamProbeCoordinator owner;
  final RuleCandidate source;
  final StreamWebViewSniffer inner;
  late final StreamWebViewSniffer host =
      Zone.current[MethodChannelWebViewSniffer] as MethodChannelWebViewSniffer? ?? inner;
  final _calls = <String, _BrowserCall>{};

  @override
  bool get fastStart => owner.order.length > 1;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired => inner.challengeRequired;
  @override
  Stream<String> get challengeWindowClosed => inner.challengeWindowClosed;
  @override
  Future<bool> showChallengeWindow(String id) => inner.showChallengeWindow(id);
  @override
  Future<void> hideChallengeWindow(String id) => inner.hideChallengeWindow(id);
  @override
  Future<void> cancelSession(String id) async {
    final call = _calls[id];
    if (call == null || call.stopped.isCompleted) return;
    call.stopped.complete();
    if (!call.started) return;
    final closing = call.closing = _cancelNative(id, call);
    await closing.timeout(const Duration(milliseconds: 400), onTimeout: () {});
  }

  Future<void> _cancelNative(String id, _BrowserCall call) async {
    final channel = host;
    if (channel is MethodChannelWebViewSniffer) {
      // The command acknowledgement is advisory. Only the original method
      // result proves native cleanup, even if the command reply is lost.
      final drain = channel.pendingDrain(id);
      unawaited(channel.cancelSession(id).catchError((Object _) {}));
      await drain;
      return;
    }
    try {
      await inner.cancelSession(id);
    } catch (_) {
      // A failed cancel is not an acknowledgement.
      await call.finished;
    }
  }

  @override
  late final bool allowInteractiveChallenge = owner.order.length == 1;

  @override
  bool beginVerification(String sessionId) {
    final call = _calls[sessionId];
    if (call == null || !call.started || call.stopped.isCompleted) return false;
    return call.verify?.call() ?? false;
  }

  @override
  void recordCaptureFailure(StreamRulePageCaptureResult failure) {
    // Directory discovery reduces these to HTTP/cancelled before returning.
    final control = source.resolution ?? source.directory;
    if (control == null || control.cancelled) return;
    source.sniffCode = safeResolutionCode(failure.diagnosticCode);
    if (failure.status == StreamRuleResolutionStatus.challengeDetected ||
        failure.diagnosticCode?.split(':').first == 'challenge_window_closed') {
      control.accessFailure = StreamOpenShardFailure.challengeRequired;
    } else if (failure.status == StreamRuleResolutionStatus.siteBlocked) {
      control.accessFailure ??= StreamOpenShardFailure.siteBlocked;
    }
  }

  // Queue only native operations. HTTP probes and static extraction remain
  // concurrent, and time spent waiting does not consume the native deadline.
  Future<T> _run<T>(String id, Future<T> Function(int, int, int, int?) start, T timeout, T challenge, {required bool media}) async {
    if (_calls.containsKey(id)) return timeout;
    final call = _calls[id] = _BrowserCall();
    final stopped = call.stopped;
    final pool = _BrowserPool.forHost(host);
    final ticket = pool.acquire(media);
    final detach = source.cancel.addListener(() => unawaited(cancelSession(id)));
    final control = source.resolution;
    final budget = (control ?? source.directory)!;
    Timer? timer;
    var verifying = false;
    try {
      control?.enterNativeResolution();
      if (!ticket.isCompleted) {
        owner.announce(source, '排队');
        final timing = source.sniff.isRunning;
        if (timing) source.sniff.stop();
        source.queueTime.start();
        await budget.waitForSlot(Future.any([ticket.future, stopped.future]));
        source.queueTime.stop();
        if (timing && !source.cancel.isCancelled) source.sniff.start();
      }
      if (source.cancel.isCancelled || stopped.isCompleted || budget.cancelled || !source.tls.current) return timeout;
      final remaining = budget.browserBudget(
        owner.request.webViewTimeout,
        competing: owner.order.any((other) => other != source && !other.cancel.isCancelled && other.watch.isRunning),
      );
      if (remaining <= Duration.zero || host is MethodChannelWebViewSniffer && remaining.inMilliseconds < 15) return timeout;
      source.nativeTime.start();
      owner.announce(source, media ? '嗅探' : '目录抓页');
      if (stopped.isCompleted) return timeout;
      // Keep the short active slice until a matching challenge arrives.
      final verification = owner.request.webViewTimeout;
      final activeMs = remaining.inMilliseconds.clamp(1, 600000);
      final verificationMs = allowInteractiveChallenge ? verification.inMilliseconds.clamp(1, 600000) : activeMs;
      // MethodChannel fixes its ceiling at admission and the host clamps
      // verification to it. Include the native timer's 1500 ms headroom.
      final channel = allowInteractiveChallenge && host is MethodChannelWebViewSniffer;
      final timeoutMs = channel ? (activeMs + verificationMs + 1500).clamp(1, 600000) : activeMs;
      var expired = false;
      void expire() {
        expired = true;
        unawaited(cancelSession(id));
      }
      // Cancel inside the stage budget. If both timers fire together the
      // channel synthesizes a depthless timeout before the STA can reply.
      final drainMs = host is MethodChannelWebViewSniffer ? (activeMs ~/ 10).clamp(1, 120) : 0;
      timer = Timer(remaining - Duration(milliseconds: drainMs), expire);
      call.verify = () {
        if (verifying || budget.cancelled) return false;
        verifying = true;
        timer?.cancel();
        if (!allowInteractiveChallenge || !source.claimVerification(owner.request.budgetConfig)) {
          expire();
          return false;
        }
        budget.pauseForVerification(true);
        timer = Timer(verification, expire);
        return true;
      };
      call.started = true;
      // Allow the STA result (including iframeDepth) to reach Dart before
      // the outer watchdog cancels admission. Verification keeps its ceiling.
      final nativeMs = activeMs - (activeMs ~/ 5).clamp(0, 250);
      final verificationWindow = verificationMs - (verificationMs ~/ 5).clamp(0, 250);
      final operation = start(timeoutMs, channel ? timeoutMs : verificationMs,
          nativeMs, channel ? verificationWindow : null);
      call.finished = operation.then<void>((_) {}, onError: (Object _) {});
      final result = await Future.any<T>([
        operation,
        stopped.future.then<T>((_) {
          if (expired && host is MethodChannelWebViewSniffer) {
            // Prefer the draining MethodResult, never a late media success.
            return operation.timeout(Duration(milliseconds: drainMs), onTimeout: () => timeout);
          }
          return verifying ? challenge : timeout;
        }),
      ]);
      final timedOut = result is WebViewPageResult && result.errorCode == 'timeout' ||
          result is WebViewSniffResult && result.errorCode == 'timeout';
      if (expired || verifying && !budget.cancelled && timedOut) {
        final code = verifying ? 'challenge_detected' : 'timeout';
        return switch (result) {
          WebViewPageResult(:final iframeDepth) =>
              WebViewPageResult.error(errorCode: code, iframeDepth: iframeDepth) as T,
          WebViewSniffResult(:final iframeDepth) =>
              WebViewSniffResult.error(errorCode: code, iframeDepth: iframeDepth) as T,
          _ => verifying ? challenge : timeout,
        };
      }
      return result;
    } finally {
      timer?.cancel();
      call.verify = null;
      source.nativeTime.stop();
      detach();
      if (verifying && allowInteractiveChallenge) budget.pauseForVerification(false);
      final channel = host;
      final drain = call.closing ??
          (channel is MethodChannelWebViewSniffer ? channel.pendingDrain(id) : null);
      void retire() {
        _calls.remove(id);
        pool.release(ticket);
        owner.request.onWebViewSessionEnded?.call(id);
      }

      // A timeout only ends the caller's wait. The ticket stays charged until
      // the real acknowledgement (native MethodResult for a channel) arrives.
      if (drain == null) {
        retire();
      } else {
        unawaited(drain.then((_) => retire()));
      }
    }
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest r) => _run(
    r.sessionId,
    (timeoutMs, verificationMs, nativeMs, verificationWindow) {
      final fast = r.fastStart;
      if (fast) source.fastPath = 'webViewFast';
      return inner.sniff(
        WebViewSniffRequest(
          sessionId: r.sessionId,
          url: r.url,
          headers: r.headers,
          excludedUrls: r.excludedUrls,
          useLegacyParser: r.useLegacyParser,
          adBlocker: r.adBlocker,
          fastStart: fast,
          interactiveChallengeAllowed: allowInteractiveChallenge && r.interactiveChallengeAllowed,
          activeTimeoutMs: nativeMs,
          verificationWindowMs: verificationWindow,
          timeoutMs: timeoutMs,
          verificationTimeoutMs: verificationMs,
        ),
      );
    },
    const WebViewSniffResult.error(errorCode: 'timeout'),
    const WebViewSniffResult.error(errorCode: 'challenge_detected'),
    media: true,
  );

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest r) => _run(
    r.sessionId,
    (timeoutMs, verificationMs, nativeMs, verificationWindow) => inner.capturePage(
      WebViewPageRequest(
        sessionId: r.sessionId,
        url: r.url,
        headers: r.headers,
        adBlocker: source.rule.adBlocker && r.adBlocker,
        interactiveChallengeAllowed: allowInteractiveChallenge && r.interactiveChallengeAllowed,
        activeTimeoutMs: nativeMs,
        verificationWindowMs: verificationWindow,
        timeoutMs: timeoutMs,
        verificationTimeoutMs: verificationMs,
      ),
    ),
    const WebViewPageResult.error(errorCode: 'timeout'),
    const WebViewPageResult.error(errorCode: 'challenge_detected'),
    media: false,
  );
}

// Custom clients and test transports cannot seed the desktop cache.
final _customCatalogs = Expando<StreamCatalogCache>();

StreamSourceHealthStore _healthFor(StreamEpisodeProbeInput input) =>
    input.httpClient == null && input.transport == null && input.resolveProxyForTesting == null &&
        !input.addressPolicy.isLoopbackTest
    ? StreamSourceHealthStore.desktop
    : StreamSourceHealthStore.shared;

StreamCatalogCache catalogFor(StreamEpisodeProbeInput input) {
  final owner = input.httpClient ?? input.transport ?? input.resolveProxyForTesting;
  if (owner == null) return StreamCatalogCache.shared;
  return _customCatalogs[owner] ??= StreamCatalogCache();
}

String catalogWorkKey(StreamEpisodeProbeInput input) {
  final p = input.addressPolicy;
  return streamIdentityDigest(
    jsonEncode([
      input.episode.resolvedSeriesId,
      input.work.seasonNumber,
      VelaNetworkSettingsStore.instance.revision,
      p.isLoopbackTest,
      p.allowsInsecureHttp,
      p.allowTunFakeIp,
      p.useSystemProxy,
      p.useRepositoryProxy,
    ]),
  );
}

String catalogRuleRevision(CompiledStreamRule rule) => streamIdentityDigest(jsonEncode(rule.document.toJson()));

Future<StreamEpisodeProbeOutcome> discoverCatalog(
  StreamEpisodeProbe probe,
  CompiledStreamRule rule,
  StreamRequestCancellation cancel,
  StreamCatalogCache cache, {
  StreamOpenTaskControl? control,
  void Function(bool)? onHit,
  void Function(StreamProbeSource)? onSource,
  bool refresh = true,
  StreamTlsFallbackState? tls,
}) async {
  final input = probe.request;
  late final StreamProbeSource directory;
  var activeFetches = 0;
  var finished = false;
  void closeIfIdle() {
    if (finished && activeFetches == 0) directory.session.closeOwnedOnce();
  }

  final client = StreamCatalogClient(cache, catalogWorkKey(input) + catalogRuleRevision(rule), streamIdentityDigest, (
    request,
    token,
  ) async {
    if (control?.reserveDirectoryRequest(request.stage == StreamRuleStageKind.search) == false) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    // Keep the existing rule-scoped connection pool, DNS and rate limits.
    // If foreground adopted a warm request, its flight outlives the view.
    activeFetches++;
    try {
      final inner = input.httpClient ?? StreamTransportRuleHttpClient(directory.session.transport);
      return await inner.send(request, cancellation: token);
    } finally {
      activeFetches--;
      closeIfIdle();
    }
  }, generation: control, onWait: (stage) {
    if (stage == StreamRuleStageKind.search) {
      directory.fetchedSearch = true;
    } else {
      directory.fetchedChapter = true;
    }
  });
  directory = StreamProbeSource(
    StreamEpisodeProbeInput(
      rules: [rule],
      work: input.work,
      episode: input.episode,
      httpClient: client,
      addressPolicy: input.addressPolicy,
      transport: input.transport,
      resolveProxyForTesting: input.resolveProxyForTesting,
    ),
    rule, tls: tls,
  )..captureControl = control;
  try {
    onSource?.call(directory);
    final result = await probe.runProbe(directory, cancel);
    directory.search.stop();
    directory.chapter.stop();
    final match = result.match;
    if (match != null && !cancel.isCancelled && control?.cancelled != true) {
      final selection = match.chapterSelection;
      client.confirm(rule, match.selectedItem, selection,
          match.chapterRoads[selection.roadIndex].episodes[selection.episodeIndex]);
    }
    // A still-airing series can gain an episode within the TTL. Revalidate
    // once via the full matcher instead of trusting a stale negative.
    if (refresh && result.match == null && client.reused.isNotEmpty && !cancel.isCancelled && control?.cancelled != true) {
      cache.evict(client.reused);
      return await discoverCatalog(
        probe,
        rule,
        cancel,
        cache,
        control: control,
        onHit: onHit,
        onSource: onSource,
        refresh: false, tls: tls,
      );
    }
    onHit?.call(result.match != null && client.hit);
    return result;
  } finally {
    finished = true;
    closeIfIdle();
  }
}

String catalogRulesRevision(Iterable<CompiledStreamRule> rules) =>
    streamIdentityDigest(jsonEncode(rules.map(catalogRuleRevision).toList()));

List<CompiledStreamRule> prioritizeCatalog(StreamEpisodeProbeInput input, StreamCatalogCache cache,
    StreamSourceHealthStore health, {CompiledStreamRule? prepared, String? preferred}) {
  // Prefer an API for ties, without moving dead APIs ahead of healthy rules.
  final available = input is StreamPlayRequest ? input.originalRules : input.rules;
  final rules = health.rank(
    [...available.where((r) => r.preferHttpApi), ...available.where((r) => !r.preferHttpApi)],
    (r) => r.document.id,
  );
  void promote(CompiledStreamRule? rule) {
    if (rule != null && rules.remove(rule)) rules.insert(0, rule);
  }
  promote(prepared);
  final last = cache.winner(catalogWorkKey(input));
  if (last != null && health.read(last.ruleId).cooldownUntil == null) {
    promote(rules.where((r) => r.document.id == last.ruleId && catalogRuleRevision(r) == last.revision).firstOrNull);
  }
  promote(rules.where((r) => r.document.id == preferred).firstOrNull);
  return rules;
}

/// Only the directory probe runs here. It has no browser or media resolver.
final class StreamCatalogPreheat {
  // Include the debounce window, before the directory input exists.
  static final _pending = <String, StreamCatalogPreheat>{};
  static void cancelWork(String? workId) => _pending[workId]?.cancel();

  String? _workId;
  void _detach() {
    if (identical(_pending[_workId], this)) _pending.remove(_workId);
    _workId = null;
  }

  Timer? _timer;
  StreamRequestCancellation? _active;

  void cancel() {
    _detach();
    _timer?.cancel();
    _active?.cancel();
    _active = null;
  }

  void schedule(
    Future<StreamEpisodeProbeInput?> Function() read, {
    String? workId,
    StreamSourceHealthStore? health,
    String? preferredRule,
    Duration debounce = const Duration(milliseconds: 150),
    StreamCatalogCache? cache,
  }) {
    cancel();
    if (workId != null) {
      cancelWork(workId);
      _pending[workId] = this;
      _workId = workId;
    }
    final token = _active = StreamRequestCancellation();
    _timer = Timer(debounce, () async {
      try {
        final input = await read();
        if (input == null || token.isCancelled) return;
        final history = health ?? _healthFor(input);
        if (history.needsLoad) await history.load();
        if (token.isCancelled) return;
        final catalog = cache ?? catalogFor(input);
        catalog.syncRules(catalogRulesRevision(input.rules));
        final ranked = prioritizeCatalog(input, catalog, history, preferred: preferredRule);
        await Future.wait([
          for (final rule in ranked.where((r) => !r.requiresWebview).take(4))
            discoverCatalog(StreamEpisodeProbe(input, null), rule, token, catalog),
        ]);
      } catch (_) {
        // Background failures never change visible playback state.
      } finally {
        if (identical(_active, token)) _detach();
      }
    });
  }
}
