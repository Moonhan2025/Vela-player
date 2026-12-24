import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../quality/network_settings.dart';
import 'multi_source_playback_coordinator.dart';
import 'playback_orchestrator/stream_attempt.dart';
import 'playback_orchestrator/stream_handoff.dart';
import 'stream_discovery/session_models.dart';
import 'stream_play/index.dart';

export 'playback_orchestrator/stream_navigation.dart' show streamFeatureMetadata;
export 'stream_discovery/session_models.dart';
export 'stream_play/index.dart'
    show
        StreamPlayChapter,
        stripStreamSeasonBaseAlias,
        expandStreamSearchAliases,
        encodeStreamRuleSourceId,
        decodeStreamRuleSourceId,
        encodeStreamRoadRouteId,
        decodeStreamRoadRouteId,
        StreamPlayPhase,
        StreamPlayPhaseState;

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
  }) {
    int networkRevision() => _network.ruleNetworkRevision;
    _verification = StreamRuleVerification(
      currentAttempt: () => _delivery.attempt,
      disposed: () => _delivery.disposed,
      opening: () => _delivery.opening,
      reader: () => readEnabledRules ?? _delivery.navigation.requested?.readEnabledRules,
      reject: (message) => _delivery.reject(message),
      sniffer: webViewSniffer,
      timeout: webViewTimeout,
      onFeedback: onFeedback,
      onChallengeChanged: onWebViewChallengeChanged,
    );
    _delivery = StreamHandoff(
      coordinator: coordinator,
      networkRevision: networkRevision,
      reader: () => readEnabledRules,
      verification: _verification,
      prefetcher: prefetcher,
      abortUnconfirmedPlayback: abortUnconfirmedPlayback,
      discardDanmakuPreload: _discardDanmakuPreload,
      onPlayPhaseChanged: onPlayPhaseChanged,
    );
    _resolver = StreamResolveCoordinator(
      networkRevision: networkRevision,
      verification: _verification,
      prefetcher: prefetcher,
      httpClient: httpClient,
      leaseFactory: leaseFactory,
      transport: transport,
      addressPolicy: addressPolicy,
      budgetConfig: budgetConfig,
      clock: clock,
    );
    _attempt = StreamAttempt(
      delivery: _delivery,
      resolver: _resolver,
      revisionChanges: _network.revisionChanges,
      lookupLocalEpisode: _lookupLocalEpisode,
      preloadDanmaku: preloadDanmaku,
      preferredRuleForWork: preferredRuleForWork,
      skipNonMainFeatureOnAutoNext: skipNonMainFeatureOnAutoNext,
    );
    _network.listenable.addListener(_networkChanged);
  }

  final StreamNextEpisodePrefetcher? prefetcher;
  final Future<String?> Function(String)? preferredRuleForWork;
  Future<List<CompiledStreamRule>?> Function()? readEnabledRules;
  final bool Function()? skipNonMainFeatureOnAutoNext;
  final Future<LogicalEpisodeKey?> Function(StreamPlayChapter, int)? _lookupLocalEpisode;
  final VoidCallback? _discardDanmakuPreload;
  late final StreamRuleVerification _verification;
  late final StreamResolveCoordinator _resolver;
  late final StreamHandoff _delivery;
  late final StreamAttempt _attempt;

  final _network = VelaNetworkSettingsStore.instance;
  void _networkChanged() {
    _resolver.invalidate();
    prefetcher?.cancel();
    StreamCatalogCache.shared.invalidate();
    StreamRuleRoute.clear();
  }

  Map<String, List<StreamRuleChapterRoad>> get roads => _resolver.roads;
  ValueNotifier<StreamSessionResult?> get navigationResult => _delivery.navigation.navigationResult;
  ValueNotifier<WebViewChallengeEvent?> get challenge => _verification.challenge;
  StreamPlayIntent? get lastIntent => _delivery.navigation.lastIntent;
  StreamPlayIntent? get confirmedIntent => _delivery.navigation.confirmedIntent;
  bool get hasPendingOpen => _delivery.hasPendingOpen;
  bool get hasActivePlayback => _delivery.hasActivePlayback;
  int get attempt => _delivery.attempt;
  Duration get lastConfigDuration => _attempt.lastConfigDuration;
  Duration get lastSearchDuration => _attempt.lastSearchDuration;
  StreamOpenStats? get lastStats => _attempt.lastStats;
  WebViewChallengeEvent? get activeWebViewChallenge => _verification.activeWebViewChallenge;
  StreamPlayPhaseState? get activePlayPhase => _delivery.activePlayPhase;
  List<StreamStartupTimingRecord> get recentStartupDiagnostics => _attempt.recentStartupDiagnostics;
  StreamStartupTimingRecord? get lastStartupTiming => _attempt.lastStartupTiming;

  static Future<bool> verifyRule(CompiledStreamRule rule) => verifyStreamRule(rule);
  Future<void> openWebViewChallengeWindow() => _verification.openWebViewChallengeWindow();
  Future<void> hideWebViewChallengeWindow() => _verification.hideWebViewChallengeWindow();

  void dismissNavigationResult() => _delivery.navigation.dismissNavigationResult();
  Future<StreamSessionResult> play(StreamPlayIntent intent) => _attempt.play(intent);
  Future<StreamSessionResult> retryLast() => _attempt.retryLast();
  Future<StreamSessionResult> navigate(StreamPlayIntent intent) => _attempt.navigate(intent);
  Future<bool> openLogicalEpisode(LogicalEpisodeKey episode, {required bool automatic}) =>
      _attempt.openLogicalEpisode(episode, automatic: automatic);

  void cancelPending() => _delivery.cancelPending();
  Future<void> prepareForMediaOpen() => _delivery.prepareForMediaOpen();
  Future<void> onStreamGenerationAssigned(int generation, {int? startPositionMs}) =>
      _delivery.onStreamGenerationAssigned(generation, startPositionMs: startPositionMs);
  Future<void> whenVerifiedOutput(int generation, VoidCallback publish) =>
      _delivery.whenVerifiedOutput(generation, publish);
  void onBackendOpen(int generation) => _delivery.onBackendOpen(generation);
  Future<void> onVerifiedOutput(int generation) => _delivery.onVerifiedOutput(generation);
  Future<void> onPlaybackFailure(int generation) => _delivery.onPlaybackFailure(generation);
  Future<void> releaseForClose({required bool cancelPending, bool clearContext = true}) =>
      _delivery.releaseForClose(cancelPending: cancelPending, clearContext: clearContext);

  void dispose() => _delivery.dispose(() {
    readEnabledRules = null;
    _resolver.invalidate();
    _network.listenable.removeListener(_networkChanged);
  });

  @visibleForTesting
  static StreamEpisodeQuery confirmedQuery(StreamEpisodeQuery query, int? number) =>
      confirmedStreamQuery(query, number);

  static String failureMessage(StreamOpenResult result, {int? episodeNumber}) =>
      streamFailureMessage(result, episodeNumber: episodeNumber);
}
