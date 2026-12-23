// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_transport.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_catalog_cache.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import '../media/stream_source_collection/validation.dart';
import '../quality/network_settings.dart';
import 'multi_source_playback_coordinator.dart';
import 'stream_open_budget.dart';
import 'stream_partition_binding.dart';
import 'stream_play_request.dart';
import 'stream_play/probe_coordinator.dart' show StreamCatalogPreheat, catalogRuleRevision, catalogRulesRevision;
import 'stream_next_episode_prefetcher.dart' show StreamPlayChapter;

export 'stream_next_episode_prefetcher.dart'
    show
        StreamPlayChapter,
        stripStreamSeasonBaseAlias,
        expandStreamSearchAliases,
        encodeStreamRuleSourceId,
        decodeStreamRuleSourceId,
        encodeStreamRoadRouteId,
        decodeStreamRoadRouteId;
export 'stream_play_request.dart' show StreamPlayPhase, StreamPlayPhaseState;

import 'stream_discovery/session_models.dart';
export 'stream_discovery/session_models.dart';

/// Binds online stream open requests to the existing multi-source coordinator
/// and playback session. It never creates another controller, queue or store.
final class StreamSessionBinding {
  StreamSessionBinding({
    required MultiSourcePlaybackCoordinator coordinator,
    required void Function(String message) onFeedback,
    this.prefetcher,
    this.preferredRuleForWork,
    this.readEnabledRules,
    this.skipNonMainFeatureOnAutoNext,
    this._lookupLocalEpisode,
    this._discardDanmakuPreload,
    void Function(MediaItem, bool Function())? preloadDanmaku,
    StreamRuleHttpClient? httpClient,
    StreamPlayLeaseFactory? leaseFactory,
    StreamTransport? transport,
    StreamAddressPolicy addressPolicy = const StreamAddressPolicy.desktop(),
    StreamOpenBudgetConfig budgetConfig = const StreamOpenBudgetConfig(),
    DateTime Function()? clock,
    Future<void> Function(int generation, Duration timeout)? abortUnconfirmedPlayback,
    StreamWebViewSniffer? webViewSniffer,
    Duration webViewTimeout = const Duration(seconds: 90),
    void Function(WebViewChallengeEvent? event)? onWebViewChallengeChanged,
    void Function(StreamPlayPhaseState? state)? onPlayPhaseChanged,
  }) : _coordinator = coordinator,
       _onFeedback = onFeedback,
       _preloadDanmaku = preloadDanmaku,
       _httpClient = httpClient,
       _leaseFactory = leaseFactory,
       _transport = transport,
       _addressPolicy = addressPolicy,
       _budgetConfig = budgetConfig,
       _clock = clock,
       _abortUnconfirmedPlayback = abortUnconfirmedPlayback,
       _webViewSniffer = webViewSniffer ?? MethodChannelWebViewSniffer(),
       _webViewTimeout = webViewTimeout,
       _onWebViewChallengeChanged = onWebViewChallengeChanged,
       _onPlayPhaseChanged = onPlayPhaseChanged {
    _network.listenable.addListener(_networkChanged);
  }

  final _network = VelaNetworkSettingsStore.instance;
  void _networkChanged() {
    _confirmed = null;
    _roads.clear();
    prefetcher?.cancel();
    StreamCatalogCache.shared.invalidate();
    StreamRuleRoute.clear();
  }

  static Future<bool> verifyRule(CompiledStreamRule rule) =>
      _verifySnapshot(StreamRuleRoute(rule), MethodChannelWebViewSniffer());

  static Future<bool> _verifySnapshot(StreamRuleRoute snapshot, MethodChannelWebViewSniffer browser) async {
    final uri = snapshot.rule.baseUri;
    try {
      if (uri == null || uri.scheme != 'https') return false;
      final route = await snapshot.resolve();
      final ok = await browser.manualVerify(
        sessionId: 'manual-${DateTime.now().microsecondsSinceEpoch}',
        baseUrl: uri, scope: snapshot.scope(route), jar: StreamRuleRoute.jar, route: route);
      if (!ok || !snapshot.current) return false;
      snapshot.verifiedWith(route);
      StreamCatalogCache.shared.invalidate();
      return snapshot.verified;
    } catch (_) {
      return false;
    } finally {
      await browser.dispose();
    }
  }

  final StreamNextEpisodePrefetcher? prefetcher;
  final Future<String?> Function(String)? preferredRuleForWork;
  Future<List<CompiledStreamRule>?> Function()? readEnabledRules;
  // Hold only the confirmed directory entry. Never persist a URL or a lease.
  ({
    String work, String rule, String version, int networkRevision,
    int? season, String keyword, int index, StreamRuleSearchItem item,
  })? _confirmed;
  final _keywords = <String, List<String>>{};
  final _roads = <String, List<StreamRuleChapterRoad>>{};
  Map<String, List<StreamRuleChapterRoad>> get roads => Map.unmodifiable(_roads);
  final bool Function()? skipNonMainFeatureOnAutoNext;
  final MultiSourcePlaybackCoordinator _coordinator;
  final void Function(String message) _onFeedback;
  final Future<LogicalEpisodeKey?> Function(StreamPlayChapter, int)? _lookupLocalEpisode;
  final void Function(MediaItem, bool Function())? _preloadDanmaku;
  final VoidCallback? _discardDanmakuPreload;
  final StreamRuleHttpClient? _httpClient;
  final StreamPlayLeaseFactory? _leaseFactory;
  final StreamTransport? _transport;
  final StreamAddressPolicy _addressPolicy;
  final StreamOpenBudgetConfig _budgetConfig;
  final DateTime Function()? _clock;
  final Future<void> Function(int generation, Duration timeout)? _abortUnconfirmedPlayback;
  final StreamWebViewSniffer _webViewSniffer;
  MethodChannelWebViewSniffer? _routedBrowser;
  StreamWebViewSniffer get _browser => _routedBrowser ?? _webViewSniffer;
  final Duration _webViewTimeout;
  final void Function(WebViewChallengeEvent? event)? _onWebViewChallengeChanged;
  final void Function(StreamPlayPhaseState? state)? _onPlayPhaseChanged;

  int _attemptSeq = 0;

  int _advanceAttempt() {
    _discardDanmakuPreload?.call();
    return ++_attemptSeq;
  }

  int? _cancelledAttempt;
  bool _disposed = false;
  bool _opening = false;
  final Stopwatch _attemptWatch = Stopwatch();
  final Stopwatch _configWatch = Stopwatch();
  Duration _lastConfigDuration = Duration.zero;
  Duration _lastSearchDuration = Duration.zero;
  StreamOpenStats? _lastStats;
  StreamOpenLifecycle? _lifecycle;
  _PendingStreamHandoff? _pendingHandoff;
  _PendingStreamHandoff? _terminatingHandoff;
  _ActiveStreamPlayback? _activePlayback;
  StreamPlayIntent? _lastIntent;
  StreamPlayIntent? _lastConfirmedIntent;
  StreamPlayIntent? _recoveryIntent;
  int? _localAttempt;
  String? _currentRuleId;
  final navigationResult = ValueNotifier<StreamSessionResult?>(null);
  final challenge = ValueNotifier<WebViewChallengeEvent?>(null);

  void dismissNavigationResult() {
    _recoveryIntent = null;
    navigationResult.value = null;
  }

  void _notifyChallenge(WebViewChallengeEvent? event) {
    if (!_disposed) challenge.value = event;
    _onWebViewChallengeChanged?.call(event);
  }
  StreamOpenFeedbackPhase? _lastFeedbackPhase;
  String? _attemptRejectionMessage;
  WebViewChallengeEvent? _activeWebViewChallenge;
  int? _webViewChallengeAttempt;
  bool _webViewChallengeWindowShown = false;
  StreamPlayPhaseState? _activePlayPhase;
  static const int _maxStartupDiagnosticEntries = 20;
  final List<StreamStartupTimingRecord> _startupDiagnostics = <StreamStartupTimingRecord>[];

  StreamPlayIntent? get lastIntent => _recoveryIntent ?? _lastIntent;
  StreamPlayIntent? get confirmedIntent => _lastConfirmedIntent;
  bool get hasPendingOpen => _pendingHandoff != null || _opening;
  bool get hasActivePlayback => _activePlayback != null;
  int get attempt => _attemptSeq;
  Duration get lastConfigDuration => _lastConfigDuration;
  Duration get lastSearchDuration => _lastSearchDuration;
  StreamOpenStats? get lastStats => _lastStats;
  WebViewChallengeEvent? get activeWebViewChallenge => _activeWebViewChallenge;
  StreamPlayPhaseState? get activePlayPhase => _activePlayPhase;

  static int? _subjectId(StreamPlayChapter chapter, String workId) {
    final explicit = chapter.subjectId;
    if (explicit != null && explicit > 0) return explicit;
    for (final raw in [chapter.episode.resolvedSeriesId, workId]) {
      final digits = RegExp(r'^(?:bangumi:)?([0-9]+)$').firstMatch(raw.trim());
      final id = int.tryParse(digits?[1] ?? '');
      if (id != null && id > 0) return id;
    }
    return null;
  }

  void _publishPlayPhase(StreamPlayPhaseState? next) {
    if (_disposed) return;
    if (_activePlayPhase == next) return;
    _activePlayPhase = next;
    _onPlayPhaseChanged?.call(next);
  }

  void _clearPlayPhase() {
    _publishPlayPhase(null);
  }

  List<StreamStartupTimingRecord> get recentStartupDiagnostics => List<StreamStartupTimingRecord>.unmodifiable(_startupDiagnostics);
  StreamStartupTimingRecord? get lastStartupTiming => _startupDiagnostics.isEmpty ? null : _startupDiagnostics.last;

  void _recordStartupTiming(StreamStartupTimingRecord record) {
    if (_disposed) return;
    _startupDiagnostics.add(record);
    if (_startupDiagnostics.length > _maxStartupDiagnosticEntries) {
      _startupDiagnostics.removeAt(0);
    }
  }

  ({StreamRuleRoute route, Completer<bool> done, MethodChannelWebViewSniffer browser})? _pendingVerification;

  Future<bool> _stillEnabled(
    CompiledStreamRule rule,
    Future<List<CompiledStreamRule>?> Function() read,
  ) async {
    final revision = catalogRuleRevision(rule);
    try {
      final latest = await read().timeout(const Duration(seconds: 1));
      // The reader filters by the workspace toggle. document.enabled is the
      // import default, which can be false for a subsequently enabled rule.
      return latest?.any((r) {
        if (r.document.id != rule.document.id) return false;
        if (catalogRuleRevision(r) == revision) return true;
        // SQLite sorts object keys. Accept only a full document match after
        // sorting, without changing the catalog's existing cache keys.
        return canonicalJson(r.document.toJson()) == canonicalJson(rule.document.toJson());
      }) == true;
    } catch (_) {
      // An unreadable snapshot cannot authorize the old rule.
      return false;
    }
  }

  Future<bool> _offerVerification(int attempt, StreamRuleRoute route) async {
    if (_disposed || !_opening || attempt != _attemptSeq || _pendingVerification != null) return false;
    final pending = (route: route, done: Completer<bool>(), browser: MethodChannelWebViewSniffer());
    _pendingVerification = pending;
    final id = 'verify-$attempt';
    try {
      _handleWebViewChallenge(attempt, WebViewChallengeEvent(sessionId: id, url: route.rule.baseUri));
      final verified = await pending.done.future.timeout(_webViewTimeout, onTimeout: () => false);
      if (!verified || _disposed || attempt != _attemptSeq || !route.current) return false;
      final read = readEnabledRules ?? _lastIntent?.readEnabledRules;
      final enabled = read != null && await _stillEnabled(route.rule, read);
      if (_disposed || attempt != _attemptSeq || !route.current) return false;
      if (!enabled) {
        StreamRuleRoute.invalidate(route.id);
        _attemptRejectionMessage = '播放来源规则已更改，请重新选择';
        return false;
      }
      return true;
    } finally {
      if (identical(_pendingVerification?.done, pending.done)) {
        _pendingVerification = null;
        _handleWebViewSessionEnded(id);
      }
      await pending.browser.dispose();
    }
  }

  Future<void> openWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    final pending = _pendingVerification;
    if (pending != null) {
      if (_webViewChallengeWindowShown || pending.done.isCompleted) return;
      _webViewChallengeWindowShown = true;
      final ok = await _verifySnapshot(pending.route, pending.browser);
      if (!pending.done.isCompleted) pending.done.complete(ok);
      return;
    }
    _webViewChallengeWindowShown = true;
    var shown = false;
    try {
      shown = await _browser.showChallengeWindow(challenge.sessionId);
    } catch (_) {
      shown = false;
    }
    if (shown) return;
    if (_activeWebViewChallenge?.sessionId != challenge.sessionId) return;
    _onFeedback('验证窗口已失效或超时，请重新点击播放');
    _webViewChallengeWindowShown = false;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _notifyChallenge(null);
  }

  Future<void> hideWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    if (_pendingVerification != null) {
      _cancelActiveWebViewSession();
      return;
    }
    _webViewChallengeWindowShown = false;
    try {
      await _browser.hideChallengeWindow(challenge.sessionId);
    } catch (_) {}
  }

  void _handleWebViewChallenge(int attempt, WebViewChallengeEvent event) {
    if (_disposed || attempt != _attemptSeq || !_opening) return;
    _activeWebViewChallenge = event;
    _webViewChallengeAttempt = attempt;
    _webViewChallengeWindowShown = false;
    _notifyChallenge(event);
  }

  void _handleWebViewSessionEnded(String sessionId) {
    if (_disposed) return;
    final active = _activeWebViewChallenge;
    if (active == null || active.sessionId != sessionId) return;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    _notifyChallenge(null);
  }

  void _cancelActiveWebViewSession() {
    final pending = _pendingVerification;
    _pendingVerification = null;
    if (pending != null && !pending.done.isCompleted) pending.done.complete(false);
    final challenge = _activeWebViewChallenge;
    final sniffer = _browser;
    final shown = _webViewChallengeWindowShown;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    if (challenge != null) {
      _notifyChallenge(null);
      if (pending != null) return;
      if (shown) {
        unawaited(_ignoreAsync(sniffer.hideChallengeWindow(challenge.sessionId)));
      }
      unawaited(_ignoreAsync(sniffer.cancelSession(challenge.sessionId)));
    }
  }

  Future<void> _ignoreAsync(Future<void> future) async {
    try {
      await future;
    } catch (_) {}
  }

  Future<StreamSessionResult> play(StreamPlayIntent intent) => _play(intent);

  Future<StreamSessionResult>? _settling;
  int _navigationSeq = 0;

  bool _tryLocalFirst(StreamPlayIntent intent, bool navigating) =>
      intent.sourceMode == StreamSourceMode.localOnly ||
      (intent.sourceMode == StreamSourceMode.localFirst &&
          (intent.initialLocalTarget != null || (navigating && intent.manualRuleId == null)));

  bool _validIntent(StreamPlayIntent intent, {bool online = true}) =>
      (intent.detailScope?.isScopeStillValid() ?? true) &&
      (!online || intent.ruleNetworkRevision == _network.ruleNetworkRevision);

  Future<StreamSessionResult> _play(StreamPlayIntent intent, {bool navigating = false}) {
    var online = !_tryLocalFirst(intent, navigating);
    if (!_validIntent(intent, online: online)) {
      final result = StreamSessionResult(
        outcome: StreamSessionOutcome.selectionRequired, message: '播放来源已更改，请重新选择',
      );
      // Rejection starts no attempt. Publish the target synchronously so a
      // later attempt cannot inherit this failure when the Future completes.
      if (navigating && !_disposed) {
        _recoveryIntent = intent;
        navigationResult.value = result;
      }
      return Future.value(result);
    }
    final attempt = _attemptSeq + 1;
    final changes = Listenable.merge([
      intent.detailScope?.changes,
      if (intent.sourceMode != StreamSourceMode.localOnly) _network.revisionChanges,
    ]);
    void invalidate() {
      if (_disposed || attempt != _attemptSeq || !_opening || _validIntent(intent, online: online)) return;
      if (_activePlayback?.attempt == attempt && _activePlayback!.confirmed) return;
      cancelPending();
    }
    changes.addListener(invalidate);
    final operation = _runPlay(intent, navigating: navigating, onOnline: () => online = true);
    _settling = operation;
    return operation.whenComplete(() {
      changes.removeListener(invalidate);
      if (identical(_settling, operation)) _settling = null;
    });
  }

  Future<StreamSessionResult> _runPlay(
    StreamPlayIntent intent, {
    required bool navigating,
    required VoidCallback onOnline,
  }) async {
    if (_disposed) {
      return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled, message: '播放器已关闭');
    }
    // Revoke the outgoing request before waiting for its lease. Another tap
    // during release owns the newer attempt even if this await finishes last.
    final attempt = _advanceAttempt();
    _recoveryIntent = null;
    navigationResult.value = null;
    if (_opening || _pendingHandoff != null) {
      _lifecycle?.cancel();
      _coordinator.cancelPendingOpen();
    }
    _cancelActiveWebViewSession();
    _opening = true;
    final previousPending = _pendingHandoff ?? _terminatingHandoff;
    _pendingHandoff = null;
    if (previousPending != null) {
      await _terminatePending(previousPending);
      if (_disposed || attempt != _attemptSeq) {
        return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
      }
    }

    _lastStats = null;
    _lastConfigDuration = Duration.zero;
    _lastSearchDuration = Duration.zero;
    _attemptRejectionMessage = null;
    _configWatch
      ..reset()
      ..start();
    _lastIntent = intent;
    _lastFeedbackPhase = null;
    final chapter = _chapterFor(intent, intent.selectedEpisode);
    if (chapter == null) {
      _opening = false;
      _clearPlayPhase();
      return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '未找到对应的完整章节');
    }
    _publishPlayPhase(
      StreamPlayPhaseState(
        workId: intent.workId,
        chapterKey: intent.selectedEpisode.episodeKey,
        phase: StreamPlayPhase.matchingRoute,
        startedAt: (_clock ?? DateTime.now)(),
        subjectId: _subjectId(chapter, intent.workId),
        episodeNumber: chapter.episodeNumber ?? chapter.query.episodeNumber,
      ),
    );
    bool current() =>
        !_disposed &&
        attempt == _attemptSeq &&
        (_opening || (_activePlayback?.attempt == attempt && _activePlayback?.invalidated == false));
    Future<LogicalEpisodeKey?> projectLocal() async {
      final initial = intent.initialLocalTarget;
      if (initial != null) return initial.episode;
      try {
        final resolve = chapter.resolveLocalEpisode;
        if (resolve != null) return await resolve();
        final subject = _subjectId(chapter, intent.workId);
        if (subject != null) return await _lookupLocalEpisode?.call(chapter, subject);
      } catch (_) {
        // Only a verified projection can be used for local playback.
      }
      return null;
    }

    final projection = projectLocal();
    final chapterCount = _mainCount(intent);
    if (_tryLocalFirst(intent, navigating)) {
      final local = await projection;
      if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
      if (local != null) {
        _localAttempt = attempt;
        MultiSourcePlaybackResult? opened;
        try {
          opened = await _coordinator.openLogicalEpisode(local,
            preferredSource: intent.initialLocalTarget?.source,
            automatic: intent.automatic,
            showToast: false,
            localCatalogue: PlaybackQueue(
              entries: [for (final c in intent.chapters) _queueEntry(c, intent.workId, mainCount: chapterCount)],
              currentIndex: intent.chapters.indexOf(chapter),
            ),
          );
        } catch (_) {
          // A missing file may still be served by an enabled online source.
        } finally {
          if (_localAttempt == attempt) _localAttempt = null;
        }
        if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
        if (opened?.succeeded == true || opened?.outcome == MultiSourcePlaybackOutcome.cancelled) {
          _opening = false;
          _clearPlayPhase();
          if (!opened!.succeeded) return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled);
          if (!navigating) _currentRuleId = null;
          _lastConfirmedIntent = intent;
          return StreamSessionResult(outcome: StreamSessionOutcome.opened, openedSource: opened.activeSource);
        }
      }
      if (intent.sourceMode == StreamSourceMode.localOnly) {
        _opening = false;
        _clearPlayPhase();
        return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '仅本地模式下，本集没有可用的本地文件');
      }
    }
    _roads.clear();
    onOnline();
    if (!_validIntent(intent)) {
      _opening = false;
      _clearPlayPhase();
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.selectionRequired, message: '播放来源已更改，请重新选择',
      );
    }
    final read = readEnabledRules ?? intent.readEnabledRules;
    // A standalone automatic open can carry an obsolete source list. Refresh
    // it before probing if the entire set was removed. Never redirect a
    // manual choice or a scoped detail request to another rule.
    final standaloneAuto = _activePlayback == null && intent.autoSelectSource && intent.manualRuleId == null &&
        intent.detailScope == null && intent.recentResumeGuard == null &&
        intent.rules.isNotEmpty;
    if ((navigating || standaloneAuto) && read != null) {
      StreamSessionResult interrupted() => StreamSessionResult(
        outcome: _cancelledAttempt == attempt ? StreamSessionOutcome.cancelled : StreamSessionOutcome.superseded,
      );
      try {
        final latest = await read().timeout(const Duration(seconds: 1));
        if (!current()) return interrupted();
        if (latest == null) throw StateError('No snapshot');
        final manual = intent.manualRuleId;
        if (navigating || !latest.any((r) => intent.rules.any((old) => old.document.id == r.document.id))) {
          intent = _withLatestRules(intent, latest);
        }
        _lastIntent = intent;
        if (manual != null && intent.manualRuleId == null) {
          _opening = false;
          _clearPlayPhase();
          return const StreamSessionResult(
            outcome: StreamSessionOutcome.selectionRequired,
            message: '播放来源规则已更改，请重新选择',
          );
        }
      } catch (_) {
        if (!current()) return interrupted();
        _opening = false;
        _clearPlayPhase();
        return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '读取播放来源失败，请重试');
      }
    }
    final selection = _selectRules(intent);
    if (selection.failureOutcome != null) {
      _opening = false;
      _clearPlayPhase();
      return StreamSessionResult(outcome: selection.failureOutcome!, message: selection.failureMessage);
    }
    final rules = selection.rules;
    final manualRuleId = selection.manualRuleId;
    final lifecycle = StreamOpenLifecycle();
    _lifecycle = lifecycle;
    unawaited(projection.then((local) {
      if (current()) _preloadDanmaku?.call(_queueEntry(chapter, intent.workId, mainCount: chapterCount, local: local).item, current);
    }));
    final skipExtras = skipNonMainFeatureOnAutoNext?.call() ?? true;
    final following = intent.chapters
        .skip(intent.chapters.indexOf(chapter) + 1)
        .where((candidate) => !skipExtras || !candidate.isNonMainFeature)
        .firstOrNull;
    final primary = navigating && manualRuleId == null
        ? rules.where((r) => r.document.id == _currentRuleId).firstOrNull : null;
    final resumeRule = primary?.document.id ?? chapter.resumePreferredRuleId;
    String? preferred = manualRuleId == null && rules.any((rule) => rule.document.id == resumeRule)
        ? resumeRule : null;
    if (preferred == null && manualRuleId == null && rules.length > 1 && preferredRuleForWork != null) {
      try {
        preferred = await preferredRuleForWork!(intent.workId).timeout(const Duration(milliseconds: 250));
      } catch (_) {}
      if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
    }
    final saved = _confirmed;
    final reuse =
        saved != null &&
        saved.networkRevision == _network.ruleNetworkRevision &&
        saved.work == intent.workId &&
        saved.season == chapter.query.seasonNumber &&
        intent.manualWorkItem == null &&
        (intent.manualWorkIndex == null || (intent.manualWorkIndex == saved.index && intent.manualWorkKeyword == saved.keyword)) &&
        (manualRuleId == null || manualRuleId == saved.rule) &&
        rules.any((r) => r.document.id == saved.rule && catalogRuleRevision(r) == saved.version);
    StreamEpisodeQuery queryFor(StreamPlayChapter target) {
      final query = target.query;
      final relative = query.seasonEpisodeNumber;
      final choice = intent.useSeasonNumbering;
      if (choice == null || relative == null || manualRuleId == null ||
          query.seasonNumber != chapter.query.seasonNumber) {
        return query;
      }
      return confirmedQuery(query, choice ? relative : query.episodeNumber);
    }

    final host = _webViewSniffer;
    if (host is MethodChannelWebViewSniffer) {
      _routedBrowser ??= routedStreamBrowser(host);
    }
    StreamPlayRequest requestFor(List<CompiledStreamRule> candidates) => StreamPlayRequest(
      rememberedQueries: reuse || intent.manualWorkItem != null ? const [] : _keywords[intent.workId] ?? const [],
      confirmedRuleId: reuse && manualRuleId == null ? saved.rule : null,
      onWinner: (winner) {
        if (!current() || intent.ruleNetworkRevision != _network.ruleNetworkRevision) return;
        _roads[winner.rule.document.id] = StreamRuleAdapter.indexedRoads(winner.chapterRoads);
        if (manualRuleId != null && intent.manualWorkIndex != null) {
          _confirmed = (
            work: intent.workId,
            rule: manualRuleId,
            version: catalogRuleRevision(winner.rule),
            networkRevision: intent.ruleNetworkRevision,
            season: chapter.query.seasonNumber,
            keyword: winner.keyword,
            index: winner.workIndex,
            item: winner.selectedItem,
          );
        }
      },
      preferredRuleId: preferred,
      deferPlayerAttempt: true,
      onRoads: (id, roads) {
        if (current() && intent.ruleNetworkRevision == _network.ruleNetworkRevision) {
          _roads[id] = StreamRuleAdapter.indexedRoads(roads);
        }
      },
      prefetcher: prefetcher,
      next: following == null ? null : (episode: following.episode, work: queryFor(following)),
      lifecycle: lifecycle,
      rules: candidates,
      work: queryFor(chapter),
      episode: chapter.episode,
      open: (handoff) async => _handleHandoff(
        local: await projection,
        handoff: handoff,
        attempt: attempt,
        intent: intent,
        chapter: chapter,
        rules: rules,
      ),
      manualRuleId: manualRuleId,
      manualRoadName: intent.manualRoadName,
      manualRoadIndex: intent.manualRoadIndex,
      manualWorkKeyword: reuse ? saved.keyword : intent.manualWorkKeyword,
      manualWorkIndex: reuse ? saved.index : intent.manualWorkIndex,
      manualWorkItem: reuse ? saved.item : intent.manualWorkItem,
      automatic: intent.automatic,
      isPlaying: intent.isPlaying,
      httpClient: _httpClient,
      transport: _transport,
      addressPolicy: _addressPolicy.forRace(const [],
        interactive: manualRuleId != null || intent.rules.length == 1,
        verify: manualRuleId != null && !intent.automatic
            ? (route) => _offerVerification(attempt, route) : null,
      ),
      leaseFactory: _leaseFactory,
      onSourceAttempt: (name, index, total) {
        final phase = _activePlayPhase;
        if (attempt != _attemptSeq || phase == null || _disposed) return;
        _publishPlayPhase(phase.copyWith(detailLabel: '($index/$total) $name'));
      },
      onFeedback: (feedback) => _handleFeedback(attempt, feedback),
      awaitUnloadBarrier: (candidate) async {
        if (_pendingHandoff?.attempt == attempt || _terminatingHandoff?.attempt == attempt) {
          await _handleUnloadBarrier(candidate, attempt);
        }
      },
      onCancel: (candidate) {
        if (attempt == _attemptSeq) _handleOpenCancel(candidate);
      },
      budgetConfig: _budgetConfig,
      elapsedBeforeOpen: _lastConfigDuration,
      ruleSetRevision: catalogRulesRevision(intent.rules),
      clock: _clock,
      webViewSniffer: _browser,
      onWebViewSessionEnded: _handleWebViewSessionEnded,
      webViewTimeout: _webViewTimeout,
      httpRequestTimeout: _budgetConfig.resolveTimeout,
      onStartupTiming: _recordStartupTiming,
      onWebViewChallengeRequired: (event) {
        if (_disposed || attempt != _attemptSeq) return;
        _handleWebViewChallenge(attempt, event);
      },
    );

    _configWatch.stop();
    _lastConfigDuration = _configWatch.elapsed;
    _attemptWatch
      ..reset()
      ..start();
    StreamOpenResult result;
    try {
      result = await openStreamPlayRequest(requestFor(rules));
      final word = intent.manualWorkKeyword?.trim();
      if (current() && result.opened && word != null && word.isNotEmpty &&
          manualRuleId != null && intent.manualWorkItem != null) {
        _keywords[intent.workId] = {word, ...?_keywords[intent.workId]}.take(2).toList();
      }
    } catch (_) {
      if (attempt == _attemptSeq) {
        _discardDanmakuPreload?.call();
        _attemptWatch.stop();
        _lastSearchDuration = _attemptWatch.elapsed;
      }
      if (_webViewChallengeAttempt == attempt) {
        _cancelActiveWebViewSession();
      }
      if (attempt == _attemptSeq && !_disposed) {
        _opening = false;
        _lastFeedbackPhase = null;
        _clearPlayPhase();
      }
      return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '在线播放准备失败，请重试');
    }
    if (attempt == _attemptSeq && !_disposed) {
      _attemptWatch.stop();
      _lastSearchDuration = _attemptWatch.elapsed;
      _lastStats = result.stats;
    }
    if (_webViewChallengeAttempt == attempt) {
      _cancelActiveWebViewSession();
    }
    if (_disposed || attempt != _attemptSeq) {
      if (result.outcome == StreamOpenOutcome.cancelled && _cancelledAttempt == attempt) {
        return StreamSessionResult(outcome: StreamSessionOutcome.cancelled, stats: result.stats);
      }
      return StreamSessionResult(outcome: StreamSessionOutcome.superseded, stats: result.stats);
    }
    _opening = false;
    _lastFeedbackPhase = null;
    _clearPlayPhase();
    if (identical(_lifecycle, lifecycle)) _lifecycle = null;

    final outcome = switch (result.outcome) {
      StreamOpenOutcome.opened => StreamSessionOutcome.opened,
      StreamOpenOutcome.cancelled => StreamSessionOutcome.cancelled,
      StreamOpenOutcome.superseded => StreamSessionOutcome.superseded,
      StreamOpenOutcome.failed =>
        result.businessFailures.contains(StreamOpenBusinessFailure.selectionRequired) && result.shardFailures.isEmpty
            ? StreamSessionOutcome.selectionRequired
            : StreamSessionOutcome.failed,
    };
    if (outcome != StreamSessionOutcome.opened) {
      _discardDanmakuPreload?.call();
      return StreamSessionResult(
        outcome: outcome,
        message: outcome == StreamSessionOutcome.selectionRequired
            ? "季集编号不明确，请手动确认作品与线路"
            : outcome == StreamSessionOutcome.failed
            ? (_attemptRejectionMessage ?? failureMessage(result, episodeNumber: chapter.episodeNumber))
            : null,
        openedSource: result.openedSource,
        stats: result.stats,
      );
    }
    _lastConfirmedIntent = intent;
    _currentRuleId = _ruleForSource(rules, result.openedSource!)?.document.id;
    return StreamSessionResult(outcome: StreamSessionOutcome.opened, openedSource: result.openedSource, stats: result.stats);
  }

  StreamPlayIntent _withLatestRules(StreamPlayIntent previous, List<CompiledStreamRule> latest) {
    // Preserve object identity for a still-valid single-use prefetch.
    final old = {for (final rule in previous.rules) catalogRuleRevision(rule): rule};
    final current = latest.map(catalogRuleRevision).toSet();
    for (final entry in old.entries) {
      if (!current.contains(entry.key)) StreamRuleRoute.invalidate(entry.value.document.id);
    }
    final rules = [for (final rule in latest) old[catalogRuleRevision(rule)] ?? rule];
    final unchanged = rules.any((r) => r.document.id == previous.manualRuleId && previous.rules.contains(r));
    return StreamPlayIntent(
      readEnabledRules: previous.readEnabledRules,
      detailScope: previous.detailScope, ruleNetworkRevision: previous.ruleNetworkRevision,
      workId: previous.workId, chapters: previous.chapters, selectedEpisode: previous.selectedEpisode,
      rules: rules, sourceMode: previous.sourceMode, initialLocalTarget: previous.initialLocalTarget,
      autoSelectSource: previous.autoSelectSource, manualRuleId: unchanged ? previous.manualRuleId : null,
      manualRoadName: unchanged ? previous.manualRoadName : null,
      manualRoadIndex: unchanged ? previous.manualRoadIndex : null,
      manualWorkKeyword: unchanged ? previous.manualWorkKeyword : null,
      manualWorkIndex: unchanged ? previous.manualWorkIndex : null,
      manualWorkItem: unchanged ? previous.manualWorkItem : null,
      useSeasonNumbering: unchanged ? previous.useSeasonNumbering : null,
      explicitNearbyAttempt: previous.explicitNearbyAttempt, automatic: previous.automatic,
      isPlaying: previous.isPlaying, startPositionMs: previous.startPositionMs,
      onVerifiedPlayback: previous.onVerifiedPlayback, recentResumeGuard: previous.recentResumeGuard,
    );
  }

  Future<StreamSessionResult> retryLast() {
    final intent = lastIntent;
    if (intent == null) {
      return Future<StreamSessionResult>.value(
        const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '没有可重试的在线播放'),
      );
    }
    return navigate(intent);
  }

  void cancelPending() {
    if (_disposed) return;
    StreamCatalogPreheat.cancelWork(_lastIntent?.workId);
    prefetcher?.cancel();
    _cancelActiveWebViewSession();
    _cancelledAttempt = _attemptSeq;
    _advanceAttempt();
    final pending = _pendingHandoff;
    if (pending != null) {
      unawaited(_terminatePending(pending));
    }
    _lifecycle?.cancel();
    _opening = false;
    _lifecycle = null;
    _lastFeedbackPhase = null;
    _clearPlayPhase();
    _coordinator.cancelPendingOpen();
  }

  /// Called from PlaybackSession before any media session replacement.
  Future<void> prepareForMediaOpen() async {
    if (_disposed) return;
    final attempt = _attemptSeq;
    final ownHandoff = _pendingHandoff?.attempt == attempt;
    await _releaseActive();
    if (_disposed || _attemptSeq != attempt) return;
    if (!ownHandoff && _localAttempt != attempt) {
      navigationResult.value = null;
      _currentRuleId = null;
      _cancelActiveWebViewSession();
      _cancelledAttempt = _attemptSeq;
      _advanceAttempt();
      final pending = _pendingHandoff;
      _pendingHandoff = null;
      if (pending != null) {
        pending.aborted = true;
        pending.completeOutput(false);
        await pending.releaseOnce();
      }
      _lifecycle?.cancel();
      _lifecycle = null;
      _opening = false;
      _lastFeedbackPhase = null;
      _clearPlayPhase();
      _lastConfirmedIntent = null;
      _recoveryIntent = null;
    }
  }

  Future<void> onStreamGenerationAssigned(int generation, {int? startPositionMs}) async {
    if (_activeWebViewChallenge != null) {
      _cancelActiveWebViewSession();
    }
    final pending = _pendingHandoff;
    if (_disposed || pending == null || pending.attempt != _attemptSeq) return;
    pending.generation = generation;
    pending.startPositionMs = startPositionMs;
    if (_activePlayback?.attempt == pending.attempt && _activePlayback?.generation == generation) {
      return;
    }
    final previous = _activePlayback;
    if (previous != null) {
      previous.invalidated = true;
      _activePlayback = null;
      await previous.releaseOnce();
    }
    if (_disposed || pending.attempt != _attemptSeq || pending.aborted || !identical(_pendingHandoff, pending)) {
      return;
    }
    _activePlayback = _ActiveStreamPlayback(
      attempt: pending.attempt,
      generation: generation,
      release: pending.releaseOnce,
      ruleId: pending.rule?.document.id,
      ruleVersion: pending.rule?.document.version,
      outputUri: pending.rule?.baseUri,
      onVerifiedPlayback: pending.onVerifiedPlayback,
    );
  }

  // Wait outside the backend command queue: output confirmation itself
  // depends on the open command returning. Never retag a retired attempt.
  Future<void> whenVerifiedOutput(int generation, VoidCallback publish) async {
    final active = _activePlayback;
    if (active == null || active.generation != generation) return;
    if (!active.confirmed) {
      final pending = _pendingHandoff;
      if (pending == null || pending.generation != generation || !await pending.output.future) {
        return;
      }
    }
    if (!_disposed &&
        identical(active, _activePlayback) &&
        active.confirmed &&
        !active.invalidated &&
        active.attempt == _attemptSeq) {
      publish();
    }
  }

  void onBackendOpen(int generation) {
    final pending = _pendingHandoff;
    if (pending != null && !pending.aborted && pending.attempt == _attemptSeq && pending.generation == generation) {
      pending.handoff.onBackendOpen?.call();
    }
  }

  Future<void> onVerifiedOutput(int generation) async {
    if (_disposed) return;
    final active = _activePlayback;
    if (active == null ||
        active.generation != generation ||
        active.confirmed ||
        active.invalidated ||
        active.attempt != _attemptSeq) {
      return;
    }
    final pending = _pendingHandoff;
    if (pending != null && (pending.attempt != active.attempt || pending.generation != generation || pending.aborted)) {
      return;
    }
    active.confirmed = true;
    pending?.handoff.onFirstFrame?.call();
    pending?.completeOutput(true);
    final ruleId = active.ruleId;
    final ruleVersion = active.ruleVersion;
    final outputUri = active.outputUri;
    final callback = active.onVerifiedPlayback;
    if (ruleId == null || ruleVersion == null || outputUri == null || callback == null) {
      return;
    }
    try {
      await callback(ruleId, ruleVersion, outputUri);
    } catch (_) {}
  }

  Future<void> onPlaybackFailure(int generation) async {
    final pending = _pendingHandoff;
    if (pending != null && pending.generation == generation) {
      pending.completeOutput(false);
      prefetcher?.cancel();
      final active = _activePlayback;
      if (active != null && active.generation == generation) {
        active.invalidated = true;
      }
      return;
    }
    final active = _activePlayback;
    if (active == null || active.generation != generation) return;
    active.invalidated = true;
    prefetcher?.cancel();
    _activePlayback = null;
    await active.releaseOnce();
  }

  Future<void> releaseForClose({required bool cancelPending, bool clearContext = true}) async {
    _cancelActiveWebViewSession();
    if (cancelPending) {
      _cancelledAttempt = _attemptSeq;
      _advanceAttempt();
    }
    final pending = _pendingHandoff;
    _pendingHandoff = null;
    if (pending != null) {
      pending.aborted = true;
      pending.completeOutput(false);
      await pending.releaseOnce();
    }
    if (cancelPending) {
      _lifecycle?.cancel();
      _lifecycle = null;
      _opening = false;
      _lastFeedbackPhase = null;
      _clearPlayPhase();
      _coordinator.cancelPendingOpen();
    }
    await _releaseActive();
    if (clearContext) {
      navigationResult.value = null;
      _currentRuleId = null;
      _lastConfirmedIntent = null;
      _recoveryIntent = null;
      _lastIntent = null;
    }
  }

  Future<bool> openLogicalEpisode(LogicalEpisodeKey episode, {required bool automatic}) async {
    // Backend output can be visible a turn before the resolver transfers
    // its winning lease. Finish that transfer before using the new queue.
    final navigation = ++_navigationSeq;
    final settling = _settling;
    final active = _activePlayback;
    if (settling != null && active != null && active.confirmed && active.attempt == _attemptSeq) {
      await settling;
      if (_disposed || _attemptSeq != active.attempt || navigation != _navigationSeq) return true;
    }
    final context = _lastConfirmedIntent;
    if (_disposed || context == null) return false;
    final chapter = _chapterFor(context, episode);
    if (chapter == null) return false;
    // Explicit retries and source selection can also originate outside the queue.
    if (automatic && hasPendingOpen) return true;
    final sameSeason = _chapterFor(context, context.selectedEpisode)?.query.seasonNumber == chapter.query.seasonNumber;
    final locked = !context.autoSelectSource;
    final confirmedOnly = sameSeason && context.manualWorkItem != null && context.rules.length == 1 &&
        context.manualRoadName == null && context.manualRoadIndex == null;
    final keepWork = sameSeason && (locked || confirmedOnly);
    final next = StreamPlayIntent(
      workId: context.workId,
      sourceMode: context.sourceMode,
      chapters: context.chapters,
      selectedEpisode: episode,
      rules: context.rules,
      autoSelectSource: context.autoSelectSource,
      manualRuleId: locked || confirmedOnly ? context.manualRuleId : null,
      useSeasonNumbering: sameSeason ? context.useSeasonNumbering : null,
      manualRoadName: locked && sameSeason ? context.manualRoadName : null,
      manualRoadIndex: locked && sameSeason ? context.manualRoadIndex : null,
      manualWorkKeyword: keepWork ? context.manualWorkKeyword : null,
      manualWorkIndex: keepWork ? context.manualWorkIndex : null,
      readEnabledRules: context.readEnabledRules,
      ruleNetworkRevision: keepWork ? context.ruleNetworkRevision : null,
      manualWorkItem: keepWork ? context.manualWorkItem : null,
      explicitNearbyAttempt: false,
      automatic: automatic,
      isPlaying: false,
      startPositionMs: null,
      onVerifiedPlayback: context.onVerifiedPlayback,
      recentResumeGuard: context.recentResumeGuard,
    );
    await navigate(next);
    return true;
  }

  // PlaybackSession's bool indicates ownership only. Publish the complete
  // outcome separately so HUD, drawer and EOF all observe the same result.
  Future<StreamSessionResult> navigate(StreamPlayIntent intent) async {
    final expected = _attemptSeq + 1;
    final operation = _play(intent, navigating: true);
    if (_attemptSeq < expected) return operation;
    final result = await operation;
    if (_disposed) return result;
    if (_cancelledAttempt == expected && _attemptSeq == expected + 1) {
      const cancelled = StreamSessionResult(outcome: StreamSessionOutcome.cancelled);
      navigationResult.value = cancelled;
      return cancelled;
    }
    if (_attemptSeq == expected && result.outcome != StreamSessionOutcome.superseded) {
      navigationResult.value = result;
    }
    return result;
  }

  void dispose() {
    if (_disposed) return;
    if (_activePlayPhase != null) {
      _activePlayPhase = null;
      _onPlayPhaseChanged?.call(null);
    }
    _disposed = true;
    _terminatingHandoff?.finishStopWait();
    navigationResult.dispose();
    challenge.dispose();
    readEnabledRules = null;
    _confirmed = null;
    _roads.clear();
    _network.listenable.removeListener(_networkChanged);
    StreamRuleRoute.clear();
    prefetcher?.dispose();
    _cancelActiveWebViewSession();
    unawaited(_routedBrowser?.dispose());
    _advanceAttempt();
    final pending = _pendingHandoff;
    _pendingHandoff = null;
    if (pending != null) {
      unawaited(_terminatePending(pending));
    }
    _lifecycle?.cancel();
    _lifecycle = null;
    _coordinator.cancelPendingOpen();
    final active = _activePlayback;
    _activePlayback = null;
    if (active != null) {
      active.invalidated = true;
      unawaited(active.releaseOnce());
    }
    _lastConfirmedIntent = null;
    _recoveryIntent = null;
    _lastIntent = null;
    _opening = false;
    _lastFeedbackPhase = null;
  }

  Future<void> _releaseActive() async {
    prefetcher?.cancel();
    final active = _activePlayback;
    _activePlayback = null;
    if (active != null) {
      active.invalidated = true;
      await active.releaseOnce();
    }
  }

  void _handleFeedback(int attempt, StreamOpenFeedback feedback) {
    if (_disposed || attempt != _attemptSeq) return;
    if (_lastFeedbackPhase == feedback.phase) return;
    _lastFeedbackPhase = feedback.phase;
    final currentPhase = _activePlayPhase;
    if (currentPhase != null) {
      final mapped = switch (feedback.phase) {
        StreamOpenFeedbackPhase.querying => StreamPlayPhase.matchingRoute,
        StreamOpenFeedbackPhase.resolving => StreamPlayPhase.sniffingStream,
        StreamOpenFeedbackPhase.opening => StreamPlayPhase.openingStream,
      };
      _publishPlayPhase(currentPhase.copyWith(phase: mapped));
    }
  }

  Future<bool> _handleHandoff({
    required StreamPlayOpenHandoff handoff,
    required LogicalEpisodeKey? local,
    required int attempt,
    required StreamPlayIntent intent,
    required StreamPlayChapter chapter,
    required List<CompiledStreamRule> rules,
  }) async {
    if (_disposed || attempt != _attemptSeq || !_validIntent(intent)) {
      await handoff.release();
      return false;
    }
    final identity = _playableIdentity(handoff.identity);
    if (identity == null) {
      await handoff.release();
      return false;
    }
    final guard = intent.recentResumeGuard;
    if (guard != null) {
      String? rejection;
      try {
        rejection = await guard(identity);
      } catch (_) {
        rejection = null;
      }
      if (_disposed || attempt != _attemptSeq) {
        await handoff.release();
        return false;
      }
      final message = rejection?.trim();
      if (message != null && message.isNotEmpty) {
        _attemptRejectionMessage = message;
        await handoff.release();
        return false;
      }
    }
    // Inline WebView success can yield a grant without entering _offerVerification.
    final rule = _ruleForSource(rules, handoff.source);
    final read = readEnabledRules ?? intent.readEnabledRules;
    if (rule != null && read != null && !await _stillEnabled(rule, read)) {
      if (!_disposed && attempt == _attemptSeq) {
        StreamRuleRoute.invalidate(rule.document.id);
        _attemptRejectionMessage = '播放来源规则已更改，请重新选择';
      }
      await handoff.release();
      return false;
    }
    if (_disposed || attempt != _attemptSeq || !_validIntent(intent) || handoff.beginPlayerOpen?.call() == false) {
      await handoff.release();
      return false;
    }
    final pending = _PendingStreamHandoff(
      attempt: attempt,
      handoff: handoff,
      rule: rule,
      onVerifiedPlayback: intent.onVerifiedPlayback,
    );
    _pendingHandoff = pending;
    final currentPhase = _activePlayPhase;
    if (currentPhase != null && attempt == _attemptSeq) {
      _publishPlayPhase(currentPhase.copyWith(phase: StreamPlayPhase.openingStream));
    }
    final number = provisionalResumeNumber(chapter.seasonNumber, chapter.episodeNumber,
        chapter.absoluteEpisodeNumber, chapter.seasonEpisodeNumber);
    if (chapter.catalogComplete &&
        !chapter.isNonMainFeature &&
        chapter.query.kind == StreamEpisodeKind.episode &&
        number != null &&
        number > 0 &&
        chapter.query.episodeNumber == chapter.episodeNumber &&
        (chapter.query.seasonNumber == null || chapter.query.seasonNumber == chapter.seasonNumber) &&
        (chapter.query.seasonEpisodeNumber == null || chapter.query.seasonEpisodeNumber == number) &&
        chapter.query.segmentPart == StreamSegmentPart.none &&
        chapter.query.segmentNumber == null &&
        intent.chapters
                .where(
                  (c) =>
                      c.seasonNumber == chapter.seasonNumber &&
                      (c.seasonEpisodeNumber ?? c.episodeNumber) == number &&
                      !c.isNonMainFeature,
                )
                .singleOrNull ==
            chapter) {
      StreamPartitionBinding.attachProvisional(identity, season: chapter.seasonNumber, number: number);
    }
    final queue = _buildQueue(intent, chapter, handoff.source, local);
    MultiSourcePlaybackResult result;
    try {
      if (_disposed || attempt != _attemptSeq || !_validIntent(intent)) {
        await _terminatePending(pending);
        return false;
      }
      result = await _coordinator.openStreamCandidate(
        episode: chapter.episode,
        source: handoff.source,
        identity: identity,
        request: handoff.request,
        queue: queue,
        title: chapter.displayTitle,
        automatic: intent.automatic,
        explicitNearbyAttempt: intent.explicitNearbyAttempt,
        startPositionMs: intent.startPositionMs,
      );
    } catch (_) {
      await _terminatePending(pending);
      return false;
    }
    if (!identical(_pendingHandoff, pending) || _disposed || attempt != _attemptSeq || pending.aborted || !result.succeeded) {
      await _terminatePending(pending);
      return false;
    }
    // Only verified output confirms the provisional player handoff.
    // Cancellation and the unload barrier both wake this waiter.
    final confirmed = pending.generation != null && await pending.output.future;
    if (!confirmed || pending.aborted || _disposed || attempt != _attemptSeq || !identical(_pendingHandoff, pending)) {
      await _terminatePending(pending);
      return false;
    }
    final active = _activePlayback;
    if (active == null || active.attempt != pending.attempt || active.generation != pending.generation || active.invalidated) {
      await _terminatePending(pending);
      return false;
    }
    _pendingHandoff = null;
    if (_lastFeedbackPhase != null) {
      _opening = false;
      _lastFeedbackPhase = null;
    }
    _clearPlayPhase();
    return true;
  }

  void _invalidateActiveFor(_PendingStreamHandoff pending) {
    final active = _activePlayback;
    if (active != null && active.attempt == pending.attempt && active.generation == pending.generation) {
      active.invalidated = true;
    }
  }

  Future<void> _terminatePending(_PendingStreamHandoff pending) {
    final existing = pending.terminateFuture;
    if (existing != null) return existing;
    // Publish before invoking the backend: close may synchronously re-enter.
    final done = Completer<void>();
    pending.terminateFuture = done.future;
    _terminatingHandoff = pending;
    done.complete(_runTerminatePending(pending));
    return done.future;
  }

  Future<void> _runTerminatePending(_PendingStreamHandoff pending) async {
    pending.aborted = true;
    pending.completeOutput(false);
    final active = _activePlayback;
    final generation = pending.generation;
    if (active != null && active.attempt == pending.attempt && active.generation == generation) {
      active.invalidated = true;
      _activePlayback = null;
    }
    // The runtime checks the generation before stopping. Its close path
    // re-enters releaseForClose after stop, so never await this future there.
    final abort = _abortUnconfirmedPlayback;
    if (!_disposed && generation != null && abort != null) {
      const cleanupTimeout = Duration(seconds: 1);
      pending.stopTimer = Timer(cleanupTimeout, pending.finishStopWait);
      try {
        await Future.any<void>([abort(generation, cleanupTimeout), pending.stopWait.future]);
      } catch (_) {
        // A failed stop must still release the lease.
      } finally {
        pending.finishStopWait();
      }
    }
    await pending.releaseOnce();
    if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
    if (identical(_terminatingHandoff, pending)) _terminatingHandoff = null;
  }

  Future<void> _handleUnloadBarrier(SourceItemRef candidate, int attempt) async {
    final pending = _pendingHandoff?.attempt == attempt ? _pendingHandoff : _terminatingHandoff;
    if (pending == null || pending.attempt != attempt) return;
    if (pending.handoff.source.key != candidate.key && pending.handoff.source.endpointId != candidate.endpointId) {
      return;
    }
    await _terminatePending(pending);
  }

  void _handleOpenCancel(SourceItemRef candidate) {
    final pending = _pendingHandoff;
    if (pending == null || _disposed) return;
    if (pending.handoff.source.key != candidate.key && pending.handoff.source.endpointId != candidate.endpointId) {
      return;
    }
    pending.aborted = true;
    pending.completeOutput(false);
    _invalidateActiveFor(pending);
  }

  ({List<CompiledStreamRule> rules, String? manualRuleId, StreamSessionOutcome? failureOutcome, String? failureMessage})
  _selectRules(StreamPlayIntent intent) {
    final manual = intent.manualRuleId?.trim();
    final locked = manual != null && manual.isNotEmpty;
    if (!locked && !intent.autoSelectSource) {
      return (
        rules: const <CompiledStreamRule>[],
        manualRuleId: null,
        failureOutcome: StreamSessionOutcome.selectionRequired,
        failureMessage: '请选择播放来源',
      );
    }
    // Only definition errors known before any network request count as
    // incompatible. A runtime rejection can also mean an empty HTML shell.
    final participating = intent.rules.where((rule) {
      if (locked) return rule.document.id == manual;
      final route = StreamRuleRoute(rule);
      return !StreamSourceAvailability.classify(
        upstreamDeprecated: isStreamSourceDeprecated(rule.document.payload),
        diagnosticCode: route.verified && StreamRuleRoute.restricted[route.id] != 'unreachable'
            ? null : StreamRuleRoute.restricted[route.id],
      ).skipAutomaticRace;
    });
    final available = [
      for (final rule in participating)
        if (rule.compatible &&
            !rule.diagnostics.any((entry) => entry.isError) &&
            rule.stages.containsKey(StreamRuleStageKind.search) &&
            rule.stages.containsKey(StreamRuleStageKind.chapter) &&
            (rule.playReady || rule.requiresWebview))
          rule,
    ];
    if (available.isEmpty) {
      return (
        rules: available,
        manualRuleId: null,
        failureOutcome: StreamSessionOutcome.failed,
        failureMessage: participating.isNotEmpty
            ? '播放规则不可用或版本不兼容'
            : locked ? '手选的播放来源不可用，请重新选择' : '没有可用的在线播放来源，请先在播放来源设置中启用规则',
      );
    }
    return (rules: available, manualRuleId: locked ? manual : null, failureOutcome: null, failureMessage: null);
  }

  StreamPlayChapter? _chapterFor(StreamPlayIntent intent, LogicalEpisodeKey episode) =>
      intent.chapters.where((chapter) => chapter.episode == episode).firstOrNull;

  CompiledStreamRule? _ruleForSource(List<CompiledStreamRule> rules, SourceItemRef source) =>
      rules.where((rule) => 'stream-rule:${rule.document.id}' == source.endpointId).firstOrNull;

  StreamIdentity? _playableIdentity(StreamIdentity identity) {
    if (identity.isolated || identity.conflicted || identity.revoked) {
      return null;
    }
    return identity;
  }

  int _mainCount(StreamPlayIntent intent) => intent.chapters.where((c) =>
      c.query.kind == StreamEpisodeKind.movie ||
      (!c.isNonMainFeature && c.query.kind == StreamEpisodeKind.episode)).length;

  List<PlaybackQueueEntry> _buildQueue(
    StreamPlayIntent intent,
    StreamPlayChapter selected,
    SourceItemRef source,
    LogicalEpisodeKey? local,
  ) {
    final count = _mainCount(intent);
    return List<PlaybackQueueEntry>.unmodifiable([
    for (final chapter in intent.chapters)
      if (chapter.episode == selected.episode)
        _queueEntry(chapter, intent.workId, mainCount: count, source: source, local: local)
      else
        _queueEntry(chapter, intent.workId, mainCount: count),
    ]);
  }

  PlaybackQueueEntry _queueEntry(StreamPlayChapter target, String workId, {required int mainCount, SourceItemRef? source, LogicalEpisodeKey? local}) {
    final authoritative = target.subjectEpisodeCount;
    if (authoritative != null && authoritative > 1) mainCount = authoritative;
    final seriesId = target.episode.resolvedSeriesId;
    final subjectId = _subjectId(target, workId);
    final structured = RegExp(r'^s([0-9]+)e([0-9]+)$', caseSensitive: false).firstMatch(target.episode.episodeKey);
    final season = target.seasonNumber ?? target.query.seasonNumber ?? int.tryParse(structured?[1] ?? '');
    final number = target.episodeNumber ?? target.query.episodeNumber ?? int.tryParse(structured?[2] ?? '');
    final seriesTitle = streamWorkTitle(target.seriesTitle) ??
        streamWorkTitle(target.originalTitle) ?? '';
    final episodeTitle = target.query.episodeTitle?.trim();
    final label = target.displayTitle.trim();
    final title = episodeTitle == null || episodeTitle.isEmpty
        ? (label.isEmpty ? target.episode.episodeKey : label)
        : episodeTitle;
    final item = MediaItem(
      id: source?.providerItemId ?? target.episode.episodeKey,
      providerId: source?.endpointId ?? 'stream-rule:queue',
      kind: MediaSourceKind.communityExtension,
      displayTitle: title,
      locator: encodeStreamRecentLocator(target.episode),
      metadata: Map.unmodifiable({
        'aliases': jsonEncode(target.query.aliases.map(streamWorkTitle).whereType<String>().toList()),
        'catalogComplete': target.catalogComplete.toString(),
        ...streamFeatureMetadata(
          movie: target.query.kind == StreamEpisodeKind.movie,
          special: target.query.kind == StreamEpisodeKind.special,
          single: mainCount <= 1 && target.query.singleFeature,
          mainCount: target.catalogComplete || mainCount > 1 || target.query.singleFeature ? mainCount : null,
        ),
        if (target.year case final year? when RegExp(r'^[1-9]\d{3}$').hasMatch(year)) 'year': year
        else if (target.subjectYear case final cached? when cached >= 1000 && cached <= 9999)
          'year': cached.toString(),
        'originalTitle': ?streamWorkTitle(target.originalTitle),
        if (season != null && season > 0) 'seasonNumber': '$season',
        if (target.seasonEpisodeNumber ?? target.query.seasonEpisodeNumber case final ordinal? when ordinal > 0)
          'seasonEpisodeNumber': '$ordinal',
        if (target.absoluteEpisodeNumber case final absolute? when absolute > 0) 'absoluteEpisodeNumber': '$absolute',
        if (target.query.kind != StreamEpisodeKind.episode || target.isNonMainFeature) 'nonMain': 'true',
        if (local != null) 'danmakuEpisodeKey': local.episodeKey,
      }),
      duration: target.duration,
      episodeIdentity: MediaEpisodeIdentity(
        episodeKey: target.episode.episodeKey,
        series: MediaIdentity(
          canonicalId: seriesId,
          title: seriesTitle,
          librarySeriesId: local?.resolvedSeriesId,
          bangumiId: subjectId,
          externalIds: Map.unmodifiable({if (subjectId != null) 'bangumi': '$subjectId'}),
        ),
        episodeIndex: number ?? 1,
        episodeNumber: number,
        episodeTitle: title,
      ),
    );
    return PlaybackQueueEntry(
      item: item,
      duration: target.duration,
      isNonMainFeatureOverride: target.isNonMainFeature,
      logicalEpisodeKey: target.episode,
      seasonNumber: season,
      episodeNumber: number,
      seriesDisplayTitle: seriesTitle,
      episodeDisplayTitle: title,
    );
  }

  @visibleForTesting
  static StreamEpisodeQuery confirmedQuery(StreamEpisodeQuery query, int? number) =>
      StreamEpisodeQuery(
        aliases: query.aliases, seasonNumber: query.seasonNumber, kind: query.kind,
        partNumber: query.partNumber,
        primaryTitle: query.primaryTitle,
        singleFeature: query.singleFeature,
        confirmedSpecialSort: query.confirmedSpecialSort,
        mergedEpisodeNumber: query.mergedEpisodeNumber,
        numberingConfirmed: true,
        episodeNumber: number,
        episodeTitle: query.episodeTitle, episodeTitleAliases: query.episodeTitleAliases,
        segmentPart: query.segmentPart, segmentNumber: query.segmentNumber, year: query.year,
      );

  static String failureMessage(StreamOpenResult result, {int? episodeNumber}) {
    final raw = result.failureHint?.trim();
    final depth = RegExp(r':iframe:([0-9]|1[0-6])$').firstMatch(raw ?? '')?[1] ??
        RegExp(r'已跟进 ([0-9]|1[0-6]) 层嵌套页').firstMatch(raw ?? '')?[1];
    final hint = depth == null || raw!.contains('已跟进') ? raw : '播放器位于第$depth层页面';
    final business = result.businessFailures.toSet();
    if (business.length > 1) business.remove(StreamOpenBusinessFailure.rejected);
    final page = depth == null ? '' : '（已跟进 $depth 层嵌套页）';
    final failure = result.primaryFailure;
    if (failure == StreamOpenShardFailure.outputTimeout) return '播放器输出超时，请重试';
    if (failure == StreamOpenShardFailure.outputInvalid) return '播放器输出异常，请重试或换源';
    if (failure == StreamOpenShardFailure.unloadBarrierFailed) return '播放器卸载失败，请重试';
    if (failure == StreamOpenShardFailure.leaseTransport) {
      return hint == null || hint.isEmpty ? '播放来源暂时不可用，请重试或换源' : '播放来源暂时不可用（$hint），请重试或换源';
    }
    if (failure == StreamOpenShardFailure.challengeRequired) {
      return '站点需要人机验证$page，请手动选源完成验证或切换其他来源';
    }
    if (failure == StreamOpenShardFailure.siteBlocked) return '站点拦截访问（403/503）$page，请切换其他来源';
    if (failure == StreamOpenShardFailure.totalTimeout) return depth == null ? '在线播放准备超时，请重试' : '在线播放准备超时（$hint），请重试';
    if (failure == StreamOpenShardFailure.resolveTimeout) {
      final reason = hint == null || hint.isEmpty ? '嗅探超时' : hint;
      return '在线播放准备超时（$reason），请重试';
    }
    if (failure == StreamOpenShardFailure.resolveTransport) {
      return hint == null || hint.isEmpty ? '媒体解析失败，请重试或换源' : '在线播放地址解析失败（$hint），请重试';
    }
    if (failure == StreamOpenShardFailure.probeTimeout) return '目录查询超时$page，请重试或换源';
    if (failure == StreamOpenShardFailure.probeTransport) return '搜索请求失败$page，来源暂时不可用';
    if (failure != null) return '在线播放失败$page，请重试或换源';
    if (!business.contains(StreamOpenBusinessFailure.unavailable) &&
        !business.contains(StreamOpenBusinessFailure.rejected)) {
      if (business.contains(StreamOpenBusinessFailure.wrongSeason) && !business.contains(StreamOpenBusinessFailure.wrongEpisode)) {
        return '仅找到其他季，请手动选择作品';
      }
      if (business.length == 1 && business.contains(StreamOpenBusinessFailure.wrongWork)) return '片源未收录该番';
      if (business.contains(StreamOpenBusinessFailure.wrongEpisode) ||
          business.contains(StreamOpenBusinessFailure.noQualifiedCandidate)) {
        return episodeNumber != null ? '片源中未匹配到第$episodeNumber集' : '片源中未找到匹配的当前章节';
      }
    }
    if (business.contains(StreamOpenBusinessFailure.authenticationRequired) ||
        business.contains(StreamOpenBusinessFailure.authenticationRefreshFailed)) {
      return '播放来源需要认证';
    }
    if (business.contains(StreamOpenBusinessFailure.crossVersionBlocked)) {
      return '当前版本无法安全继承播放进度';
    }
    if (business.contains(StreamOpenBusinessFailure.unavailable)) {
      return hint != null && hint.isNotEmpty ? hint : '站点拦截或来源暂时不可用（403/503）';
    }
    if (business.contains(StreamOpenBusinessFailure.rejected)) {
      return '来源暂时不可用，请重试或换源';
    }
    final total = result.stats.qualifiedAttempts;
    if (total > 0) {
      return hint == null || hint.isEmpty ? '在线播放准备失败，请重试' : '在线播放准备失败（$hint），请重试';
    }
    return '没有可用的在线播放来源，请检查规则与线路';
  }
}

Map<String, String> streamFeatureMetadata({
  required bool movie, required bool single, required int? mainCount, required bool special,
}) => {
  'isMovie': movie.toString(),
  'singleFeature': single.toString(),
  if (mainCount != null) 'mainEpisodeCount': mainCount.toString(),
  'isSpecial': special.toString(),
};

final class _PendingStreamHandoff {
  _PendingStreamHandoff({required this.attempt, required this.handoff, required this.rule, required this.onVerifiedPlayback});

  final int attempt;
  final StreamPlayOpenHandoff handoff;
  final CompiledStreamRule? rule;
  final Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)? onVerifiedPlayback;
  final Completer<bool> output = Completer<bool>();
  int? generation;
  int? startPositionMs;
  bool aborted = false;
  Future<void>? _releaseFuture;
  Future<void>? terminateFuture;
  final stopWait = Completer<void>();
  Timer? stopTimer;

  void finishStopWait() {
    stopTimer?.cancel();
    if (!stopWait.isCompleted) stopWait.complete();
  }

  void completeOutput(bool value) {
    if (!output.isCompleted) output.complete(value);
  }

  Future<void> releaseOnce() => _releaseFuture ??= _release();

  Future<void> _release() async {
    try {
      await handoff.release();
    } catch (_) {}
  }
}

final class _ActiveStreamPlayback {
  _ActiveStreamPlayback({
    required this.attempt,
    required this.generation,
    required this.release,
    required this.ruleId,
    required this.ruleVersion,
    required this.outputUri,
    required this.onVerifiedPlayback,
  });

  final int attempt;
  final int? generation;
  final Future<void> Function() release;
  final String? ruleId;
  final String? ruleVersion;
  final Uri? outputUri;
  final Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)? onVerifiedPlayback;
  bool confirmed = false;
  bool invalidated = false;
  Future<void>? _releaseFuture;

  Future<void> releaseOnce() => _releaseFuture ??= _release();

  Future<void> _release() async {
    try {
      await release();
    } catch (_) {}
  }
}
