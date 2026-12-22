import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import 'stream_play/open_budget_models.dart';

export 'stream_play/open_budget_models.dart';

// Shared by road selection, session aggregation and the final Toast.
int _failurePriority(StreamOpenShardFailure failure) => switch (failure) {
  StreamOpenShardFailure.outputTimeout => 11,
  StreamOpenShardFailure.outputInvalid => 10,
  StreamOpenShardFailure.unloadBarrierFailed => 9,
  StreamOpenShardFailure.leaseTransport => 8,
  StreamOpenShardFailure.challengeRequired => 7,
  StreamOpenShardFailure.siteBlocked => 6,
  StreamOpenShardFailure.totalTimeout => 5,
  StreamOpenShardFailure.resolveTimeout => 4,
  StreamOpenShardFailure.resolveTransport => 3,
  StreamOpenShardFailure.probeTimeout => 2,
  StreamOpenShardFailure.probeTransport => 1,
  StreamOpenShardFailure.unexpected => 0,
};

extension StreamOpenFailureSelection on StreamOpenResult {
  StreamOpenShardFailure? get primaryFailure => shardFailures.isEmpty ? null :
      shardFailures.reduce((a, b) => _failurePriority(b) > _failurePriority(a) ? b : a);
}

typedef _Failure = ({
  SourceItemKey? source,
  int? roadIndex,
  StreamOpenShardFailure shard,
  String code,
  String? hint,
  int? iframeDepth,
});

typedef StreamRoadFailure = ({
  int roadIndex,
  String code,
  int? iframeDepth,
  StreamOpenShardFailure shard,
  StreamResolveFailureHint error,
});

final class StreamOpenTaskControl {
  StreamOpenTaskControl._(this._session, this._key);
  final SourceItemKey _key;

  final _StreamOpenSession _session;
  final List<Future<void> Function()> _closers = <Future<void> Function()>[];
  Future<void> Function()? _afterUnload;

  /// Keep the player's lease alive until the generation has been stopped.
  void releaseAfterUnload(Future<void> Function() release) {
    _afterUnload = release;
  }

  bool _closed = false;
  bool _searched = false;
  bool _opened = false;
  bool beginPlayerOpen() {
    if (cancelled) return false;
    if (!_opened) {
      _session._stats.openAttempts++;
      _opened = true;
    }
    return true;
  }

  bool get timedOut => _timedOut;
  bool _timedOut = false;
  _ActiveDeadline? _stage;
  _ActiveDeadline? _query;
  _ActiveDeadline? _road;
  bool _verifying = false;

  /// Only a split road needs a separate timer. The final road remains
  /// governed by the original stage and total deadlines.
  Future<T?> runRoad<T extends Object>({
    required int remainingRoads,
    required bool manual,
    required void Function() cancel,
    required Future<T?> Function() run,
  }) async {
    final stage = _stage?.remaining ?? _session.config.resolveTimeout;
    final total = _session._total.remaining;
    final remaining = stage < total ? stage : total;
    final slice = _session.config.roadBudget(
      remaining: remaining, remainingRoads: remainingRoads, manual: manual,
    );
    if (cancelled || slice <= Duration.zero) return null;
    if (slice >= remaining) return run();
    final expiry = Completer<T?>();
    final deadline = _road = _ActiveDeadline(slice, () {
      expiry.complete(null);
      cancel();
    });
    try {
      return await Future.any([run(), expiry.future]);
    } finally {
      deadline.cancel();
      _road = null;
    }
  }

  /// Only a single selected source can wait for a person. The browser
  /// enforces its own finite verification limit while these clocks are idle.
  void pauseForVerification(bool paused) {
    if (cancelled) return;
    _verifying = paused;
    _road?.pause(paused || _waiting > 0);
    _session._total.pause(paused);
    _query?.pause(paused);
    _stage?.pause(paused || _waiting > 0);
  }

  StreamOpenShardFailure? accessFailure;
  StreamRoadFailure? _roadFailure;
  StreamRoadFailure? get roadFailure => _roadFailure;

  void recordRoadFailure(StreamRoadFailure next) {
    final previous = _roadFailure;
    if (previous == null || _failurePriority(next.shard) > _failurePriority(previous.shard)) {
      _roadFailure = next;
    }
  }

  _Failure? _probeFailure;
  void recordProbeFailure(StreamOpenShardFailure shard, String code, String hint, int? depth) {
    if (cancelled) return;
    _probeFailure = (source: _key, roadIndex: null, shard: shard, code: code,
        hint: hint, iframeDepth: depth);
  }

  // An outer timeout has no evidence of its own. Keep a stronger road
  // or an equally ranked timeout with its own evidence intact.
  StreamRoadFailure? get timeoutRoad {
    final road = roadFailure;
    if (road == null) return null;
    final timeout = accessFailure ?? StreamOpenShardFailure.resolveTimeout;
    return _failurePriority(road.shard) >= _failurePriority(timeout) ? road : null;
  }

  /// Sample only after native admission. Queue time counts against total
  /// elapsed time but never against the active resolve slice.
  Duration browserBudget(
    Duration requested, {
    required bool competing,
  }) {
    final total = _session._total.remaining;
    final stage = _stage?.remaining ?? _query?.remaining ?? _session.config.queryTimeout;
    Duration min(Duration a, Duration b) => a < b ? a : b;
    // Bound occupation of the sole browser, keeping the lease reserve on
    // shorter custom deadlines. A lone source retains its full active slice.
    final share = competing ? min(_session.config.resolveTimeout * 2 ~/ 3, const Duration(seconds: 6)) : requested;
    final outer = min(_session.config.resolveTimeout, min(stage, total));
    final active = min(_road?.remaining ?? outer, min(outer, min(requested, share)));
    return active;
  }

  int _waiting = 0;
  Future<void> waitForSlot(Future<void> available) async {
    if (++_waiting == 1) {
      _stage?.pause(true);
      _road?.pause(true);
    }
    try {
      await available;
    } finally {
      if (--_waiting == 0 && !_verifying) {
        _stage?.pause(false);
        _road?.pause(false);
      }
    }
  }

  void Function()? _enterNative;
  void enterNativeResolution() => _enterNative?.call();
  Future<bool> Function()? _resume;
  Future<bool> resumeStaticResolution() async => await _resume?.call() ?? !cancelled;

  /// Count only an outbound cache miss, and count a source once across aliases and pages.
  bool reserveDirectoryRequest(bool search) {
    if (cancelled || _session._stats.directoryRequests >= _session.config.maxDirectoryRequests) return false;
    _session._stats.directoryRequests++;
    if (search) markSearchStarted();
    return true;
  }

  void markSearchStarted() {
    if (_searched || cancelled) return;
    _searched = true;
    if (_session._searchedKeys.add(_key)) _session._stats.queriedCandidates++;
  }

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
    _road?.cancel();
    final closers = List<Future<void> Function()>.of(_closers);
    _closers.clear();
    for (final close in closers) {
      await _swallow(close);
    }
  }
}

typedef StreamProbeCallback = Future<StreamProbeResult> Function(SourceItemRef candidate, StreamOpenTaskControl control);

typedef StreamResolveCallback = Future<StreamResolvedRequest> Function(SourceItemRef candidate, StreamOpenTaskControl control);

typedef StreamOpenCallback = Future<StreamOpenAttemptResult> Function(
  SourceItemRef candidate,
  StreamResolvedRequest request,
  StreamOpenTaskControl control,
);

typedef StreamAuthRefreshCallback = Future<bool> Function(SourceItemRef candidate, StreamOpenTaskControl control);

typedef StreamUnloadBarrierCallback = Future<void> Function(SourceItemRef candidate);

typedef StreamFeedbackCallback = void Function(StreamOpenFeedback feedback);

@immutable
final class StreamOpenCallbacks {
  const StreamOpenCallbacks({
    required this.probe,
    required this.resolve,
    required this.open,
    this.refreshAuth,
    this.elapsedBeforeOpen = Duration.zero,
    this.trackHttpSearch = false,
    this.singleWinner = false,
    this.immediatePhases = false,
    this.deferPlayerAttempt = false,
    this.hasRemainingRoad,
    this.awaitUnloadBarrier,
    this.onFeedback,
  });

  final Duration elapsedBeforeOpen;
  final bool trackHttpSearch, deferPlayerAttempt, singleWinner;
  final bool immediatePhases;
  final bool Function(SourceItemRef)? hasRemainingRoad;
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

  _StreamOpenSession? _begin(StreamOpenBudgetConfig config, StreamOpenCallbacks callbacks) {
    if (_disposed) return null;
    Future<void> priorCleanup = Future<void>.value();
    final previous = _active;
    if (previous != null) {
      previous.requestStop(_StopReason.superseded);
      priorCleanup = previous.cleanup();
    }
    _generation++;
    final session = _StreamOpenSession(lifecycle: this, config: config, callbacks: callbacks, priorCleanup: priorCleanup);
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
  Future<List<SourceItemRef>>? rankedCandidates,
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
  if (session._totalLimit <= Duration.zero) {
    session.requestStop(_StopReason.totalTimeout);
    return session._stopResult();
  }

  // Cold health restore is inside the generation and total deadline. A
  // cancelled read must never start a later playback on its own.
  var candidates = intent.candidates;
  if (rankedCandidates != null) {
    final order = await _race(rankedCandidates, stops: [session.stopFuture]);
    if (session.isStopped) return session._stopResult();
    candidates = order.value ?? candidates;
  }
  var selected = intent.selection.candidates(intent.episode, candidates);
  if (intent.automatic && intent.isPlaying) {
    final reference =
        intent.selection.referenceStream ??
        (intent.selection.lastSource == null ? null : intent.selection.streamIdentities[intent.selection.lastSource]);
    final allowed = <SourceItemRef>[];
    if (reference != null) {
      for (final candidate in selected) {
        final stream = intent.selection.streamIdentities[candidate.key];
        if (stream == null) continue;
        final decision = intent.selection.streamAdmission.decide(target: stream, reference: reference);
        if (!decision.admitted || !decision.exactInheritance) continue;
        final trustedTimeline = decision.reason == StreamAdmissionReason.trustedSameTimeline;
        final sameSourceAsset =
            decision.reason == StreamAdmissionReason.sameAssetImmutableRevision && stream.sourceKey == reference.sourceKey;
        if (trustedTimeline || sameSourceAsset) {
          allowed.add(candidate);
        }
      }
    }
    selected = List<SourceItemRef>.unmodifiable(allowed);
  }
  session._stats.selectableCandidates = selected.length;
  if (callbacks.immediatePhases) session._emitFeedback();
  if (selected.isEmpty) {
    if (intent.automatic && intent.isPlaying && intent.candidates.isNotEmpty) {
      session._recordBusiness(StreamOpenBusinessFailure.crossVersionBlocked);
    } else {
      session._recordBusiness(StreamOpenBusinessFailure.noQualifiedCandidate);
    }
    return session._finishWith(StreamOpenOutcome.failed);
  }

  final eligible = selected.take(config.maxProbes ?? selected.length).toList();
  var probes = eligible;
  final exhausted = <SourceItemKey>{};
  final started = <SourceItemKey>{};
  // Preserve the order in which directories qualified, independently of
  // active resolvers and their disposable leases.
  final qualified = <SourceItemKey, SourceItemRef>{};
  var roundDone = Completer<void>();
  // Leave time for later batches even if every initial server hangs.
  final batches = (probes.length / config.maxConcurrentProbes).ceil();
  const floor = Duration(seconds: 5);
  final share = config.queryTimeout ~/ batches;
  // The absolute query timer still ends the last (possibly partial) batch.
  final slice = batches <= 1 ? null : (share < floor ? floor : share);
  final signal = _ProbeSignal();
  final done = Completer<void>();
  final expired = Completer<void>();
  final queryTimer = _ActiveDeadline(config.queryTimeout, expired.complete);
  final matched = <SourceItemRef>[];
  final ready = <(SourceItemRef, StreamResolvedRequest)>[];
  var cursor = 0, probing = 0, resolving = 0, native = 0;
  var manualPending = probes.first.key == intent.selection.manualSource;
  var opening = false;
  bool stopped() => session.isStopped || done.isCompleted;
  void recordMatch(SourceItemRef candidate) {
    if (qualified.containsKey(candidate.key)) return;
    session._stats.qualifiedCandidates++;
    qualified[candidate.key] = candidate;
  }

  Future<void> probeWorker() async {
    probing++;
    try {
      while (!stopped() &&
          !expired.isCompleted &&
          cursor < probes.length &&
          session._stats.directoryRequests < config.maxDirectoryRequests) {
        final candidate = probes[cursor++];
        if (started.add(candidate.key)) session._stats.startedProbes++;
        final op = session._newOp(candidate);
        if (!callbacks.trackHttpSearch) op.control.markSearchStarted();
        op.control._query = queryTimer;
        final race = await _race(
          Future.sync(() => callbacks.probe(candidate, op.control)),
          stops: [session.stopFuture, done.future, expired.future, roundDone.future],
          timeout: cursor < probes.length ? slice : null,
          control: op.control,
        );
        if (roundDone.isCompleted) {
          // The probe may have completed just before admission froze.
          // Keep its directory for failover, never its lease.
          if (!session.isStopped && race.value?.matched == true) {
            session._stats.completedProbes++;
            recordMatch(candidate);
          }
          op.barrier = null;
          await op.abort();
          session._releaseOp(op);
          break;
        }
        if (race.isStopped || race.isTimeout || stopped()) {
          op.control._timedOut = !stopped();
          await op.abort();
          session._releaseOp(op);
          if (!stopped()) session._recordShard(op.control.accessFailure ?? StreamOpenShardFailure.probeTimeout, source: candidate.key);
          if (candidate.key == intent.selection.manualSource) manualPending = false;
          signal.fire();
          exhausted.add(candidate.key);
          if (race.isTimeout) continue;
          break;
        }
        session._releaseOp(op);
        session._stats.completedProbes++;
        if (candidate.key == intent.selection.manualSource) manualPending = false;
        final result = race.value;
        if (result?.matched != true) exhausted.add(candidate.key);
        if (result?.matched == true) {
          recordMatch(candidate);
          matched.add(candidate);
        } else if (result?.businessFailure != null) {
          session._recordBusiness(result!.businessFailure!);
        } else {
          final shard = result?.shardFailure ?? StreamOpenShardFailure.probeTransport;
          final probe = op.control._probeFailure;
          if (probe != null && probe.shard == shard) {
            session._recordFailure(probe);
          } else {
            session._recordShard(shard, source: candidate.key);
          }
        }
        signal.fire();
      }
    } finally {
      probing--;
      signal.fire();
    }
  }

  Future<void> resolve(SourceItemRef candidate) async {
    resolving++;
    session._stats.qualifiedAttempts++;
    if (!opening) session.phase = StreamOpenFeedbackPhase.resolving;
    final op = session._newOp(candidate);
    var inWebView = false;
    op.control._enterNative = () {
      if (inWebView || stopped()) return;
      inWebView = true;
      native++;
      signal.fire();
    };
    op.control._resume = () async {
      if (!inWebView) return !stopped() && !op.control.cancelled;
      while (!stopped() && !op.control.cancelled && resolving - native >= (opening ? 1 : config.maxConcurrentResolves)) {
        await Future.any([signal.take(), done.future, session.stopFuture]);
      }
      if (stopped() || op.control.cancelled) return false;
      native--;
      inWebView = false;
      return true;
    };
    try {
      final race = await _race(
        Future.sync(() => callbacks.resolve(candidate, op.control)),
        stops: [session.stopFuture, done.future, roundDone.future],
        timeout: config.resolveTimeout,
        control: op.control,
      );
      if (roundDone.isCompleted) {
        op.barrier = null;
        await op.abort();
        return;
      }
      if (stopped() || race.isTimeout) {
        exhausted.add(candidate.key);
        op.control._timedOut = race.isTimeout && !stopped();
        await op.abort();
        if (!stopped()) {
          final road = op.control.timeoutRoad;
          if (road != null) {
            session._recordRoad(candidate.key, road);
          } else {
            session._recordShard(op.control.accessFailure ?? StreamOpenShardFailure.resolveTimeout,
                source: candidate.key);
          }
        }
        return;
      }
      if (race.isFailure) {
        exhausted.add(candidate.key);
        final error = race.error;
        final timedOut = error is StreamResolveFailureHint && error.timedOut;
        final lease = error is StreamResolveFailureHint && error.leaseFailed;
        final road = op.control.roadFailure;
        if (road != null && identical(error, road.error)) {
          session._recordRoad(candidate.key, road);
        } else {
          final shard = lease ? StreamOpenShardFailure.leaseTransport
              : timedOut ? StreamOpenShardFailure.resolveTimeout : StreamOpenShardFailure.resolveTransport;
          final access = op.control.accessFailure;
          if (access != null && _failurePriority(access) > _failurePriority(shard)) {
            session._recordShard(access, source: candidate.key);
          } else {
            session._recordShard(shard, source: candidate.key,
                hint: error is StreamOpenFailureHint ? error.userHint : null);
          }
        }
        return;
      }
      final request = race.value!;
      if (request.sourceKey != candidate.key) {
        session._recordShard(StreamOpenShardFailure.outputInvalid, source: candidate.key);
        await op.abort();
        return;
      }
      op.barrier = null;
      ready.add((candidate, request));
      signal.fire();
      // Apply backpressure until the player has taken this lease.
      while (!stopped() && ready.any((e) => identical(e.$2, request))) {
        await Future.any([signal.take(), done.future, session.stopFuture]);
      }
      if (ready.any((e) => identical(e.$2, request))) await op.abort();
    } finally {
      session._releaseOp(op);
      if (inWebView) native--;
      resolving--;
      signal.fire();
    }
  }

  final workers = <Future<void>>[for (var i = 0; i < config.maxConcurrentProbes && i < probes.length; i++) probeWorker()];
  Future<void> schedule() async {
    await session.priorCleanup;
    while (!stopped()) {
      while (!(callbacks.singleWinner && opening) && matched.isNotEmpty &&
          (!manualPending || probing == 0) &&
          resolving - native < config.maxConcurrentResolves &&
          (!opening || resolving - native < 1) &&
          ready.length < (opening ? 1 : 2) &&
          !stopped()) {
        final manual = matched.indexWhere((c) => c.key == intent.selection.manualSource);
        workers.add(resolve(matched.removeAt(manual < 0 ? 0 : manual)));
      }
      await Future.any([signal.take(), done.future, session.stopFuture]);
    }
  }

  final scheduler = schedule();

  Future<void> stopProbesAndWait() async {
    queryTimer.cancel();
    if (!done.isCompleted) done.complete();
    signal.fire();
    await scheduler;
    await Future.wait(workers);
    await session.cleanup();
  }

  Future<StreamOpenResult> finishStopped() async {
    await stopProbesAndWait();
    return session._stopResult();
  }

  while (!session.isStopped && session._stats.openAttempts < config.maxOpenAttempts) {
    if (ready.isEmpty) {
      if (probing == 0 && matched.isEmpty && resolving == 0) break;
      await Future.any([signal.take(), session.stopFuture]);
      continue;
    }
    final (candidate, request) = ready.removeAt(0);
    if (callbacks.singleWinner) {
      // Freeze admission before handing the sole prepared lease to the player.
      cursor = probes.length;
      // Ready losers and interrupted resolvers still have a directory
      // descriptor in qualified. Their leases cannot cross this round.
      ready.clear();
    }
    opening = true;
    signal.fire();
    session.phase = StreamOpenFeedbackPhase.opening;
    var candidateFinished = false;
    while (!candidateFinished) {
      if (session.isStopped) return finishStopped();
      if (session._stats.openAttempts >= config.maxOpenAttempts) {
        candidateFinished = true;
        break;
      }
      final openOp = session._newOp(candidate);
      if (!callbacks.deferPlayerAttempt) openOp.control.beginPlayerOpen();
      final openFuture = Future<StreamOpenAttemptResult>.sync(() => callbacks.open(candidate, request, openOp.control));
      // The synchronous handoff cancels losers. Enqueue the stop signal
      // after already-completed probe futures, before yielding to the player.
      if (callbacks.singleWinner && !roundDone.isCompleted) roundDone.complete();
      final openRace = await _race<StreamOpenAttemptResult>(openFuture, stops: [session.stopFuture], timeout: config.outputTimeout);
      if (session.isStopped) {
        session._releaseOp(openOp);
        return finishStopped();
      }
      if (openRace.isTimeout) {
        openOp.control._timedOut = true;
        await openOp.abort();
        session._releaseOp(openOp);
        if (session.isStopped) return finishStopped();
        session._recordShard(StreamOpenShardFailure.outputTimeout, source: candidate.key);
        candidateFinished = true;
        break;
      }
      if (openRace.isFailure) {
        await openOp.abort();
        session._releaseOp(openOp);
        if (session.isStopped) return finishStopped();
        final error = openRace.error;
        session._recordShard(StreamOpenShardFailure.unexpected, source: candidate.key,
            hint: error is StreamOpenFailureHint ? error.userHint : null);
        candidateFinished = true;
        break;
      }
      final attempt = openRace.value!;
      if (callbacks.singleWinner && attempt.kind != StreamOpenAttemptKind.opened &&
          attempt.kind != StreamOpenAttemptKind.authRequired) {
        await openOp.abort();
      }
      session._releaseOp(openOp);
      if (attempt.kind == StreamOpenAttemptKind.opened) {
        await stopProbesAndWait();
        if (session.isStopped) return session._stopResult();
        return session._finishWith(StreamOpenOutcome.opened, openedSource: candidate);
      }
      if (attempt.kind == StreamOpenAttemptKind.authRequired) {
        final canRefresh =
            session._stats.authRefreshes < config.maxAuthRefreshes &&
            callbacks.refreshAuth != null &&
            session._stats.openAttempts < config.maxOpenAttempts;
        if (!canRefresh) {
          session._recordBusiness(StreamOpenBusinessFailure.authenticationRequired);
          candidateFinished = true;
          break;
        }
        session._stats.authRefreshes++;
        final refreshOp = session._newOp(candidate);
        final refreshFuture = Future<bool>.sync(() => callbacks.refreshAuth!(candidate, refreshOp.control));
        final refreshRace = await _race<bool>(refreshFuture, stops: [session.stopFuture], timeout: config.resolveTimeout);
        if (session.isStopped) {
          session._releaseOp(refreshOp);
          return finishStopped();
        }
        if (refreshRace.isTimeout) {
          await refreshOp.abort();
          session._releaseOp(refreshOp);
          if (session.isStopped) return finishStopped();
          session._recordBusiness(StreamOpenBusinessFailure.authenticationRefreshFailed);
          candidateFinished = true;
          break;
        }
        session._releaseOp(refreshOp);
        final refreshed = !refreshRace.isFailure && refreshRace.value == true;
        if (!refreshed) {
          session._recordBusiness(StreamOpenBusinessFailure.authenticationRefreshFailed);
          candidateFinished = true;
          break;
        }
        continue;
      }
      if (attempt.kind == StreamOpenAttemptKind.businessFailure) {
        session._recordBusiness(attempt.businessFailure ?? StreamOpenBusinessFailure.rejected);
        candidateFinished = true;
        break;
      }
      session._recordShard(attempt.shardFailure ?? StreamOpenShardFailure.unexpected, source: candidate.key);
      candidateFinished = true;
      break;
    }
    if (session._shardFailures.contains(StreamOpenShardFailure.unloadBarrierFailed)) break;
    final retryRoad = callbacks.hasRemainingRoad?.call(candidate) == true;
    if (callbacks.singleWinner && !session.isStopped) {
      await Future.wait(workers);
      if (session.isStopped || session._stats.openAttempts >= config.maxOpenAttempts) break;
      qualified.remove(candidate.key);
      if (retryRoad) {
        qualified[candidate.key] = candidate;
      } else {
        exhausted.add(candidate.key);
      }
      qualified.removeWhere((key, _) => exhausted.contains(key));
      matched
        ..clear()
        ..addAll(qualified.values);
      roundDone = Completer<void>();
      // The directory deadline applies only to unqualified probes.
      probes = eligible.where((c) => !exhausted.contains(c.key) && !qualified.containsKey(c.key)).toList();
      if (!expired.isCompleted) {
        cursor = 0;
        for (var i = 0; i < config.maxConcurrentProbes && i < probes.length; i++) {
          workers.add(probeWorker());
        }
      }
    } else if (retryRoad) {
      matched.add(candidate);
    }
    opening = false;
    signal.fire();
  }

  if (session.isStopped) return finishStopped();
  await stopProbesAndWait();
  if (session.isStopped) return session._stopResult();
  if (session._stats.qualifiedCandidates == 0 && session._businessFailures.isEmpty && session._shardFailures.isEmpty) {
    session._recordBusiness(StreamOpenBusinessFailure.noQualifiedCandidate);
  }
  return session._finishWith(StreamOpenOutcome.failed);
}

/// Counts active work only. Once fired or cancelled a deadline cannot be
/// rearmed by a late browser callback.
final class _ActiveDeadline {
  _ActiveDeadline(this.limit, this.expire) {
    pause(false);
  }

  final Duration limit;
  final void Function() expire;
  final _active = Stopwatch();
  Timer? _timer;
  bool _done = false;
  Duration get remaining => limit - _active.elapsed;

  void pause(bool paused) {
    if (_done) return;
    if (paused) {
      _active.stop();
      _timer?.cancel();
      return;
    }
    if (_active.isRunning) return;
    _active.start();
    _timer = Timer(remaining, () {
      cancel();
      expire();
    });
  }

  void cancel() {
    _done = true;
    _active.stop();
    _timer?.cancel();
  }
}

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
  StreamOpenTaskControl? control,
}) {
  final completer = Completer<_RaceOutcome<T>>();
  _ActiveDeadline? timer;
  if (timeout != null) {
    timer = _ActiveDeadline(timeout, () {
      if (!completer.isCompleted) completer.complete(_RaceOutcome<T>.timeout());
    });
    control?._stage = timer;
    if ((control?._waiting ?? 0) > 0) timer.pause(true);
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
  _ActiveOp({required this.session, required this.candidate, required this.barrier});

  final _StreamOpenSession session;
  final SourceItemRef candidate;
  StreamUnloadBarrierCallback? barrier;
  late final StreamOpenTaskControl control = StreamOpenTaskControl._(session, candidate.key);
  Future<void>? _abortFuture;

  Future<void> abort() {
    final existing = _abortFuture;
    if (existing != null) return existing;
    final done = Completer<void>();
    _abortFuture = done.future;
    done.complete(_abort());
    return done.future;
  }

  Future<void> _abort() async {
    await control._closeActive();
    try {
      await barrier?.call(candidate);
    } catch (_) {
      session._recordShard(StreamOpenShardFailure.unloadBarrierFailed, source: candidate.key);
    } finally {
      final release = control._afterUnload;
      if (release != null) await _swallow(release);
    }
  }
}

final class _StreamOpenSession {
  _StreamOpenSession({required this.lifecycle, required this.config, required this.callbacks, required this.priorCleanup}) {
    _total = _ActiveDeadline(_totalLimit, () {
      requestStop(_StopReason.totalTimeout);
    });
    if (!callbacks.immediatePhases) {
      _feedbackTimer = Timer(config.feedbackDelay, _emitFeedback);
    }
  }

  final StreamOpenLifecycle lifecycle;
  final StreamOpenBudgetConfig config;
  final StreamOpenCallbacks callbacks;
  final Future<void> priorCleanup;

  final _stats = _StatsCounter();
  final _searchedKeys = <SourceItemKey>{};
  final Set<StreamOpenBusinessFailure> _businessFailures = <StreamOpenBusinessFailure>{};
  final Set<StreamOpenShardFailure> _shardFailures = <StreamOpenShardFailure>{};
  _Failure? _winner;

  final Completer<void> _stopCompleter = Completer<void>();
  final List<_ActiveOp> _activeOps = <_ActiveOp>[];
  _StopReason? _stopReason;
  Future<void>? _cleanupFuture;
  late final Duration _totalLimit = config.totalTimeout - callbacks.elapsedBeforeOpen;
  late final _ActiveDeadline _total;
  Timer? _feedbackTimer;
  bool _completed = false;

  StreamOpenFeedbackPhase _phase = StreamOpenFeedbackPhase.querying;
  StreamOpenFeedbackPhase get phase => _phase;
  set phase(StreamOpenFeedbackPhase value) {
    if (_phase == value) return;
    _phase = value;
    if (callbacks.immediatePhases) _emitFeedback();
  }

  bool get isStopped => _stopReason != null;

  Future<void> get stopFuture => _stopCompleter.future;

  Future<void> cleanup() => _cleanupFuture ?? Future<void>.value();

  _ActiveOp _newOp(SourceItemRef candidate) {
    final op = _ActiveOp(session: this, candidate: candidate, barrier: callbacks.awaitUnloadBarrier);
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

  void _recordShard(StreamOpenShardFailure shard, {SourceItemKey? source, String? hint}) {
    _recordFailure((source: source, roadIndex: null, shard: shard, code: shard.name,
        hint: hint, iframeDepth: null));
  }

  void _recordRoad(SourceItemKey source, StreamRoadFailure road) {
    _recordFailure((source: source, roadIndex: road.roadIndex, shard: road.shard,
        code: road.code, hint: road.error.userHint, iframeDepth: road.iframeDepth));
  }

  void _recordFailure(_Failure next) {
    final previous = _winner;
    if (previous == null || _failurePriority(next.shard) > _failurePriority(previous.shard)) {
      _winner = next;
    }
    _shardFailures.add(next.shard);
    _stats.shardFailures++;
  }

  void _emitFeedback() {
    if (_completed || isStopped) return;
    callbacks.onFeedback?.call(StreamOpenFeedback(phase: phase, stats: _stats.snapshot()));
  }

  void requestStop(_StopReason reason) {
    if (_stopReason != null) return;
    _stopReason = reason;
    _total.cancel();
    _feedbackTimer?.cancel();
    final ops = List<_ActiveOp>.of(_activeOps);
    _activeOps.clear();
    _cleanupFuture = Future.wait<void>([for (final op in ops) _ignoreErrors(op.abort())]);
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
    return _finishWith(reason == _StopReason.superseded ? StreamOpenOutcome.superseded : StreamOpenOutcome.cancelled);
  }

  StreamOpenResult _finishWith(StreamOpenOutcome outcome, {SourceItemRef? openedSource}) {
    if (!_completed) {
      _completed = true;
      _total.cancel();
      _feedbackTimer?.cancel();
      _activeOps.clear();
      lifecycle._finished(this);
    }
    return StreamOpenResult(
      outcome: outcome,
      openedSource: openedSource,
      stats: _stats.snapshot(),
      businessFailures: Set<StreamOpenBusinessFailure>.unmodifiable(_businessFailures),
      shardFailures: Set<StreamOpenShardFailure>.unmodifiable(_shardFailures),
      failureHint: _winner?.hint?.trim(),
    );
  }
}

final class _StatsCounter {
  int configuredCandidates = 0;
  int selectableCandidates = 0;
  int queriedCandidates = 0, startedProbes = 0, completedProbes = 0, directoryRequests = 0;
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
    startedProbes: startedProbes,
    completedProbes: completedProbes,
    directoryRequests: directoryRequests,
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
