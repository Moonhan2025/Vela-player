import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/stream_catalog_cache.dart';
import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_rule_adapter.dart' show CompiledStreamRule;
import '../../media/stream_rule_resolution.dart';
import '../../media/stream_source_health_store.dart';
import '../../media/webview_media_sniffer.dart';
import '../stream_discovery/play_models.dart';
import '../stream_next_episode_prefetcher.dart';
import '../stream_open_budget.dart';
import 'site_policy.dart';

@immutable
final class StreamPlayRequest extends StreamEpisodeProbeInput {
  StreamPlayRequest({
    required this.lifecycle,
    required Iterable<CompiledStreamRule> rules,
    required super.work,
    required super.episode,
    required this.open,
    super.manualRuleId,
    super.manualRoadName,
    super.manualRoadIndex,
    super.manualWorkKeyword,
    super.rememberedQueries,
    Map<CompiledStreamRule, String> ruleKeywords = const {},
    this.canConfirm,
    super.manualWorkIndex,
    super.manualWorkItem,
    super.onRoads,
    super.confirmedRuleId,
    this.onWinner,
    this.onRoadStart,
    this.preferredRuleId,
    this.elapsedBeforeOpen = Duration.zero,
    this.ruleSetRevision,
    this.deferPlayerAttempt = false,
    this.automatic = false,
    this.isPlaying = false,
    super.httpClient,
    super.transport,
    super.addressPolicy,
    super.resolveProxyForTesting,
    this.leaseFactory,
    this.evidence,
    this.recovery,
    this.confirmation,
    this.onFeedback,
    this.awaitUnloadBarrier,
    this.onCancel,
    StreamOpenBudgetConfig budgetConfig = const StreamOpenBudgetConfig(),
    super.clock,
    this.webViewSniffer,
    super.webViewTimeout,
    super.onWebViewChallengeRequired,
    super.httpRequestTimeout,
    this.onStartupTiming,
    this.onResolutionPhase,
    this.onProbeMatch,
    this.onSourceAttempt,
    this.onWebViewSessionEnded,
    this.healthStore,
    this.catalogCache,
    this.prefetcher,
    super.next,
  }) : ruleKeywords = Map.unmodifiable(ruleKeywords),
       originalRules = List.unmodifiable(rules),
       super(
         budgetConfig: singleAutomaticWebView(manualRuleId, rules)
             ? budgetConfig.forAutomaticWebView()
             : budgetConfig,
         rules: (manualRuleId?.trim().isNotEmpty ?? false)
             ? rules
             : (healthStore ?? StreamSourceHealthStore.shared).rank(rules, (r) => r.document.id, preferredRuleId: preferredRuleId),
       ) {
    final store = healthStore ?? StreamSourceHealthStore.shared;
    for (final rule in originalRules) {
      store.registerRuleName(rule.document.id, rule.document.name);
    }
  }

  final bool Function()? canConfirm;
  final Map<CompiledStreamRule, String> ruleKeywords;
  @override
  List<String> queriesFor(CompiledStreamRule rule) {
    final word = ruleKeywords[rule];
    return word == null ? super.queriesFor(rule) : [word];
  }

  final void Function(StreamEpisodeProbeMatch)? onWinner;
  final void Function(int roadIndex)? onRoadStart;
  final String? preferredRuleId, ruleSetRevision;
  final Duration elapsedBeforeOpen;
  final StreamOpenLifecycle lifecycle;
  final StreamPlayOpenCallback open;
  final bool deferPlayerAttempt;
  final bool automatic;
  final bool isPlaying;
  final StreamPlayLeaseFactory? leaseFactory;
  final StreamPlayEvidenceCallback? evidence;
  final StreamPlayRecoveryCallback? recovery;
  final StreamPlayConfirmCallback? confirmation;
  final StreamFeedbackCallback? onFeedback;
  final StreamUnloadBarrierCallback? awaitUnloadBarrier;
  final StreamPlayCancelCallback? onCancel;
  final StreamWebViewSniffer? webViewSniffer;
  final StreamStartupTimingCallback? onStartupTiming;
  final StreamResolutionTrace? onResolutionPhase;
  final void Function(StreamEpisodeProbeMatch)? onProbeMatch;
  final void Function(String name, int index, int total)? onSourceAttempt;
  final void Function(String sessionId)? onWebViewSessionEnded;
  final StreamSourceHealthStore? healthStore;
  final StreamCatalogCache? catalogCache;
  final List<CompiledStreamRule> originalRules;
  final StreamNextEpisodePrefetcher? prefetcher;
}

final class RuleCandidate extends StreamProbeSource {
  // Share only timing samples and short backoff within this catalog session.
  // The existing health store provides bounded, ten-sample median history.
  static final _times = Expando<StreamSourceHealthStore>();
  static final _cooldowns = Expando<Map<String, DateTime>>();
  late final StreamSourceHealthStore _frames;
  late final Map<String, DateTime> _until;
  late final String _scope;
  late final DateTime Function() _now;

  void bindHistory(Object catalog, String scope, DateTime Function()? clock) {
    _frames = _times[catalog] ??= StreamSourceHealthStore();
    _until = _cooldowns[catalog] ??= {};
    _scope = scope;
    _now = clock ?? DateTime.now;
  }

  String _roadKey(int index) => '$_scope/$index';

  int roadCost(int index, {required bool direct, required bool preferred}) {
    final key = _roadKey(index);
    final history = _frames.read(key);
    final median = history.attempts == 0 ? 2000 : history.medianMs.clamp(0, 18000);
    return median - (direct ? 1000 : 0) - (preferred ? 20000 : 0) +
        (_until[key]?.isAfter(_now()) == true ? 60000 : 0);
  }

  void coolRoad(int index) {
    final key = _roadKey(index);
    _until.remove(key);
    if (_until.length >= 512) _until.remove(_until.keys.first);
    _until[key] = _now().add(const Duration(minutes: 2));
  }

  void recordPlayback() {
    final key = _roadKey(match!.chapterSelection.roadIndex);
    _until.remove(key);
    if (frameAtMs != null && openedAtMs != null) {
      _frames.record(key, succeeded: true, elapsedMs: frameAtMs! - openedAtMs!);
    }
  }

  static const int maxInPlaceRetries = 1;
  final _inPlaceRetries = <int, int>{};

  bool consumeInPlaceRetry(int roadIndex) {
    final used = _inPlaceRetries[roadIndex] ?? 0;
    if (used >= maxInPlaceRetries) return false;
    _inPlaceRetries[roadIndex] = used + 1;
    return true;
  }

  void copyInPlaceRetriesFrom(RuleCandidate other) {
    _inPlaceRetries
      ..clear()
      ..addAll(other._inPlaceRetries);
  }

  bool _diagnosticVerificationUsed = false;
  bool claimVerification(StreamOpenBudgetConfig budget) {
    if (budget.roadPolicy != StreamRoadBudgetPolicy.diagnostic) return true;
    if (_diagnosticVerificationUsed) return false;
    _diagnosticVerificationUsed = true;
    return true;
  }

  final cancel = StreamRequestCancellation();
  final nativeTime = Stopwatch(), queueTime = Stopwatch();
  final watch = Stopwatch(), sniff = Stopwatch(), issue = Stopwatch();
  StreamOpenTaskControl? directory, resolution;
  bool catalogHit = false;
  final directories = <StreamProbeSource>[];
  StreamProbeSource? get catalogSource => directories.lastOrNull;
  bool headerCacheHit = false;
  String fastPath = 'none';
  int? frameAtMs, openedAtMs;
  final admitted = Completer<void>(), issued = Completer<void>();
  final failedMedia = <Uri>{};
  Uri? media;
  bool retry = false;
  bool get hasRemaining => match?.fallbackChapterSelections.isNotEmpty ?? false;
  LeaseOwnership? ownership;
  StreamEpisodeProbeMatch? match;
  PreparedStreamEpisode? cached;
  String? sniffCode;

  RuleCandidate(super.request, super.rule, this.candidate) {
    cancel.addListener(tls.clear);
  }
  final SourceItemRef candidate;
}

final class LeaseOwnership {
  LeaseOwnership(this._lease, {required this.onTransferredReleased, this.mediaRoute});

  final StreamRuleRoute? mediaRoute;

  final StreamPlayIssuedLease _lease;
  final void Function()? onTransferredReleased;
  bool _transferred = false;
  final released = Completer<void>();
  bool _released = false;
  bool _hookCalled = false;

  bool get transferred => _transferred;

  Future<void> release() {
    if (!_released) unawaited(_release());
    return released.future;
  }

  Future<void> _release() async {
    _released = true;
    try {
      await _lease.release();
    } catch (_) {}
    released.complete();
    _fireHookIfNeeded();
  }

  void transfer() {
    _transferred = true;
    if (_released) _fireHookIfNeeded();
  }

  void _fireHookIfNeeded() {
    if (!_transferred || _hookCalled) return;
    _hookCalled = true;
    onTransferredReleased?.call();
  }
}

final class ResolveFailure implements Exception, StreamResolveFailureHint {
  const ResolveFailure(this.status, {this.hint, this.leaseFailed = false});

  @override
  final bool leaseFailed;

  @override
  bool get timedOut => status == StreamRuleResolutionStatus.timeout;

  final StreamRuleResolutionStatus status;
  final String? hint;

  @override
  String get userHint => hint ?? '';

  @override
  String toString() => 'StreamPlayResolveFailure(${status.name})';
}

typedef AcquiredStreamPlay = ({
  StreamEpisodeProbeMatch match,
  RuleCandidate binding,
  StreamMediaLeaseGrant grant,
  StreamPlayIssuedLease issued,
  LeaseOwnership ownership,
});
