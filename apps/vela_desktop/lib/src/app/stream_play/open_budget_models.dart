import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

enum StreamOpenOutcome { opened, failed, cancelled, superseded }

enum StreamOpenBusinessFailure {
  selectionRequired,
  wrongWork,
  wrongSeason,
  wrongEpisode,
  authenticationRequired,
  authenticationRefreshFailed,
  unavailable,
  rejected,
  noQualifiedCandidate,
  crossVersionBlocked,
}

enum StreamOpenShardFailure {
  challengeRequired,
  siteBlocked,
  probeTransport,
  probeTimeout,
  resolveTransport,
  leaseTransport,
  resolveTimeout,
  outputTimeout,
  outputInvalid,
  totalTimeout,
  unloadBarrierFailed,
  unexpected,
}

enum StreamRoadBudgetPolicy { balanced, diagnostic }

enum StreamOpenFeedbackPhase { querying, resolving, opening }

@immutable
final class StreamOpenBudgetConfig {
  const StreamOpenBudgetConfig({
    this.roadPolicy = StreamRoadBudgetPolicy.balanced,
    this.maxConcurrentProbes = 6,
    this.maxProbes,
    this.maxConcurrentResolves = 2,
    this.maxDirectoryRequests = 256,
    this.queryTimeout = const Duration(seconds: 12),
    this.maxOpenAttempts = 3,
    this.maxAuthRefreshes = 1,
    this.resolveTimeout = const Duration(seconds: 10),
    this.outputTimeout = const Duration(seconds: 18),
    this.totalTimeout = const Duration(seconds: 30),
    this.feedbackDelay = const Duration(seconds: 2),
  }) : assert(maxConcurrentProbes > 0),
       assert(maxProbes == null || maxProbes > 0),
       assert(maxDirectoryRequests > 0),
       assert(maxConcurrentResolves > 0 && maxConcurrentResolves <= 2),
       assert(maxOpenAttempts > 0 && maxOpenAttempts <= 3),
       assert(maxAuthRefreshes >= 0 && maxAuthRefreshes <= 1);

  static const diagnosticRoadActiveBudget = Duration(seconds: 5);
  static const diagnosticResolveLimit = Duration(seconds: 10);
  static const diagnosticTotalLimit = Duration(seconds: 30);
  final StreamRoadBudgetPolicy roadPolicy;
  final int maxConcurrentProbes;
  final int? maxProbes;
  final int maxConcurrentResolves, maxDirectoryRequests;
  final Duration queryTimeout;
  final int maxOpenAttempts;
  final int maxAuthRefreshes;
  final Duration resolveTimeout;
  final Duration outputTimeout;
  final Duration totalTimeout;
  final Duration feedbackDelay;

  static const webViewRaceDelay = Duration(milliseconds: 1200);

  Duration roadBudget({
    required Duration remaining,
    required int remainingRoads,
    required bool manual,
  }) {
    if (remaining <= Duration.zero) return Duration.zero;
    if (manual || remainingRoads <= 1) return remaining;
    if (roadPolicy == StreamRoadBudgetPolicy.diagnostic) {
      return remaining < diagnosticRoadActiveBudget ? remaining : diagnosticRoadActiveBudget;
    }
    const floor = Duration(seconds: 2);
    final share = remaining ~/ remainingRoads;
    final slice = share < floor ? floor : share;
    return slice < remaining ? slice : remaining;
  }

  Duration staticPageBudget(Duration? requested, bool reserveBrowser) {
    final share = resolveTimeout ~/ 4;
    final slice = reserveBrowser ? (share < webViewRaceDelay ? share : webViewRaceDelay) : resolveTimeout;
    final limit = requested == null || requested > slice ? slice : requested;
    return limit > Duration.zero ? limit : const Duration(microseconds: 1);
  }

  StreamOpenBudgetConfig forAutomaticWebView() {
    const normal = StreamOpenBudgetConfig();
    Duration cap(Duration value, Duration limit) => value > limit ? limit : value;
    return StreamOpenBudgetConfig(
      roadPolicy: roadPolicy,
      maxConcurrentProbes: maxConcurrentProbes,
      maxProbes: maxProbes,
      maxConcurrentResolves: maxConcurrentResolves,
      maxDirectoryRequests: maxDirectoryRequests,
      maxOpenAttempts: maxOpenAttempts,
      maxAuthRefreshes: maxAuthRefreshes,
      feedbackDelay: feedbackDelay,
      outputTimeout: outputTimeout,
      queryTimeout: cap(queryTimeout, normal.queryTimeout),
      resolveTimeout: cap(resolveTimeout, normal.resolveTimeout),
      totalTimeout: cap(totalTimeout, normal.totalTimeout),
    );
  }
}

@immutable
final class StreamOpenStats {
  const StreamOpenStats({
    required this.configuredCandidates,
    required this.selectableCandidates,
    required this.queriedCandidates,
    this.completedProbes = 0,
    this.startedProbes = 0,
    this.directoryRequests = 0,
    required this.qualifiedCandidates,
    required this.qualifiedAttempts,
    required this.openAttempts,
    required this.authRefreshes,
    required this.businessFailures,
    required this.shardFailures,
  });

  final int configuredCandidates;
  final int selectableCandidates;
  final int queriedCandidates;
  final int completedProbes, startedProbes, directoryRequests;
  int get unattemptedCandidates => (selectableCandidates - startedProbes).clamp(0, selectableCandidates);
  int get unfinishedCandidates => startedProbes - completedProbes;
  int get failedProbes => completedProbes - qualifiedCandidates;
  final int qualifiedCandidates;
  final int qualifiedAttempts;
  final int openAttempts;
  final int authRefreshes;
  final int businessFailures;
  final int shardFailures;
}

@immutable
final class StreamOpenFeedback {
  const StreamOpenFeedback({required this.phase, required this.stats});

  final StreamOpenFeedbackPhase phase;
  final StreamOpenStats stats;
}

@immutable
final class StreamProbeResult {
  const StreamProbeResult._({this.matched = false, this.businessFailure, this.shardFailure});

  const StreamProbeResult.matched() : this._(matched: true);
  const StreamProbeResult.wrongWork() : this._(businessFailure: StreamOpenBusinessFailure.wrongWork);
  const StreamProbeResult.wrongSeason() : this._(businessFailure: StreamOpenBusinessFailure.wrongSeason);
  const StreamProbeResult.wrongEpisode() : this._(businessFailure: StreamOpenBusinessFailure.wrongEpisode);
  const StreamProbeResult.business(StreamOpenBusinessFailure failure) : this._(businessFailure: failure);
  const StreamProbeResult.shard(StreamOpenShardFailure failure) : this._(shardFailure: failure);

  final bool matched;
  final StreamOpenBusinessFailure? businessFailure;
  final StreamOpenShardFailure? shardFailure;
}

@immutable
final class StreamResolvedRequest {
  const StreamResolvedRequest({required this.sourceKey, this.payload});

  final SourceItemKey sourceKey;
  final Object? payload;
}

enum StreamOpenAttemptKind { opened, authRequired, businessFailure, shardFailure }

@immutable
final class StreamOpenAttemptResult {
  const StreamOpenAttemptResult._(this.kind, {this.businessFailure, this.shardFailure});

  const StreamOpenAttemptResult.opened() : this._(StreamOpenAttemptKind.opened);
  const StreamOpenAttemptResult.authRequired() : this._(StreamOpenAttemptKind.authRequired);
  const StreamOpenAttemptResult.business(StreamOpenBusinessFailure failure)
    : this._(StreamOpenAttemptKind.businessFailure, businessFailure: failure);
  const StreamOpenAttemptResult.shard(StreamOpenShardFailure failure)
    : this._(StreamOpenAttemptKind.shardFailure, shardFailure: failure);

  final StreamOpenAttemptKind kind;
  final StreamOpenBusinessFailure? businessFailure;
  final StreamOpenShardFailure? shardFailure;
}

@immutable
final class StreamOpenResult {
  const StreamOpenResult({
    required this.outcome,
    required this.stats,
    this.openedSource,
    this.businessFailures = const <StreamOpenBusinessFailure>{},
    this.shardFailures = const <StreamOpenShardFailure>{},
    this.failureHint,
  });

  final StreamOpenOutcome outcome;
  final StreamOpenStats stats;
  final SourceItemRef? openedSource;
  final Set<StreamOpenBusinessFailure> businessFailures;
  final Set<StreamOpenShardFailure> shardFailures;
  final String? failureHint;

  bool get opened => outcome == StreamOpenOutcome.opened;
}

/// Optional user-safe failure detail carried by thrown resolve/open errors.
abstract interface class StreamOpenFailureHint {
  String get userHint;
}

abstract interface class StreamResolveFailureHint implements StreamOpenFailureHint {
  bool get timedOut;
  bool get leaseFailed;
}

@immutable
final class StreamOpenIntent {
  const StreamOpenIntent({
    required this.episode,
    required this.candidates,
    required this.selection,
    this.automatic = false,
    this.isPlaying = false,
  });

  final LogicalEpisodeKey episode;
  final List<SourceItemRef> candidates;
  final SourceSelectionPolicy selection;
  final bool automatic;
  final bool isPlaying;
}
