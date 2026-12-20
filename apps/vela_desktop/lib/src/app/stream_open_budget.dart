import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

enum StreamOpenOutcome { opened, failed, cancelled, superseded }

enum StreamOpenBusinessFailure {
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
  probeTransport,
  probeTimeout,
  resolveTransport,
  resolveTimeout,
  outputTimeout,
  outputInvalid,
  totalTimeout,
  unloadBarrierFailed,
  unexpected,
}

enum StreamOpenFeedbackPhase { querying, resolving, opening }

@immutable
final class StreamOpenBudgetConfig {
  const StreamOpenBudgetConfig({
    this.maxConcurrentProbes = 2,
    this.maxProbes = 6,
    this.queryTimeout = const Duration(seconds: 12),
    this.maxOpenAttempts = 3,
    this.maxAuthRefreshes = 1,
    this.resolveTimeout = const Duration(seconds: 10),
    this.outputTimeout = const Duration(seconds: 18),
    this.totalTimeout = const Duration(seconds: 30),
    this.feedbackDelay = const Duration(seconds: 2),
  }) : assert(maxConcurrentProbes > 0 && maxConcurrentProbes <= 2),
       assert(maxProbes > 0),
       assert(maxOpenAttempts > 0 && maxOpenAttempts <= 3),
       assert(maxAuthRefreshes >= 0 && maxAuthRefreshes <= 1);

  final int maxConcurrentProbes;
  final int maxProbes;
  final Duration queryTimeout;
  final int maxOpenAttempts;
  final int maxAuthRefreshes;
  final Duration resolveTimeout;
  final Duration outputTimeout;
  final Duration totalTimeout;
  final Duration feedbackDelay;
}

@immutable
final class StreamOpenStats {
  const StreamOpenStats({
    required this.configuredCandidates,
    required this.selectableCandidates,
    required this.queriedCandidates,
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
  const StreamProbeResult._({
    this.matched = false,
    this.businessFailure,
    this.shardFailure,
  });

  const StreamProbeResult.matched() : this._(matched: true);
  const StreamProbeResult.wrongWork()
    : this._(businessFailure: StreamOpenBusinessFailure.wrongWork);
  const StreamProbeResult.wrongSeason()
    : this._(businessFailure: StreamOpenBusinessFailure.wrongSeason);
  const StreamProbeResult.wrongEpisode()
    : this._(businessFailure: StreamOpenBusinessFailure.wrongEpisode);
  const StreamProbeResult.business(StreamOpenBusinessFailure failure)
    : this._(businessFailure: failure);
  const StreamProbeResult.shard(StreamOpenShardFailure failure)
    : this._(shardFailure: failure);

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
  const StreamOpenAttemptResult._(
    this.kind, {
    this.businessFailure,
    this.shardFailure,
  });

  const StreamOpenAttemptResult.opened()
    : this._(StreamOpenAttemptKind.opened);
  const StreamOpenAttemptResult.authRequired()
    : this._(StreamOpenAttemptKind.authRequired);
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

final class StreamOpenTaskControl {
  StreamOpenTaskControl._(this._session);

  final _StreamOpenSession _session;
  final List<Future<void> Function()> _closers =
      <Future<void> Function()>[];
  bool _closed = false;

  bool get cancelled => _closed || _session.isStopped;

  void registerClose(Future<void> Function() close) {
    if (cancelled) {
      unawaited(_swallow(close));
      return;
    }
    _closers.add(close);
  }

  Future<void> _closeActive() async {
    if (_closed) return;
    _closed = true;
    final closers = List<Future<void> Function()>.of(_closers);
    _closers.clear();
    for (final close in closers) {
      await _swallow(close);
    }
  }
}

typedef StreamProbeCallback =
    Future<StreamProbeResult> Function(
      SourceItemRef candidate,
      StreamOpenTaskControl control,
    );

typedef StreamResolveCallback =
    Future<StreamResolvedRequest> Function(
      SourceItemRef candidate,
      StreamOpenTaskControl control,
    );

typedef StreamOpenCallback =
    Future<StreamOpenAttemptResult> Function(
      SourceItemRef candidate,
      StreamResolvedRequest request,
      StreamOpenTaskControl control,
    );

typedef StreamAuthRefreshCallback =
    Future<bool> Function(
      SourceItemRef candidate,
      StreamOpenTaskControl control,
    );

typedef StreamUnloadBarrierCallback =
    Future<void> Function(SourceItemRef candidate);

typedef StreamFeedbackCallback = void Function(StreamOpenFeedback feedback);

@immutable
final class StreamOpenCallbacks {
  const StreamOpenCallbacks({
    required this.probe,
    required this.resolve,
    required this.open,
    this.refreshAuth,
    this.awaitUnloadBarrier,
    this.onFeedback,
  });

  final StreamProbeCallback probe;
  final StreamResolveCallback resolve;
  final StreamOpenCallback open;
  final StreamAuthRefreshCallback? refreshAuth;
  final StreamUnloadBarrierCallback? awaitUnloadBarrier;
  final StreamFeedbackCallback? onFeedback;
}

enum _StopReason { superseded, cancelled, totalTimeout }

final class StreamOpenLifecycle {
  _StreamOpenSession? _active;
  int _generation = 0;
  bool _disposed = false;

  int get generation => _generation;

  void cancel() {
    _active?.requestStop(_StopReason.cancelled);
  }

  void dispose() {
    _disposed = true;
    cancel();
  }

  _StreamOpenSession? _begin(
    StreamOpenBudgetConfig config,
    StreamOpenCallbacks callbacks,
  ) {
    if (_disposed) return null;
    Future<void> priorCleanup = Future<void>.value();
    final previous = _active;
    if (previous != null) {
      previous.requestStop(_StopReason.superseded);
      priorCleanup = previous.cleanup();
    }
    _generation++;
    final session = _StreamOpenSession(
      lifecycle: this,
      config: config,
      callbacks: callbacks,
      priorCleanup: priorCleanup,
    );
    _active = session;
    return session;
  }

  void _finished(_StreamOpenSession session) {
    if (identical(_active, session)) {
      _active = null;
    }
  }
}

Future<StreamOpenResult> openStreamWithBudget({
  required StreamOpenLifecycle lifecycle,
  required StreamOpenIntent intent,
  required StreamOpenCallbacks callbacks,
  StreamOpenBudgetConfig config = const StreamOpenBudgetConfig(),
}) async {
  final session = lifecycle._begin(config, callbacks);
  if (session == null) {
    return StreamOpenResult(
      outcome: StreamOpenOutcome.cancelled,
      stats: StreamOpenStats(
        configuredCandidates: intent.candidates.length,
        selectableCandidates: 0,
        queriedCandidates: 0,
        qualifiedCandidates: 0,
        qualifiedAttempts: 0,
        openAttempts: 0,
        authRefreshes: 0,
        businessFailures: 0,
        shardFailures: 0,
      ),
    );
  }
  session._stats.configuredCandidates = intent.candidates.length;

  var selected = intent.selection.candidates(intent.episode, intent.candidates);
  if (intent.automatic && intent.isPlaying) {
    final reference =
        intent.selection.referenceStream ??
        (intent.selection.lastSource == null
            ? null
            : intent.selection.streamIdentities[intent.selection.lastSource]);
    final allowed = <SourceItemRef>[];
    if (reference != null) {
      for (final candidate in selected) {
        final stream = intent.selection.streamIdentities[candidate.key];
        if (stream == null) continue;
        final decision = intent.selection.streamAdmission.decide(
          target: stream,
          reference: reference,
        );
        if (!decision.admitted || !decision.exactInheritance) continue;
        final trustedTimeline =
            decision.reason == StreamAdmissionReason.trustedSameTimeline;
        final sameSourceAsset =
            decision.reason ==
                StreamAdmissionReason.sameAssetImmutableRevision &&
            stream.sourceKey == reference.sourceKey;
        if (trustedTimeline || sameSourceAsset) {
          allowed.add(candidate);
        }
      }
    }
    selected = List<SourceItemRef>.unmodifiable(allowed);
  }
  session._stats.selectableCandidates = selected.length;
  if (selected.isEmpty) {
    if (intent.automatic &&
        intent.isPlaying &&
        intent.candidates.isNotEmpty) {
      session._recordBusiness(StreamOpenBusinessFailure.crossVersionBlocked);
    } else {
      session._recordBusiness(StreamOpenBusinessFailure.noQualifiedCandidate);
    }
    return session._finishWith(StreamOpenOutcome.failed);
  }

  final probes = selected.take(config.maxProbes).toList(growable: false);
  final probeStates = List<_ProbeState>.filled(
    probes.length,
    _ProbeState.pending,
  );
  final signal = _ProbeSignal();
  final queryStop = Completer<void>();
  final probeAbort = Completer<void>();
  var queryExpired = false;
  Timer? queryTimer;
  queryTimer = Timer(config.queryTimeout, () {
    if (queryStop.isCompleted) return;
    queryExpired = true;
    queryStop.complete();
    signal.fire();
  });
  var cursor = 0;

  Future<void> probeWorker() async {
    while (true) {
      if (session.isStopped || queryStop.isCompleted || probeAbort.isCompleted) {
        return;
      }
      if (cursor >= probes.length) return;
      final index = cursor++;
      final candidate = probes[index];
      if (session.isStopped || queryStop.isCompleted || probeAbort.isCompleted) {
        probeStates[index] = _ProbeState.failed;
        signal.fire();
        return;
      }
      session._stats.queriedCandidates++;
      final op = session._newOp(candidate);
      final probeFuture = Future<StreamProbeResult>.sync(
        () => callbacks.probe(candidate, op.control),
      );
      final race = await _race<StreamProbeResult>(
        probeFuture,
        stops: [session.stopFuture, queryStop.future, probeAbort.future],
      );
      if (session.isStopped) {
        session._releaseOp(op);
        probeStates[index] = _ProbeState.failed;
        signal.fire();
        return;
      }
      if (race.isStopped) {
        await op.abort();
        session._releaseOp(op);
        if (session.isStopped) {
          probeStates[index] = _ProbeState.failed;
          signal.fire();
          return;
        }
        if (queryExpired) {
          session._recordShard(StreamOpenShardFailure.probeTimeout);
        }
        probeStates[index] = _ProbeState.failed;
        signal.fire();
        return;
      }
      session._releaseOp(op);
      if (race.isFailure) {
        session._recordShard(StreamOpenShardFailure.probeTransport);
        probeStates[index] = _ProbeState.failed;
        signal.fire();
        continue;
      }
      if (race.isTimeout) {
        session._recordShard(StreamOpenShardFailure.probeTimeout);
        probeStates[index] = _ProbeState.failed;
        signal.fire();
        continue;
      }
      final result = race.value!;
      if (result.matched) {
        session._stats.qualifiedCandidates++;
        probeStates[index] = _ProbeState.matched;
      } else if (result.businessFailure != null) {
        session._recordBusiness(result.businessFailure!);
        probeStates[index] = _ProbeState.failed;
      } else if (result.shardFailure != null) {
        session._recordShard(result.shardFailure!);
        probeStates[index] = _ProbeState.failed;
      } else {
        session._recordShard(StreamOpenShardFailure.unexpected);
        probeStates[index] = _ProbeState.failed;
      }
      signal.fire();
    }
  }

  final workerFutures = <Future<void>>[
    for (var i = 0; i < config.maxConcurrentProbes; i++) probeWorker(),
  ];

  Future<void> stopProbesAndWait() async {
    queryTimer?.cancel();
    if (!probeAbort.isCompleted) probeAbort.complete();
    signal.fire();
    await Future.wait<void>(workerFutures);
    await session.cleanup();
  }

  Future<StreamOpenResult> finishStopped() async {
    queryTimer?.cancel();
    if (!probeAbort.isCompleted) probeAbort.complete();
    signal.fire();
    await Future.wait<void>(workerFutures);
    await session.cleanup();
    return session._stopResult();
  }

  _ProbeState effectiveProbeState(int index) {
    final state = probeStates[index];
    if (state == _ProbeState.pending && queryExpired) {
      return _ProbeState.failed;
    }
    return state;
  }

  bool hasPendingProbe() {
    for (var i = 0; i < probes.length; i++) {
      if (effectiveProbeState(i) == _ProbeState.pending) return true;
    }
    return false;
  }

  int? pickNextCandidate() {
    for (var i = 0; i < probes.length; i++) {
      final state = effectiveProbeState(i);
      if (state == _ProbeState.pending) return null;
      if (state == _ProbeState.matched) return i;
    }
    return null;
  }

  var priorHandled = false;

  while (true) {
    if (session.isStopped) return finishStopped();
    if (session._stats.qualifiedAttempts >= config.maxOpenAttempts ||
        session._stats.openAttempts >= config.maxOpenAttempts) {
      await stopProbesAndWait();
      if (session.isStopped) return session._stopResult();
      return session._finishWith(StreamOpenOutcome.failed);
    }
    final nextIndex = pickNextCandidate();
    if (nextIndex == null) {
      if (hasPendingProbe()) {
        final wait = signal.take();
        await Future.any<void>([wait, session.stopFuture]);
        continue;
      }
      break;
    }
    final candidate = probes[nextIndex];
    probeStates[nextIndex] = _ProbeState.failed;
    if (!priorHandled) {
      priorHandled = true;
      final priorRace = await _race<void>(
        session.priorCleanup,
        stops: [session.stopFuture],
      );
      if (session.isStopped) return finishStopped();
      if (priorRace.isFailure) {
        session._recordShard(StreamOpenShardFailure.unloadBarrierFailed);
      }
    }
    if (session.isStopped) return finishStopped();
    session._stats.qualifiedAttempts++;
    session.phase = StreamOpenFeedbackPhase.resolving;
    final resolveOp = session._newOp(candidate);
    final resolveFuture = Future<StreamResolvedRequest>.sync(
      () => callbacks.resolve(candidate, resolveOp.control),
    );
    final resolveRace = await _race<StreamResolvedRequest>(
      resolveFuture,
      stops: [session.stopFuture],
      timeout: config.resolveTimeout,
    );
    if (session.isStopped) {
      session._releaseOp(resolveOp);
      return finishStopped();
    }
    if (resolveRace.isTimeout) {
      await resolveOp.abort();
      session._releaseOp(resolveOp);
      if (session.isStopped) return finishStopped();
      session._recordShard(StreamOpenShardFailure.resolveTimeout);
      continue;
    }
    session._releaseOp(resolveOp);
    if (resolveRace.isFailure) {
      session._recordShard(StreamOpenShardFailure.resolveTransport);
      final error = resolveRace.error;
      if (error is StreamOpenFailureHint) {
        session._recordFailureHint(error.userHint);
      }
      continue;
    }
    final request = resolveRace.value!;
    if (request.sourceKey != candidate.key) {
      session._recordShard(StreamOpenShardFailure.outputInvalid);
      continue;
    }

    session.phase = StreamOpenFeedbackPhase.opening;
    var candidateFinished = false;
    while (!candidateFinished) {
      if (session.isStopped) return finishStopped();
      if (session._stats.openAttempts >= config.maxOpenAttempts) {
        candidateFinished = true;
        break;
      }
      session._stats.openAttempts++;
      final openOp = session._newOp(candidate);
      final openFuture = Future<StreamOpenAttemptResult>.sync(
        () => callbacks.open(candidate, request, openOp.control),
      );
      final openRace = await _race<StreamOpenAttemptResult>(
        openFuture,
        stops: [session.stopFuture],
        timeout: config.outputTimeout,
      );
      if (session.isStopped) {
        session._releaseOp(openOp);
        return finishStopped();
      }
      if (openRace.isTimeout) {
        await openOp.abort();
        session._releaseOp(openOp);
        if (session.isStopped) return finishStopped();
        session._recordShard(StreamOpenShardFailure.outputTimeout);
        candidateFinished = true;
        break;
      }
      session._releaseOp(openOp);
      if (openRace.isFailure) {
        session._recordShard(StreamOpenShardFailure.unexpected);
        final error = openRace.error;
        if (error is StreamOpenFailureHint) {
          session._recordFailureHint(error.userHint);
        }
        candidateFinished = true;
        break;
      }
      final attempt = openRace.value!;
      if (attempt.kind == StreamOpenAttemptKind.opened) {
        await stopProbesAndWait();
        if (session.isStopped) return session._stopResult();
        return session._finishWith(
          StreamOpenOutcome.opened,
          openedSource: candidate,
        );
      }
      if (attempt.kind == StreamOpenAttemptKind.authRequired) {
        final canRefresh =
            session._stats.authRefreshes < config.maxAuthRefreshes &&
            callbacks.refreshAuth != null &&
            session._stats.openAttempts < config.maxOpenAttempts;
        if (!canRefresh) {
          session._recordBusiness(
            StreamOpenBusinessFailure.authenticationRequired,
          );
          candidateFinished = true;
          break;
        }
        session._stats.authRefreshes++;
        final refreshOp = session._newOp(candidate);
        final refreshFuture = Future<bool>.sync(
          () => callbacks.refreshAuth!(candidate, refreshOp.control),
        );
        final refreshRace = await _race<bool>(
          refreshFuture,
          stops: [session.stopFuture],
          timeout: config.resolveTimeout,
        );
        if (session.isStopped) {
          session._releaseOp(refreshOp);
          return finishStopped();
        }
        if (refreshRace.isTimeout) {
          await refreshOp.abort();
          session._releaseOp(refreshOp);
          if (session.isStopped) return finishStopped();
          session._recordBusiness(
            StreamOpenBusinessFailure.authenticationRefreshFailed,
          );
          candidateFinished = true;
          break;
        }
        session._releaseOp(refreshOp);
        final refreshed = !refreshRace.isFailure && refreshRace.value == true;
        if (!refreshed) {
          session._recordBusiness(
            StreamOpenBusinessFailure.authenticationRefreshFailed,
          );
          candidateFinished = true;
          break;
        }
        continue;
      }
      if (attempt.kind == StreamOpenAttemptKind.businessFailure) {
        session._recordBusiness(
          attempt.businessFailure ?? StreamOpenBusinessFailure.rejected,
        );
        candidateFinished = true;
        break;
      }
      session._recordShard(
        attempt.shardFailure ?? StreamOpenShardFailure.unexpected,
      );
      candidateFinished = true;
      break;
    }
  }

  if (session.isStopped) return finishStopped();
  await stopProbesAndWait();
  if (session.isStopped) return session._stopResult();
  if (session._stats.qualifiedCandidates == 0 &&
      session._businessFailures.isEmpty &&
      session._shardFailures.isEmpty) {
    session._recordBusiness(StreamOpenBusinessFailure.noQualifiedCandidate);
  }
  return session._finishWith(StreamOpenOutcome.failed);
}

enum _ProbeState { pending, matched, failed }

final class _ProbeSignal {
  Completer<void>? _completer;

  Future<void> take() {
    final existing = _completer;
    if (existing != null) return existing.future;
    final completer = Completer<void>();
    _completer = completer;
    return completer.future;
  }

  void fire() {
    final completer = _completer;
    _completer = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}

final class _RaceOutcome<T> {
  _RaceOutcome.value(this.value) : isStopped = false, isFailure = false, isTimeout = false, error = null;
  _RaceOutcome.stopped() : value = null, isStopped = true, isFailure = false, isTimeout = false, error = null;
  _RaceOutcome.failure(this.error) : value = null, isStopped = false, isFailure = true, isTimeout = false;
  _RaceOutcome.timeout() : value = null, isStopped = false, isFailure = false, isTimeout = true, error = null;

  final T? value;
  final Object? error;
  final bool isStopped;
  final bool isFailure;
  final bool isTimeout;
}

Future<_RaceOutcome<T>> _race<T>(
  Future<T> operation, {
  List<Future<void>> stops = const <Future<void>>[],
  Duration? timeout,
}) {
  final completer = Completer<_RaceOutcome<T>>();
  Timer? timer;
  if (timeout != null) {
    timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.complete(_RaceOutcome<T>.timeout());
      }
    });
  }
  unawaited(
    operation.then(
      (value) {
        if (completer.isCompleted) return;
        timer?.cancel();
        completer.complete(_RaceOutcome<T>.value(value));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer?.cancel();
        completer.complete(_RaceOutcome<T>.failure(error));
      },
    ),
  );
  for (final stop in stops) {
    unawaited(
      stop.then((_) {
        if (completer.isCompleted) return;
        timer?.cancel();
        completer.complete(_RaceOutcome<T>.stopped());
      }),
    );
  }
  return completer.future;
}

final class _ActiveOp {
  _ActiveOp({
    required this.session,
    required this.candidate,
    required this.barrier,
  });

  final _StreamOpenSession session;
  final SourceItemRef candidate;
  final StreamUnloadBarrierCallback? barrier;
  late final StreamOpenTaskControl control = StreamOpenTaskControl._(session);
  Future<void>? _abortFuture;

  Future<void> abort() => _abortFuture ??= _abort();

  Future<void> _abort() async {
    await control._closeActive();
    final callback = barrier;
    if (callback == null) return;
    try {
      await callback(candidate);
    } catch (_) {
      session._recordShard(StreamOpenShardFailure.unloadBarrierFailed);
    }
  }
}

final class _StreamOpenSession {
  _StreamOpenSession({
    required this.lifecycle,
    required this.config,
    required this.callbacks,
    required this.priorCleanup,
  }) {
    _totalTimer = Timer(config.totalTimeout, () {
      requestStop(_StopReason.totalTimeout);
    });
    _feedbackTimer = Timer(config.feedbackDelay, _emitFeedback);
  }

  final StreamOpenLifecycle lifecycle;
  final StreamOpenBudgetConfig config;
  final StreamOpenCallbacks callbacks;
  final Future<void> priorCleanup;

  final _stats = _StatsCounter();
  final Set<StreamOpenBusinessFailure> _businessFailures =
      <StreamOpenBusinessFailure>{};
  final Set<StreamOpenShardFailure> _shardFailures =
      <StreamOpenShardFailure>{};
  String? _failureHint;

  void _recordFailureHint(String hint) {
    final trimmed = hint.trim();
    if (trimmed.isEmpty) return;
    _failureHint ??= trimmed;
  }
  final Completer<void> _stopCompleter = Completer<void>();
  final List<_ActiveOp> _activeOps = <_ActiveOp>[];
  _StopReason? _stopReason;
  Future<void>? _cleanupFuture;
  Timer? _totalTimer;
  Timer? _feedbackTimer;
  bool _completed = false;

  StreamOpenFeedbackPhase phase = StreamOpenFeedbackPhase.querying;

  bool get isStopped => _stopReason != null;

  Future<void> get stopFuture => _stopCompleter.future;

  Future<void> cleanup() => _cleanupFuture ?? Future<void>.value();

  _ActiveOp _newOp(SourceItemRef candidate) {
    final op = _ActiveOp(
      session: this,
      candidate: candidate,
      barrier: callbacks.awaitUnloadBarrier,
    );
    if (isStopped) {
      final previous = _cleanupFuture ?? Future<void>.value();
      _cleanupFuture = _joinCleanup(previous, op.abort());
    } else {
      _activeOps.add(op);
    }
    return op;
  }

  void _releaseOp(_ActiveOp op) {
    _activeOps.remove(op);
  }

  void _recordBusiness(StreamOpenBusinessFailure failure) {
    _businessFailures.add(failure);
    _stats.businessFailures++;
  }

  void _recordShard(StreamOpenShardFailure failure) {
    _shardFailures.add(failure);
    _stats.shardFailures++;
  }

  void _emitFeedback() {
    if (_completed || isStopped) return;
    callbacks.onFeedback?.call(
      StreamOpenFeedback(phase: phase, stats: _stats.snapshot()),
    );
  }

  void requestStop(_StopReason reason) {
    if (_stopReason != null) return;
    _stopReason = reason;
    _totalTimer?.cancel();
    _feedbackTimer?.cancel();
    final ops = List<_ActiveOp>.of(_activeOps);
    _activeOps.clear();
    _cleanupFuture = Future.wait<void>([
      for (final op in ops) _ignoreErrors(op.abort()),
    ]);
    if (!_stopCompleter.isCompleted) _stopCompleter.complete();
  }

  Future<void> _joinCleanup(Future<void> first, Future<void> second) async {
    await first;
    await second;
  }

  StreamOpenResult _stopResult() {
    final reason = _stopReason ?? _StopReason.cancelled;
    if (reason == _StopReason.totalTimeout) {
      _recordShard(StreamOpenShardFailure.totalTimeout);
      return _finishWith(StreamOpenOutcome.failed);
    }
    return _finishWith(
      reason == _StopReason.superseded
          ? StreamOpenOutcome.superseded
          : StreamOpenOutcome.cancelled,
    );
  }

  StreamOpenResult _finishWith(
    StreamOpenOutcome outcome, {
    SourceItemRef? openedSource,
  }) {
    if (!_completed) {
      _completed = true;
      _totalTimer?.cancel();
      _feedbackTimer?.cancel();
      _activeOps.clear();
      lifecycle._finished(this);
    }
    return StreamOpenResult(
      outcome: outcome,
      openedSource: openedSource,
      stats: _stats.snapshot(),
      businessFailures: Set<StreamOpenBusinessFailure>.unmodifiable(
        _businessFailures,
      ),
      shardFailures: Set<StreamOpenShardFailure>.unmodifiable(_shardFailures),
      failureHint: _failureHint,
    );
  }
}

final class _StatsCounter {
  int configuredCandidates = 0;
  int selectableCandidates = 0;
  int queriedCandidates = 0;
  int qualifiedCandidates = 0;
  int qualifiedAttempts = 0;
  int openAttempts = 0;
  int authRefreshes = 0;
  int businessFailures = 0;
  int shardFailures = 0;

  StreamOpenStats snapshot() => StreamOpenStats(
    configuredCandidates: configuredCandidates,
    selectableCandidates: selectableCandidates,
    queriedCandidates: queriedCandidates,
    qualifiedCandidates: qualifiedCandidates,
    qualifiedAttempts: qualifiedAttempts,
    openAttempts: openAttempts,
    authRefreshes: authRefreshes,
    businessFailures: businessFailures,
    shardFailures: shardFailures,
  );
}

Future<void> _swallow(Future<void> Function() action) async {
  try {
    await action();
  } catch (_) {}
}

Future<void> _ignoreErrors(Future<void> future) async {
  try {
    await future;
  } catch (_) {}
}
