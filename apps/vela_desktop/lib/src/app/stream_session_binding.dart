// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_transport.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import 'multi_source_playback_coordinator.dart';
import 'stream_open_budget.dart';
import 'stream_play_request.dart';

enum StreamSessionOutcome { opened, failed, cancelled, superseded, selectionRequired }

@immutable
final class StreamSessionResult {
  const StreamSessionResult({
    required this.outcome,
    this.message,
    this.openedSource,
    this.stats,
  });

  final StreamSessionOutcome outcome;
  final String? message;
  final SourceItemRef? openedSource;
  final StreamOpenStats? stats;

  bool get opened => outcome == StreamSessionOutcome.opened;
}

/// High-level inline loading phase exposed to [WorkDetailView] during online
/// stream startup so episode cards can show live progress without blocking UI.
enum StreamPlayPhase {
  matchingRoute('匹配线路'),
  sniffingStream('嗅探视频流'),
  openingStream('建立代理与缓冲');

  const StreamPlayPhase(this.label);
  final String label;
}

@immutable
final class StreamPlayPhaseState {
  const StreamPlayPhaseState({
    required this.workId,
    required this.chapterKey,
    required this.phase,
    required this.startedAt,
    this.subjectId,
    this.episodeNumber,
    this.detailLabel,
  });

  final String workId;
  final String chapterKey;
  final StreamPlayPhase phase;
  final DateTime startedAt;
  final int? subjectId;
  final int? episodeNumber;
  final String? detailLabel;

  String get label => phase.label;

  StreamPlayPhaseState copyWith({
    StreamPlayPhase? phase,
    String? detailLabel,
  }) => StreamPlayPhaseState(
    workId: workId,
    chapterKey: chapterKey,
    phase: phase ?? this.phase,
    startedAt: startedAt,
    subjectId: subjectId,
    episodeNumber: episodeNumber,
    detailLabel: detailLabel ?? this.detailLabel,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is StreamPlayPhaseState &&
          workId == other.workId &&
          chapterKey == other.chapterKey &&
          phase == other.phase &&
          startedAt == other.startedAt &&
          subjectId == other.subjectId &&
          episodeNumber == other.episodeNumber &&
          detailLabel == other.detailLabel;

  @override
  int get hashCode => Object.hash(
    workId,
    chapterKey,
    phase,
    startedAt,
    subjectId,
    episodeNumber,
    detailLabel,
  );
}

@immutable
final class StreamPlayChapter {
  const StreamPlayChapter({
    required this.episode,
    required this.query,
    required this.displayTitle,
    required this.seriesTitle,
    this.subjectId,
    this.resolveLocalEpisode,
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
  final Future<LogicalEpisodeKey?> Function()? resolveLocalEpisode;
  final int? seasonNumber;
  final int? episodeNumber;
  final bool isNonMainFeature;
  final Duration? duration;
}

@immutable
final class StreamPlayIntent {
  StreamPlayIntent({
    required this.workId,
    required List<StreamPlayChapter> chapters,
    required this.selectedEpisode,
    required List<CompiledStreamRule> rules,
    this.autoSelectSource = true,
    this.manualRuleId,
    this.manualRoadName,
    this.manualRoadIndex,
    this.manualWorkKeyword,
    this.manualWorkIndex,
    this.manualWorkItem,
    this.explicitNearbyAttempt = false,
    this.automatic = false,
    this.isPlaying = false,
    this.startPositionMs,
    this.onVerifiedPlayback,
    this.recentResumeGuard,
  }) : chapters = List<StreamPlayChapter>.unmodifiable(chapters),
       rules = List<CompiledStreamRule>.unmodifiable(rules);

  final String workId;
  final List<StreamPlayChapter> chapters;
  final LogicalEpisodeKey selectedEpisode;
  final List<CompiledStreamRule> rules;
  final bool autoSelectSource;
  final String? manualRuleId;
  final String? manualRoadName;
  final int? manualRoadIndex;
  final String? manualWorkKeyword;
  final int? manualWorkIndex;
  final StreamRuleSearchItem? manualWorkItem;
  final bool explicitNearbyAttempt;
  final bool automatic;
  final bool isPlaying;
  final int? startPositionMs;

  /// Called only after the backend reports real advancing output for the
  /// opened stream; never on open-request completion or handoff acceptance.
  final Future<void> Function(
    String ruleId,
    String ruleVersion,
    Uri outputUri,
  )? onVerifiedPlayback;

  /// Optional recent-entry guard evaluated against the resolved stream
  /// identity before handoff. Returning a non-empty message aborts the open.
  final Future<String?> Function(StreamIdentity identity)? recentResumeGuard;
}

const String kStreamRecentLocatorPrefix = 'vela-stream://';

bool isStreamRecentLocator(String locator) =>
    locator.startsWith(kStreamRecentLocatorPrefix);

String encodeStreamRecentLocator(LogicalEpisodeKey episode) =>
    '$kStreamRecentLocatorPrefix'
    '${Uri.encodeComponent(episode.resolvedSeriesId)}/'
    '${Uri.encodeComponent(episode.episodeKey)}';

({String seriesId, String episodeKey})? parseStreamRecentLocator(
  String locator,
) {
  if (!isStreamRecentLocator(locator)) return null;
  final rest = locator.substring(kStreamRecentLocatorPrefix.length);
  if (rest.isEmpty || rest.contains('?') || rest.contains('#')) return null;
  final split = rest.indexOf('/');
  if (split <= 0 || split >= rest.length - 1) return null;
  if (rest.indexOf('/', split + 1) >= 0) return null;
  try {
    final seriesId = Uri.decodeComponent(rest.substring(0, split)).trim();
    final episodeKey = Uri.decodeComponent(rest.substring(split + 1)).trim();
    if (!LogicalEpisodeKey.isValid(seriesId, episodeKey)) return null;
    return (seriesId: seriesId, episodeKey: episodeKey);
  } catch (_) {
    return null;
  }
}

final RegExp _streamSeasonSuffixPattern = RegExp(
  r'(?:[\(（\[【]\s*)?(?:第\s*[0-9零〇一二两三四五六七八九十百]+\s*[季期]|'
  r'[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)(?:\s*[\)）\]】])?\s*$',
  caseSensitive: false,
);

final RegExp _streamLatinSeasonSuffix = RegExp(
  r'^(?:[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)',
  caseSensitive: false,
);

bool _isStreamAsciiAlphaNumeric(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) ||
    (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
    (codeUnit >= 0x61 && codeUnit <= 0x7A);

/// Strips trailing season suffixes repeatedly while preserving ASCII word
/// boundaries. Shared with stream discovery/recent-resume alias expansion.
String? stripStreamSeasonBaseAlias(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  var working = trimmed;
  var stripped = false;
  while (true) {
    final match = _streamSeasonSuffixPattern.firstMatch(working);
    if (match == null) break;
    final before = working.substring(0, match.start);
    final token = match.group(0)!;
    final unprefixed = token.replaceFirst(RegExp(r'^[\(（\[【]\s*'), '');
    if (_streamLatinSeasonSuffix.hasMatch(unprefixed) &&
        before.isNotEmpty &&
        _isStreamAsciiAlphaNumeric(before.codeUnitAt(before.length - 1))) {
      break;
    }
    final next = before.trimRight();
    if (next.isEmpty || next == working) break;
    working = next;
    stripped = true;
  }
  return stripped ? working : null;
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
  for (final raw in values) {
    add(raw);
  }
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

String encodeStreamRoadRouteId(String roadName) =>
    'stream-road:${base64Url.encode(utf8.encode(roadName.trim()))}';

String? decodeStreamRoadRouteId(String? routeId) {
  if (routeId == null || !routeId.startsWith('stream-road:')) return null;
  try {
    final value = utf8.decode(
      base64Url.decode(base64Url.normalize(routeId.substring('stream-road:'.length))),
    ).trim();
    return value.isEmpty ? null : value;
  } catch (_) {
    return null;
  }
}

final class _PendingStreamHandoff {
  _PendingStreamHandoff({
    required this.attempt,
    required this.handoff,
    required this.rule,
    required this.onVerifiedPlayback,
  });

  final int attempt;
  final StreamPlayOpenHandoff handoff;
  final CompiledStreamRule? rule;
  final Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)?
  onVerifiedPlayback;
  final Completer<bool> output = Completer<bool>();
  int? generation;
  int? startPositionMs;
  bool aborted = false;
  Future<void>? _releaseFuture;
  Future<void>? terminateFuture;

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
  final Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)?
  onVerifiedPlayback;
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

/// Binds online stream open requests to the existing multi-source coordinator
/// and playback session. It never creates another controller, queue or store.
final class StreamSessionBinding {
  StreamSessionBinding({
    required MultiSourcePlaybackCoordinator coordinator,
    required void Function(String message) onFeedback,
    this.prefetcher,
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
    Future<void> Function(int generation, Duration timeout)?
    abortUnconfirmedPlayback,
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
       _activeAttemptBudget = budgetConfig,
       _clock = clock,
       _abortUnconfirmedPlayback = abortUnconfirmedPlayback,
       _webViewSniffer = webViewSniffer ?? MethodChannelWebViewSniffer(),
       _webViewTimeout = webViewTimeout,
       _onWebViewChallengeChanged = onWebViewChallengeChanged,
       _onPlayPhaseChanged = onPlayPhaseChanged;

  final StreamNextEpisodePrefetcher? prefetcher;
  final bool Function()? skipNonMainFeatureOnAutoNext;
  final MultiSourcePlaybackCoordinator _coordinator;
  final void Function(String message) _onFeedback;
  final Future<LogicalEpisodeKey?> Function(StreamPlayChapter, int)?
  _lookupLocalEpisode;
  final void Function(MediaItem, bool Function())? _preloadDanmaku;
  final VoidCallback? _discardDanmakuPreload;
  final StreamRuleHttpClient? _httpClient;
  final StreamPlayLeaseFactory? _leaseFactory;
  final StreamTransport? _transport;
  final StreamAddressPolicy _addressPolicy;
  final StreamOpenBudgetConfig _budgetConfig;
  StreamOpenBudgetConfig _activeAttemptBudget;
  final DateTime Function()? _clock;
  final Future<void> Function(int generation, Duration timeout)?
  _abortUnconfirmedPlayback;
  final StreamWebViewSniffer _webViewSniffer;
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
  StreamPlayIntent? _contextIntent;
  StreamOpenFeedbackPhase? _lastFeedbackPhase;
  String? _attemptRejectionMessage;
  WebViewChallengeEvent? _activeWebViewChallenge;
  int? _webViewChallengeAttempt;
  bool _webViewChallengeWindowShown = false;
  StreamPlayPhaseState? _activePlayPhase;
  static const int _maxStartupDiagnosticEntries = 20;
  final List<StreamStartupTimingRecord> _startupDiagnostics =
      <StreamStartupTimingRecord>[];

  StreamPlayIntent? get lastIntent => _lastIntent;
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
  List<StreamStartupTimingRecord> get recentStartupDiagnostics =>
      List<StreamStartupTimingRecord>.unmodifiable(_startupDiagnostics);
  StreamStartupTimingRecord? get lastStartupTiming =>
      _startupDiagnostics.isEmpty ? null : _startupDiagnostics.last;

  void _recordStartupTiming(StreamStartupTimingRecord record) {
    if (_disposed) return;
    _startupDiagnostics.add(record);
    if (_startupDiagnostics.length > _maxStartupDiagnosticEntries) {
      _startupDiagnostics.removeAt(0);
    }
  }

  Future<void> openWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    _webViewChallengeWindowShown = true;
    var shown = false;
    try {
      shown = await _webViewSniffer.showChallengeWindow(challenge.sessionId);
    } catch (_) {
      shown = false;
    }
    if (shown) return;
    if (_activeWebViewChallenge?.sessionId != challenge.sessionId) return;
    _onFeedback('验证窗口已失效或超时，请重新点击播放');
    _webViewChallengeWindowShown = false;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _onWebViewChallengeChanged?.call(null);
  }

  Future<void> hideWebViewChallengeWindow() async {
    final challenge = _activeWebViewChallenge;
    if (challenge == null) return;
    _webViewChallengeWindowShown = false;
    try {
      await _webViewSniffer.hideChallengeWindow(challenge.sessionId);
    } catch (_) {}
  }

  StreamOpenBudgetConfig _effectiveBudget(List<CompiledStreamRule> rules) {
    if (!rules.any((rule) => rule.requiresWebview)) return _budgetConfig;
    final resolveFloor = _webViewTimeout + const Duration(seconds: 15);
    final totalFloor = _webViewTimeout + const Duration(seconds: 30);
    const outputFloor = Duration(seconds: 18);
    return StreamOpenBudgetConfig(
      maxConcurrentProbes: _budgetConfig.maxConcurrentProbes,
      maxProbes: _budgetConfig.maxProbes,
      queryTimeout: _budgetConfig.queryTimeout > resolveFloor
          ? _budgetConfig.queryTimeout
          : resolveFloor,
      maxOpenAttempts: _budgetConfig.maxOpenAttempts,
      maxAuthRefreshes: _budgetConfig.maxAuthRefreshes,
      resolveTimeout: _budgetConfig.resolveTimeout > resolveFloor
          ? _budgetConfig.resolveTimeout
          : resolveFloor,
      outputTimeout: _budgetConfig.outputTimeout > outputFloor
          ? _budgetConfig.outputTimeout
          : outputFloor,
      totalTimeout: _budgetConfig.totalTimeout > totalFloor
          ? _budgetConfig.totalTimeout
          : totalFloor,
      feedbackDelay: _budgetConfig.feedbackDelay,
    );
  }

  void _handleWebViewChallenge(int attempt, WebViewChallengeEvent event) {
    if (_disposed || attempt != _attemptSeq || !_opening) return;
    _activeWebViewChallenge = event;
    _webViewChallengeAttempt = attempt;
    _webViewChallengeWindowShown = false;
    _onWebViewChallengeChanged?.call(event);
  }

  void _handleWebViewSessionEnded(String sessionId) {
    if (_disposed) return;
    final active = _activeWebViewChallenge;
    if (active == null || active.sessionId != sessionId) return;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    _onWebViewChallengeChanged?.call(null);
  }

  void _cancelActiveWebViewSession() {
    final challenge = _activeWebViewChallenge;
    final sniffer = _webViewSniffer;
    final shown = _webViewChallengeWindowShown;
    _activeWebViewChallenge = null;
    _webViewChallengeAttempt = null;
    _webViewChallengeWindowShown = false;
    if (challenge != null) {
      _onWebViewChallengeChanged?.call(null);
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

  Future<StreamSessionResult> play(StreamPlayIntent intent) async {
    if (_disposed) {
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.cancelled,
        message: '播放器已关闭',
      );
    }
    // Revoke the outgoing request before waiting for its lease. Another tap
    // during release owns the newer attempt even if this await finishes last.
    final attempt = _advanceAttempt();
    final previousPending = _pendingHandoff;
    _pendingHandoff = null;
    if (previousPending != null) {
      previousPending.completeOutput(false);
      await previousPending.releaseOnce();
      if (_disposed || attempt != _attemptSeq) {
        return const StreamSessionResult(
          outcome: StreamSessionOutcome.superseded,
        );
      }
    }
    if (_opening) {
      _lifecycle?.cancel();
      _coordinator.cancelPendingOpen();
    }
    _cancelActiveWebViewSession();

    _lastStats = null;
    _lastConfigDuration = Duration.zero;
    _lastSearchDuration = Duration.zero;
    _attemptRejectionMessage = null;
    _configWatch
      ..reset()
      ..start();
    _lastIntent = intent;
    final previousContext = _contextIntent;
    _contextIntent = intent;
    _lastFeedbackPhase = null;
    _opening = true;

    final chapter = _chapterFor(intent, intent.selectedEpisode);
    if (chapter == null) {
      _opening = false;
      _clearPlayPhase();
      if (_activePlayback == null && previousContext != null) {
        _contextIntent = previousContext;
      }
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.failed,
        message: '未找到对应的完整章节',
      );
    }
    final selection = _selectRules(intent);
    if (selection.failureOutcome != null) {
      _opening = false;
      _clearPlayPhase();
      if (_activePlayback == null && previousContext != null) {
        _contextIntent = previousContext;
      }
      return StreamSessionResult(
        outcome: selection.failureOutcome!,
        message: selection.failureMessage,
      );
    }
    final rules = selection.rules;
    final manualRuleId = selection.manualRuleId;
    final lifecycle = StreamOpenLifecycle();
    _lifecycle = lifecycle;
    final effectiveBudget = _effectiveBudget(rules);
    _activeAttemptBudget = effectiveBudget;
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
        (_opening ||
            (_activePlayback?.attempt == attempt &&
                _activePlayback?.invalidated == false));
    // The optional catalog projection is shared by the preload and handoff.
    // Network matching never blocks the media request or mutates the queue.
    Future<LogicalEpisodeKey?> prepare() async {
      LogicalEpisodeKey? local;
      try {
        final resolve = chapter.resolveLocalEpisode;
        final subject = _subjectId(chapter, intent.workId);
        if (resolve != null) {
          local = await resolve();
        } else if (subject != null) {
          local = await _lookupLocalEpisode?.call(chapter, subject);
        }
      } catch (_) {
        // No confirmed local mapping. Retain the online subject identity.
      }
      if (current()) {
        _preloadDanmaku?.call(
          _queueEntry(chapter, intent.workId, local: local).item,
          current,
        );
      }
      return local;
    }

    final projection = prepare();
    final skipExtras = skipNonMainFeatureOnAutoNext?.call() ?? true;
    final following = intent.chapters
        .skip(intent.chapters.indexOf(chapter) + 1)
        .where((candidate) => !skipExtras || !candidate.isNonMainFeature)
        .firstOrNull;
    final request = StreamPlayRequest(
      prefetcher: prefetcher,
      next: following == null
          ? null
          : (episode: following.episode, work: following.query),
      lifecycle: lifecycle,
      rules: rules,
      work: chapter.query,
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
      manualWorkKeyword: intent.manualWorkKeyword,
      manualWorkIndex: intent.manualWorkIndex,
      manualWorkItem: intent.manualWorkItem,
      automatic: intent.automatic,
      isPlaying: intent.isPlaying,
      httpClient: _httpClient,
      transport: _transport,
      addressPolicy: _addressPolicy,
      leaseFactory: _leaseFactory,
      onFeedback: (feedback) => _handleFeedback(attempt, feedback),
      awaitUnloadBarrier: _handleUnloadBarrier,
      onCancel: _handleOpenCancel,
      budgetConfig: effectiveBudget,
      clock: _clock,
      webViewSniffer: _SessionAwareWebViewSniffer(
        _webViewSniffer,
        _handleWebViewSessionEnded,
      ),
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
      result = await openStreamPlayRequest(request);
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
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.failed,
        message: '在线播放准备失败，请重试',
      );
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
      if (result.outcome == StreamOpenOutcome.cancelled &&
          _cancelledAttempt == attempt) {
        return StreamSessionResult(
          outcome: StreamSessionOutcome.cancelled,
          stats: result.stats,
        );
      }
      return StreamSessionResult(
        outcome: StreamSessionOutcome.superseded,
        stats: result.stats,
      );
    }
    _opening = false;
    _lastFeedbackPhase = null;
    _clearPlayPhase();
    if (identical(_lifecycle, lifecycle)) _lifecycle = null;

    final outcome = switch (result.outcome) {
      StreamOpenOutcome.opened => StreamSessionOutcome.opened,
      StreamOpenOutcome.cancelled => StreamSessionOutcome.cancelled,
      StreamOpenOutcome.superseded => StreamSessionOutcome.superseded,
      StreamOpenOutcome.failed => StreamSessionOutcome.failed,
    };
    if (outcome != StreamSessionOutcome.opened) {
      _discardDanmakuPreload?.call();
      if (_activePlayback == null && previousContext != null) {
        _contextIntent = previousContext;
      }
      return StreamSessionResult(
        outcome: outcome,
        message: outcome == StreamSessionOutcome.failed
            ? (_attemptRejectionMessage ??
                  _failureMessage(
                    result,
                    episodeNumber: chapter.episodeNumber,
                  ))
            : null,
        openedSource: result.openedSource,
        stats: result.stats,
      );
    }
    return StreamSessionResult(
      outcome: StreamSessionOutcome.opened,
      openedSource: result.openedSource,
      stats: result.stats,
    );
  }

  Future<StreamSessionResult> retryLast() {
    final intent = _lastIntent;
    if (intent == null) {
      return Future<StreamSessionResult>.value(
        const StreamSessionResult(
          outcome: StreamSessionOutcome.failed,
          message: '没有可重试的在线播放',
        ),
      );
    }
    return play(intent);
  }

  void cancelPending() {
    if (_disposed) return;
    prefetcher?.cancel();
    _cancelActiveWebViewSession();
    _cancelledAttempt = _attemptSeq;
    _advanceAttempt();
    final pending = _pendingHandoff;
    if (pending != null) {
      pending.aborted = true;
      pending.completeOutput(false);
      unawaited(
        _terminatePending(
          pending,
          stopBackend: pending.generation != null,
        ).whenComplete(() {
          if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
        }),
      );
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
    if (!ownHandoff) {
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
      _contextIntent = null;
    }
  }

  Future<void> onStreamGenerationAssigned(
    int generation, {
    int? startPositionMs,
  }) async {
    if (_activeWebViewChallenge != null) {
      _cancelActiveWebViewSession();
    }
    final pending = _pendingHandoff;
    if (_disposed || pending == null || pending.attempt != _attemptSeq) return;
    pending.generation = generation;
    pending.startPositionMs = startPositionMs;
    if (_activePlayback?.attempt == pending.attempt &&
        _activePlayback?.generation == generation) {
      return;
    }
    final previous = _activePlayback;
    if (previous != null) {
      previous.invalidated = true;
      _activePlayback = null;
      await previous.releaseOnce();
    }
    if (_disposed ||
        pending.attempt != _attemptSeq ||
        pending.aborted ||
        !identical(_pendingHandoff, pending)) {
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
      if (pending == null ||
          pending.generation != generation ||
          !await pending.output.future) {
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
    if (pending != null &&
        (pending.attempt != active.attempt ||
            pending.generation != generation ||
            pending.aborted)) {
      return;
    }
    active.confirmed = true;
    pending?.completeOutput(true);
    final ruleId = active.ruleId;
    final ruleVersion = active.ruleVersion;
    final outputUri = active.outputUri;
    final callback = active.onVerifiedPlayback;
    if (ruleId == null ||
        ruleVersion == null ||
        outputUri == null ||
        callback == null) {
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

  Future<void> releaseForClose({
    required bool cancelPending,
    bool clearContext = true,
  }) async {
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
      _contextIntent = null;
      _lastIntent = null;
    }
  }

  Future<bool> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    required bool automatic,
  }) async {
    final context = _contextIntent;
    if (_disposed || context == null) return false;
    final chapter = _chapterFor(context, episode);
    if (chapter == null) return false;
    final next = StreamPlayIntent(
      workId: context.workId,
      chapters: context.chapters,
      selectedEpisode: episode,
      rules: context.rules,
      autoSelectSource: context.autoSelectSource,
      manualRuleId: context.manualRuleId,
      manualRoadName: context.manualRoadName,
      manualRoadIndex: context.manualRoadIndex,
      explicitNearbyAttempt: false,
      automatic: automatic,
      isPlaying: false,
      startPositionMs: null,
      onVerifiedPlayback: context.onVerifiedPlayback,
      recentResumeGuard: context.recentResumeGuard,
    );
    await play(next);
    return true;
  }

  void dispose() {
    if (_disposed) return;
    if (_activePlayPhase != null) {
      _activePlayPhase = null;
      _onPlayPhaseChanged?.call(null);
    }
    _disposed = true;
    prefetcher?.dispose();
    _cancelActiveWebViewSession();
    _advanceAttempt();
    final pending = _pendingHandoff;
    _pendingHandoff = null;
    if (pending != null) {
      pending.aborted = true;
      pending.completeOutput(false);
      unawaited(pending.releaseOnce());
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
    _contextIntent = null;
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
    if (_disposed || attempt != _attemptSeq) {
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
    final rule = _ruleForSource(rules, handoff.source);
    final pending = _PendingStreamHandoff(
      attempt: attempt,
      handoff: handoff,
      rule: rule,
      onVerifiedPlayback: intent.onVerifiedPlayback,
    );
    _pendingHandoff = pending;
    final currentPhase = _activePlayPhase;
    if (currentPhase != null && attempt == _attemptSeq) {
      _publishPlayPhase(
        currentPhase.copyWith(phase: StreamPlayPhase.openingStream),
      );
    }
    final queue = _buildQueue(intent, chapter, handoff.source, local);
    MultiSourcePlaybackResult result;
    try {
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
      if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
      _invalidateActiveFor(pending);
      await _terminatePending(
        pending,
        stopBackend: pending.generation != null,
      );
      return false;
    }
    if (!identical(_pendingHandoff, pending) ||
        _disposed ||
        attempt != _attemptSeq ||
        pending.aborted ||
        !result.succeeded) {
      if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
      _invalidateActiveFor(pending);
      await _terminatePending(
        pending,
        stopBackend: result.succeeded && pending.generation != null,
      );
      return false;
    }
    final remaining = _remainingAttemptBudget();
    final waitLimit = remaining < _activeAttemptBudget.outputTimeout
        ? remaining
        : _activeAttemptBudget.outputTimeout;
    var confirmed = false;
    if (pending.generation != null && waitLimit > Duration.zero) {
      try {
        confirmed = await pending.output.future.timeout(
          waitLimit,
          onTimeout: () => false,
        );
      } catch (_) {
        confirmed = false;
      }
    }
    if (!confirmed ||
        pending.aborted ||
        _disposed ||
        attempt != _attemptSeq ||
        !identical(_pendingHandoff, pending)) {
      pending.aborted = true;
      pending.completeOutput(false);
      if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
      _invalidateActiveFor(pending);
      await _terminatePending(
        pending,
        stopBackend: pending.generation != null,
      );
      return false;
    }
    final active = _activePlayback;
    if (active == null ||
        active.attempt != pending.attempt ||
        active.generation != pending.generation ||
        active.invalidated) {
      if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
      _invalidateActiveFor(pending);
      await _terminatePending(
        pending,
        stopBackend: pending.generation != null,
      );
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
    if (active != null && active.attempt == pending.attempt) {
      active.invalidated = true;
    }
  }

  Duration _remainingAttemptBudget() {
    if (!_attemptWatch.isRunning) return Duration.zero;
    final remaining = _activeAttemptBudget.totalTimeout - _attemptWatch.elapsed;
    return remaining.isNegative ? Duration.zero : remaining;
  }

  Future<void> _terminatePending(
    _PendingStreamHandoff pending, {
    required bool stopBackend,
  }) {
    final existing = pending.terminateFuture;
    if (existing != null) return existing;
    _terminatingHandoff = pending;
    final future = _runTerminatePending(pending, stopBackend: stopBackend);
    pending.terminateFuture = future;
    return future;
  }

  Future<void> _runTerminatePending(
    _PendingStreamHandoff pending, {
    required bool stopBackend,
  }) async {
    pending.aborted = true;
    pending.completeOutput(false);
    final active = _activePlayback;
    final matchingActive =
        active != null && active.attempt == pending.attempt ? active : null;
    if (matchingActive != null) matchingActive.invalidated = true;
    final generation = pending.generation;
    final abort = _abortUnconfirmedPlayback;
    final remaining = _remainingAttemptBudget();
    if (stopBackend &&
        generation != null &&
        abort != null &&
        !_disposed &&
        remaining > Duration.zero) {
      try {
        await abort(generation, remaining);
      } catch (_) {}
    }
    final current = _activePlayback;
    if (current != null && current.attempt == pending.attempt) {
      _activePlayback = null;
    }
    if (matchingActive != null) await matchingActive.releaseOnce();
    await pending.releaseOnce();
    if (identical(_pendingHandoff, pending)) _pendingHandoff = null;
    if (identical(_terminatingHandoff, pending)) _terminatingHandoff = null;
  }

  Future<void> _handleUnloadBarrier(SourceItemRef candidate) async {
    final pending = _pendingHandoff ?? _terminatingHandoff;
    if (pending == null || _disposed) return;
    if (pending.handoff.source.key != candidate.key &&
        pending.handoff.source.endpointId != candidate.endpointId) {
      return;
    }
    final activeTermination = pending.terminateFuture;
    if (activeTermination != null) {
      await activeTermination;
      return;
    }
    pending.aborted = true;
    pending.completeOutput(false);
    _invalidateActiveFor(pending);
    await _terminatePending(
      pending,
      stopBackend: pending.generation != null,
    );
  }

  void _handleOpenCancel(SourceItemRef candidate) {
    final pending = _pendingHandoff;
    if (pending == null || _disposed) return;
    if (pending.handoff.source.key != candidate.key &&
        pending.handoff.source.endpointId != candidate.endpointId) {
      return;
    }
    pending.aborted = true;
    pending.completeOutput(false);
    _invalidateActiveFor(pending);
  }

  ({
    List<CompiledStreamRule> rules,
    String? manualRuleId,
    StreamSessionOutcome? failureOutcome,
    String? failureMessage,
  })
  _selectRules(StreamPlayIntent intent) {
    final available = <CompiledStreamRule>[
      for (final rule in intent.rules)
        if (rule.compatible &&
            (rule.playReady || rule.requiresWebview))
          rule,
    ];
    final manual = intent.manualRuleId?.trim();
    if (manual != null && manual.isNotEmpty) {
      CompiledStreamRule? selected;
      for (final rule in intent.rules) {
        if (rule.document.id == manual) {
          selected = rule;
          break;
        }
      }
      if (selected == null ||
          !selected.compatible ||
          (!selected.playReady && !selected.requiresWebview)) {
        return (
          rules: const <CompiledStreamRule>[],
          manualRuleId: null,
          failureOutcome: StreamSessionOutcome.failed,
          failureMessage: '手选的播放来源不可用，请重新选择',
        );
      }
      return (
        rules: <CompiledStreamRule>[selected],
        manualRuleId: manual,
        failureOutcome: null,
        failureMessage: null,
      );
    }
    if (!intent.autoSelectSource) {
      return (
        rules: const <CompiledStreamRule>[],
        manualRuleId: null,
        failureOutcome: StreamSessionOutcome.selectionRequired,
        failureMessage: '请选择播放来源',
      );
    }
    if (available.isEmpty) {
      return (
        rules: const <CompiledStreamRule>[],
        manualRuleId: null,
        failureOutcome: StreamSessionOutcome.failed,
        failureMessage: '没有可用的在线播放来源，请先在播放来源设置中启用规则',
      );
    }
    return (
      rules: available,
      manualRuleId: null,
      failureOutcome: null,
      failureMessage: null,
    );
  }

  StreamPlayChapter? _chapterFor(
    StreamPlayIntent intent,
    LogicalEpisodeKey episode,
  ) {
    for (final chapter in intent.chapters) {
      if (chapter.episode == episode) return chapter;
    }
    return null;
  }

  CompiledStreamRule? _ruleForSource(
    List<CompiledStreamRule> rules,
    SourceItemRef source,
  ) {
    const prefix = 'stream-rule:';
    final endpointId = source.endpointId;
    if (!endpointId.startsWith(prefix)) return null;
    final id = endpointId.substring(prefix.length);
    for (final rule in rules) {
      if (rule.document.id == id) return rule;
    }
    return null;
  }

  StreamIdentity? _playableIdentity(StreamIdentity identity) {
    if (identity.isolated || identity.conflicted || identity.revoked) {
      return null;
    }
    return identity;
  }

  List<PlaybackQueueEntry> _buildQueue(
    StreamPlayIntent intent,
    StreamPlayChapter selected,
    SourceItemRef source,
    LogicalEpisodeKey? local,
  ) => List<PlaybackQueueEntry>.unmodifiable([
    for (final chapter in intent.chapters)
      if (chapter.episode == selected.episode)
        _queueEntry(chapter, intent.workId, source: source, local: local)
      else
        _queueEntry(chapter, intent.workId),
  ]);

  PlaybackQueueEntry _queueEntry(
    StreamPlayChapter target,
    String workId, {
    SourceItemRef? source,
    LogicalEpisodeKey? local,
  }) {
    final seriesId = target.episode.resolvedSeriesId;
    final subjectId = _subjectId(target, workId);
    final structured = RegExp(
      r'^s([0-9]+)e([0-9]+)$',
      caseSensitive: false,
    ).firstMatch(target.episode.episodeKey);
    final season =
        target.seasonNumber ??
        target.query.seasonNumber ??
        int.tryParse(structured?[1] ?? '');
    final number =
        target.episodeNumber ??
        target.query.episodeNumber ??
        int.tryParse(structured?[2] ?? '');
    final seriesTitle = target.seriesTitle.trim().isNotEmpty
        ? target.seriesTitle.trim()
        : target.displayTitle.trim();
    final title = target.displayTitle.trim().isNotEmpty
        ? target.displayTitle.trim()
        : target.episode.episodeKey;
    final item = MediaItem(
      id: source?.providerItemId ?? target.episode.episodeKey,
      providerId: source?.endpointId ?? 'stream-rule:queue',
      kind: MediaSourceKind.communityExtension,
      displayTitle: title,
      locator: encodeStreamRecentLocator(target.episode),
      metadata: Map.unmodifiable({
        'aliases': jsonEncode(target.query.aliases),
        if (season != null) 'seasonNumber': '$season',
        if (target.query.seasonEpisodeNumber case final ordinal?)
          'seasonEpisodeNumber': '$ordinal',
        if (target.query.kind != StreamEpisodeKind.episode ||
            target.isNonMainFeature)
          'nonMain': 'true',
        if (local != null) 'danmakuEpisodeKey': local.episodeKey,
      }),
      duration: target.duration,
      episodeIdentity: MediaEpisodeIdentity(
        episodeKey: target.episode.episodeKey,
        series: MediaIdentity(
          canonicalId: seriesId,
          title: seriesTitle.isEmpty ? title : seriesTitle,
          librarySeriesId: local?.resolvedSeriesId,
          bangumiId: subjectId,
          externalIds: Map.unmodifiable({
            if (subjectId != null) 'bangumi': '$subjectId',
          }),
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

  String _failureMessage(StreamOpenResult result, {int? episodeNumber}) {
    final hint = result.failureHint?.trim();
    final business = result.businessFailures;
    if (business.contains(StreamOpenBusinessFailure.wrongWork) ||
        business.contains(StreamOpenBusinessFailure.wrongSeason)) {
      return '片源未收录该番';
    }
    if (business.contains(StreamOpenBusinessFailure.wrongEpisode) ||
        business.contains(StreamOpenBusinessFailure.noQualifiedCandidate)) {
      return episodeNumber != null
          ? '片源中未匹配到第$episodeNumber集'
          : '片源中未找到匹配的当前章节';
    }
    if (business.contains(StreamOpenBusinessFailure.authenticationRequired) ||
        business.contains(StreamOpenBusinessFailure.authenticationRefreshFailed)) {
      return '播放来源需要认证';
    }
    if (business.contains(StreamOpenBusinessFailure.crossVersionBlocked)) {
      return '当前版本无法安全继承播放进度';
    }
    if (business.contains(StreamOpenBusinessFailure.rejected)) {
      return '播放规则不可用或版本不兼容';
    }
    if (business.contains(StreamOpenBusinessFailure.unavailable)) {
      return hint != null && hint.isNotEmpty
          ? hint
          : '站点拦截或来源暂时不可用（403/503）';
    }
    final shards = result.shardFailures;
    if (shards.contains(StreamOpenShardFailure.totalTimeout) ||
        shards.contains(StreamOpenShardFailure.probeTimeout) ||
        shards.contains(StreamOpenShardFailure.resolveTimeout) ||
        shards.contains(StreamOpenShardFailure.outputTimeout)) {
      final stage = hint == null || hint.isEmpty ? '嗅探超时' : hint;
      return '在线播放准备超时（$stage），请重试';
    }
    if (shards.contains(StreamOpenShardFailure.outputInvalid) ||
        shards.contains(StreamOpenShardFailure.probeTransport) ||
        shards.contains(StreamOpenShardFailure.resolveTransport)) {
      final stage = hint == null || hint.isEmpty
          ? switch (shards) {
              final set when set.contains(StreamOpenShardFailure.probeTransport) =>
                '搜索请求失败',
              final set when set.contains(StreamOpenShardFailure.outputInvalid) =>
                '播放器输出异常',
              _ => '媒体解析失败',
            }
          : hint;
      return '在线播放地址解析失败（$stage），请重试';
    }
    final total = result.stats.qualifiedAttempts;
    if (total > 0) {
      return hint == null || hint.isEmpty
          ? '在线播放准备失败，请重试'
          : '在线播放准备失败（$hint），请重试';
    }
    return '没有可用的在线播放来源，请检查规则与线路';
  }
}

final class _SessionAwareWebViewSniffer extends StreamWebViewSniffer {
  _SessionAwareWebViewSniffer(this._inner, this._onSessionEnded);

  final StreamWebViewSniffer _inner;
  final void Function(String sessionId) _onSessionEnded;

  @override
  Stream<WebViewChallengeEvent> get challengeRequired =>
      _inner.challengeRequired;

  @override
  Stream<String> get challengeWindowClosed => _inner.challengeWindowClosed;

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    try {
      return await _inner.sniff(request);
    } finally {
      _onSessionEnded(request.sessionId);
    }
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    try {
      return await _inner.capturePage(request);
    } finally {
      _onSessionEnded(request.sessionId);
    }
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) =>
      _inner.showChallengeWindow(sessionId);

  @override
  Future<void> hideChallengeWindow(String sessionId) =>
      _inner.hideChallengeWindow(sessionId);

  @override
  Future<void> cancelSession(String sessionId) =>
      _inner.cancelSession(sessionId);
}
