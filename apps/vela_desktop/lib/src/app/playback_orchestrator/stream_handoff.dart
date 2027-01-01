import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../multi_source_playback_coordinator.dart';
import '../stream_discovery/session_models.dart';
import '../stream_partition_binding.dart';
import '../stream_play/index.dart';
import 'stream_navigation.dart';

/// One generation fence owns pending, terminating and active leases.
final class StreamHandoff {
  StreamHandoff({
    required this.coordinator,
    required this.prefetcher,
    required this.networkRevision,
    required this.reader,
    required this.verification,
    required this.onPlayPhaseChanged,
    required this.abortUnconfirmedPlayback,
    required this.discardDanmakuPreload,
  });

  final StreamNavigation navigation = StreamNavigation();
  final MultiSourcePlaybackCoordinator coordinator;
  final StreamNextEpisodePrefetcher? prefetcher;
  final int Function() networkRevision;
  final EnabledRuleReader? Function() reader;
  final StreamRuleVerification verification;
  final VoidCallback? discardDanmakuPreload;
  final Future<void> Function(int generation, Duration timeout)? abortUnconfirmedPlayback;
  final void Function(StreamPlayPhaseState? state)? onPlayPhaseChanged;

  int _attemptSeq = 0;

  int _advanceAttempt() {
    discardDanmakuPreload?.call();
    return ++_attemptSeq;
  }

  int? _cancelledAttempt;
  bool _disposed = false;
  bool _opening = false;
  StreamOpenLifecycle? _lifecycle;
  _PendingStreamHandoff? _pendingHandoff;
  _PendingStreamHandoff? _terminatingHandoff;
  _ActiveStreamPlayback? _activePlayback;
  int? _localAttempt;
  StreamOpenFeedbackPhase? _lastFeedbackPhase;
  String? _attemptRejectionMessage;
  StreamPlayPhaseState? _activePlayPhase;

  bool get hasPendingOpen => _pendingHandoff != null || _opening;
  bool get hasActivePlayback => _activePlayback != null;
  int get attempt => _attemptSeq;
  StreamPlayPhaseState? get activePlayPhase => _activePlayPhase;
  bool get disposed => _disposed;
  bool get opening => _opening;
  int? get cancelledAttempt => _cancelledAttempt;
  String? get rejectionMessage => _attemptRejectionMessage;

  bool confirmed(int attempt) => _activePlayback?.attempt == attempt && _activePlayback!.confirmed;

  bool current(int attempt) => !_disposed && attempt == _attemptSeq &&
      (_opening || (_activePlayback?.attempt == attempt && _activePlayback?.invalidated == false));

  bool validIntent(StreamPlayIntent intent, {bool online = true}) =>
      (intent.detailScope?.isScopeStillValid() ?? true) &&
      (!online || intent.ruleNetworkRevision == networkRevision());

  (int, Future<void>?) beginAttempt() {
    // Revoke the outgoing request before waiting for its lease. Another tap
    // during release owns the newer attempt even if this await finishes last.
    final attempt = _advanceAttempt();
    navigation.dismissNavigationResult();
    if (_opening || _pendingHandoff != null) {
      _lifecycle?.cancel();
      coordinator.cancelPendingOpen();
    }
    verification.cancel();
    _opening = true;
    final previousPending = _pendingHandoff ?? _terminatingHandoff;
    _pendingHandoff = null;
    return (attempt, previousPending == null ? null : _terminatePending(previousPending));
  }

  void reject(String? message) => _attemptRejectionMessage = message;
  void startLocal(int attempt) => _localAttempt = attempt;
  void endLocal(int attempt) {
    if (_localAttempt == attempt) _localAttempt = null;
  }

  void resetFeedback() => _lastFeedbackPhase = null;
  void finishOpening() {
    _opening = false;
    _clearPlayPhase();
  }

  StreamOpenLifecycle startResolution() => _lifecycle = StreamOpenLifecycle();

  void finishResolution(StreamOpenLifecycle lifecycle) {
    _opening = false;
    _lastFeedbackPhase = null;
    _clearPlayPhase();
    if (identical(_lifecycle, lifecycle)) _lifecycle = null;
  }

  Future<void> awaitUnload(SourceItemRef candidate, int attempt) async {
    if (_pendingHandoff?.attempt == attempt || _terminatingHandoff?.attempt == attempt) {
      await _handleUnloadBarrier(candidate, attempt);
    }
  }

  void cancelOpen(SourceItemRef candidate, int attempt) {
    if (attempt == _attemptSeq) _handleOpenCancel(candidate);
  }

  void publishPlayPhase(StreamPlayPhaseState? next) {
    if (_disposed) return;
    if (_activePlayPhase == next) return;
    _activePlayPhase = next;
    onPlayPhaseChanged?.call(next);
  }

  void _clearPlayPhase() {
    publishPlayPhase(null);
  }

  void cancelPending() {
    if (_disposed) return;
    StreamCatalogPreheat.cancelWork(navigation.requested?.workId);
    prefetcher?.cancel();
    verification.cancel();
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
    coordinator.cancelPendingOpen();
  }

  /// Called from PlaybackSession before any media session replacement.
  Future<void> prepareForMediaOpen() async {
    if (_disposed) return;
    final attempt = _attemptSeq;
    final ownHandoff = _pendingHandoff?.attempt == attempt;
    await _releaseActive();
    if (_disposed || _attemptSeq != attempt) return;
    if (!ownHandoff && _localAttempt != attempt) {
      navigation.clearSelection();
      verification.cancel();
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
      navigation.forgetConfirmed();
    }
  }

  Future<void> onStreamGenerationAssigned(int generation, {int? startPositionMs}) async {
    if (verification.activeWebViewChallenge != null) {
      verification.cancel();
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
    if (pending == null || pending.attempt != active.attempt || pending.generation != generation || pending.aborted) {
      return;
    }
    active.confirmed = true;
    coordinator.onVerifiedOutput(generation);
    pending.handoff.onFirstFrame?.call();
    pending.completeOutput(true);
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
    verification.cancel();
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
      coordinator.cancelPendingOpen();
    }
    await _releaseActive();
    if (clearContext) {
      navigation.clearSelection();
      navigation.forgetAll();
    }
  }

  void dispose(VoidCallback detach) {
    if (_disposed) return;
    if (_activePlayPhase != null) {
      _activePlayPhase = null;
      onPlayPhaseChanged?.call(null);
    }
    _disposed = true;
    _terminatingHandoff?.finishStopWait();
    navigation.navigationResult.dispose();
    verification.challenge.dispose();
    detach();
    StreamRuleRoute.clear();
    prefetcher?.dispose();
    verification.cancel();
    verification.disposeBrowser();
    _advanceAttempt();
    final pending = _pendingHandoff;
    _pendingHandoff = null;
    if (pending != null) {
      unawaited(_terminatePending(pending));
    }
    _lifecycle?.cancel();
    _lifecycle = null;
    coordinator.cancelPendingOpen();
    final active = _activePlayback;
    _activePlayback = null;
    if (active != null) {
      active.invalidated = true;
      unawaited(active.releaseOnce());
    }
    navigation.forgetAll();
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

  void handleFeedback(int attempt, StreamOpenFeedback feedback) {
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
      publishPlayPhase(currentPhase.copyWith(phase: mapped));
    }
  }

  Future<bool> handleHandoff({
    required StreamPlayOpenHandoff handoff,
    required LogicalEpisodeKey? local,
    required int attempt,
    required StreamPlayIntent intent,
    required StreamPlayChapter chapter,
    required List<CompiledStreamRule> rules,
  }) async {
    if (_disposed || attempt != _attemptSeq || !validIntent(intent)) {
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
    final rule = ruleForSource(rules, handoff.source);
    final read = reader() ?? intent.readEnabledRules;
    if (rule != null && read != null && !await streamRuleStillEnabled(rule, read)) {
      if (!_disposed && attempt == _attemptSeq) {
        StreamRuleRoute.invalidate(rule.document.id);
        _attemptRejectionMessage = '播放来源规则已更改，请重新选择';
      }
      await handoff.release();
      return false;
    }
    if (_disposed || attempt != _attemptSeq || !validIntent(intent) || handoff.beginPlayerOpen?.call() == false) {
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
      publishPlayPhase(currentPhase.copyWith(phase: StreamPlayPhase.openingStream));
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
    final queue = buildStreamQueue(intent, chapter, handoff.source, local);
    MultiSourcePlaybackResult result;
    try {
      if (_disposed || attempt != _attemptSeq || !validIntent(intent)) {
        await _terminatePending(pending);
        return false;
      }
      result = await coordinator.openStreamCandidate(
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
    final abort = abortUnconfirmedPlayback;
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

  StreamIdentity? _playableIdentity(StreamIdentity identity) {
    if (identity.isolated || identity.conflicted || identity.revoked) {
      return null;
    }
    return identity;
  }
}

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
