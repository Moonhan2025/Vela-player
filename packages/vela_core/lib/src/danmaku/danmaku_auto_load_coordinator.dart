import 'dart:async';

import 'package:meta/meta.dart';

import 'danmaku_binding_cache.dart';
import 'danmaku_pipeline.dart';

/// Wall-clock budgets for C2 progressive danmaku auto-loading.
@immutable
class DanmakuLoadBudgetConfig {
  const DanmakuLoadBudgetConfig({
    this.localSidecarBudget = const Duration(milliseconds: 2500),
    this.sidecarReadyBudget = const Duration(seconds: 15),
    this.totalRemoteBudget = const Duration(seconds: 18),
  });

  /// Maximum wait before Phase 1 (local user + sidecar) returns immediately.
  final Duration localSidecarBudget;

  /// Waiting for local archive selection and service readiness is independent
  /// of the subsequent content deadline.
  final Duration sidecarReadyBudget;

  /// Content lookup and comment fetch share this budget.
  final Duration totalRemoteBudget;
}

/// Phase progression emitted by [DanmakuAutoLoadCoordinator].
enum DanmakuAutoLoadPhase {
  /// Phase 1 settled (within [DanmakuLoadBudgetConfig.localSidecarBudget]).
  localReady,

  /// Phase 2 remote comments arrived within budget and merged on top of Phase 1.
  remoteSupplemented,

  /// Final settlement (either remote finished, timed out, or was skipped).
  completed,
}

/// Cancelable timer handle for deterministic testing without extra deps.
abstract interface class DanmakuCancelableTimer {
  bool get isActive;
  void cancel();
}

typedef DanmakuTimerFactory = DanmakuCancelableTimer Function(
  Duration duration,
  void Function() onTimeout,
);

class _DartTimerAdapter implements DanmakuCancelableTimer {
  _DartTimerAdapter(Duration duration, void Function() onTimeout)
      : _timer = Timer(duration, onTimeout);

  final Timer _timer;

  @override
  bool get isActive => _timer.isActive;

  @override
  void cancel() => _timer.cancel();
}

/// Output of Phase 1 local loading (user comments + adjacent sidecar file).
@immutable
class DanmakuLocalLoadSnapshot {
  const DanmakuLocalLoadSnapshot({
    required this.hasExternalSidecar,
    required this.totalMergedCount,
  });

  static const DanmakuLocalLoadSnapshot empty = DanmakuLocalLoadSnapshot(
    hasExternalSidecar: false,
    totalMergedCount: 0,
  );

  final bool hasExternalSidecar;
  final int totalMergedCount;
}

/// Output of Phase 2 remote resolution (either binding cache hit or match).
@immutable
class DanmakuRemoteFetchSnapshot {
  const DanmakuRemoteFetchSnapshot({
    required this.episodeId,
    required this.label,
    required this.serverUrl,
    required this.serverLabel,
    required this.comments,
    this.fromBindingCache = false,
    this.persistBinding = true,
  });

  final int episodeId;
  final String label;
  final String serverUrl;
  final String serverLabel;
  final List<DanmakuComment> comments;
  final bool fromBindingCache;
  final bool persistBinding;
}

/// Event delivered to the host controller only while [generation] stays current.
@immutable
class DanmakuAutoLoadUpdate {
  const DanmakuAutoLoadUpdate({
    required this.generation,
    required this.phase,
    required this.bindingKey,
    this.localSnapshot,
    this.remoteSnapshot,
    this.hasAnyExternalSource = false,
    this.localTimedOut = false,
    this.remoteTimedOut = false,
  });

  final int generation;
  final DanmakuAutoLoadPhase phase;
  final DanmakuBindingKey bindingKey;
  final DanmakuLocalLoadSnapshot? localSnapshot;
  final DanmakuRemoteFetchSnapshot? remoteSnapshot;
  final bool hasAnyExternalSource;
  final bool localTimedOut;
  final bool remoteTimedOut;
}

/// Handle returned by [DanmakuAutoLoadCoordinator.startLoad].
class DanmakuAutoLoadHandle {
  const DanmakuAutoLoadHandle({
    required this.generation,
    required this.localReady,
    required this.completed,
  });

  final int generation;

  /// Resolves as soon as Phase 1 settles (bounded by `localSidecarBudget`).
  final Future<void> localReady;

  /// Resolves when both local and remote phases settle (bounded by
  /// `totalRemoteBudget`).
  final Future<void> completed;
}

/// Coordinates C2 two-phase progressive danmaku loading with strict episode
/// generation fencing, `(MediaIdentity, episodeKey)` binding cache fast-path,
/// and deterministic budget timers.
class DanmakuAutoLoadCoordinator {
  DanmakuAutoLoadCoordinator({
    this.budgets = const DanmakuLoadBudgetConfig(),
    this.bindingCache,
    DateTime Function()? clock,
    DanmakuTimerFactory? timerFactory,
  })  : _clock = clock ?? DateTime.now,
        _timerFactory = timerFactory ?? _defaultTimerFactory;

  static DanmakuCancelableTimer _defaultTimerFactory(
    Duration duration,
    void Function() onTimeout,
  ) =>
      _DartTimerAdapter(duration, onTimeout);

  final DanmakuLoadBudgetConfig budgets;
  final DanmakuBindingCacheStore? bindingCache;
  final DateTime Function() _clock;
  final DanmakuTimerFactory _timerFactory;

  final List<DanmakuCancelableTimer> _activeTimers = <DanmakuCancelableTimer>[];
  int _generation = 0;
  bool _disposed = false;

  int get currentGeneration => _generation;

  /// Invalidates any in-flight episode load and cancels all budget timers.
  void cancelActive() {
    _generation++;
    _cancelAllTimers();
  }

  /// Starts a new fenced two-phase load, superseding any previous episode.
  DanmakuAutoLoadHandle startLoad({
    required DanmakuBindingKey bindingKey,
    required Future<DanmakuLocalLoadSnapshot> Function() loadLocal,
    required bool queryRemote,
    required Future<DanmakuRemoteFetchSnapshot?> Function(
      DanmakuEpisodeBinding binding,
      Duration remainingBudget,
    ) fetchBoundRemote,
    required Future<DanmakuRemoteFetchSnapshot?> Function(
      Duration remainingBudget,
    )
    autoMatchRemote,
    Future<bool> Function()? prepareRemote,
    Future<void> Function()? joinPreload,
    bool Function()? allowBoundFallback,
    required void Function(DanmakuAutoLoadUpdate update) onUpdate,
  }) {
    if (_disposed) {
      return DanmakuAutoLoadHandle(
        generation: _generation,
        localReady: Future<void>.value(),
        completed: Future<void>.value(),
      );
    }

    final gen = ++_generation;
    _cancelAllTimers();
    var startedAt = _clock();

    final localReadyCompleter = Completer<void>();
    final completedCompleter = Completer<void>();

    var localSettled = false;
    var localTimedOut = false;
    var localSnapshot = DanmakuLocalLoadSnapshot.empty;

    void finishLocal(DanmakuLocalLoadSnapshot snap, {required bool timedOut}) {
      if (localSettled) return;
      localSettled = true;
      localTimedOut = timedOut;
      localSnapshot = snap;
      if (!_isCurrent(gen)) {
        if (!localReadyCompleter.isCompleted) localReadyCompleter.complete();
        if (!completedCompleter.isCompleted) completedCompleter.complete();
        return;
      }
      onUpdate(
        DanmakuAutoLoadUpdate(
          generation: gen,
          phase: DanmakuAutoLoadPhase.localReady,
          bindingKey: bindingKey,
          localSnapshot: snap,
          hasAnyExternalSource: snap.hasExternalSidecar,
          localTimedOut: timedOut,
        ),
      );
      if (!localReadyCompleter.isCompleted) {
        localReadyCompleter.complete();
      }
    }

    // --- Phase 1: Local fast path (bounded by localSidecarBudget) ---
    final localTimer = _registerTimer(budgets.localSidecarBudget, () {
      finishLocal(DanmakuLocalLoadSnapshot.empty, timedOut: true);
    });

    unawaited(
      Future<DanmakuLocalLoadSnapshot>.sync(loadLocal).then(
        (snap) {
          _cancelTimer(localTimer);
          finishLocal(snap, timedOut: false);
        },
        onError: (_) {
          _cancelTimer(localTimer);
          finishLocal(DanmakuLocalLoadSnapshot.empty, timedOut: false);
        },
      ),
    );

    if (!queryRemote) {
      unawaited(
        localReadyCompleter.future.then((_) {
          if (_isCurrent(gen)) {
            onUpdate(
              DanmakuAutoLoadUpdate(
                generation: gen,
                phase: DanmakuAutoLoadPhase.completed,
                bindingKey: bindingKey,
                localSnapshot: localSnapshot,
                hasAnyExternalSource: localSnapshot.hasExternalSidecar,
                localTimedOut: localTimedOut,
              ),
            );
          }
          if (!completedCompleter.isCompleted) {
            completedCompleter.complete();
          }
        }),
      );
      return DanmakuAutoLoadHandle(
        generation: gen,
        localReady: localReadyCompleter.future,
        completed: completedCompleter.future,
      );
    }

    // --- Phase 2: Remote background supplement (bounded by totalRemoteBudget) ---
    var remoteSettled = false;
    DanmakuEpisodeBinding? resolvedBinding;

    DanmakuEpisodeBinding? activeBinding() {
      final entry = bindingKey.isValid ? bindingCache?.get(bindingKey) : null;
      return entry == null || entry.isExpired(_clock()) ? null : entry;
    }

    void finishRemote(
      DanmakuRemoteFetchSnapshot? remote, {
      required bool timedOut,
    }) {
      if (remoteSettled) return;
      remoteSettled = true;
      unawaited(
        localReadyCompleter.future.then((_) {
          if (!_isCurrent(gen)) {
            if (!completedCompleter.isCompleted) {
              completedCompleter.complete();
            }
            return;
          }
          // Local loading may have held this result while the user rebound.
          final binding = activeBinding();
          final hasRemote = remote != null &&
              remote.comments.isNotEmpty &&
              (binding == null ||
                  !binding.isManual ||
                  (remote.fromBindingCache &&
                      // Re-resolving the same selection can issue a new ID.
                      identical(binding, resolvedBinding) &&
                      remote.serverUrl == binding.serverUrl));
          if (hasRemote) {
            onUpdate(
              DanmakuAutoLoadUpdate(
                generation: gen,
                phase: DanmakuAutoLoadPhase.remoteSupplemented,
                bindingKey: bindingKey,
                localSnapshot: localSnapshot,
                remoteSnapshot: remote,
                hasAnyExternalSource: true,
                localTimedOut: localTimedOut,
              ),
            );
          }
          onUpdate(
            DanmakuAutoLoadUpdate(
              generation: gen,
              phase: DanmakuAutoLoadPhase.completed,
              bindingKey: bindingKey,
              localSnapshot: localSnapshot,
              remoteSnapshot: hasRemote ? remote : null,
              hasAnyExternalSource:
                  localSnapshot.hasExternalSidecar || hasRemote,
              localTimedOut: localTimedOut,
              remoteTimedOut: timedOut,
            ),
          );
          if (!completedCompleter.isCompleted) {
            completedCompleter.complete();
          }
        }),
      );
    }

    Duration remainingRemoteBudget() {
      final elapsed = _clock().difference(startedAt);
      final left = budgets.totalRemoteBudget - elapsed;
      return left <= Duration.zero ? Duration.zero : left;
    }

    var remoteTimer = _registerTimer(
      prepareRemote == null
          ? budgets.totalRemoteBudget
          : budgets.sidecarReadyBudget,
      () {
        finishRemote(null, timedOut: true);
      },
    );

    unawaited(
      Future<void>(() async {
        try {
          if (prepareRemote != null) {
            final ready = await prepareRemote();
            if (!_isCurrent(gen) || remoteSettled) return;
            _cancelTimer(remoteTimer);
            if (!ready) {
              finishRemote(null, timedOut: false);
              return;
            }
            // Readiness, bounded speculation and the formal lookup have
            // independent clocks. A cancelled join cannot restart this load.
            if (joinPreload != null) {
              await joinPreload();
              if (!_isCurrent(gen) || remoteSettled) return;
            }
            startedAt = _clock();
            remoteTimer = _registerTimer(budgets.totalRemoteBudget, () {
              finishRemote(null, timedOut: true);
            });
          }
          DanmakuRemoteFetchSnapshot? result;
          final cache = bindingCache;
          final cached = activeBinding();

          if (cached != null) {
            final budget = remainingRemoteBudget();
            if (budget > Duration.zero && _isCurrent(gen) && !remoteSettled) {
              try {
                final bound = await fetchBoundRemote(cached, budget);
                if (bound != null && bound.comments.isNotEmpty) {
                  resolvedBinding = cached;
                  result = DanmakuRemoteFetchSnapshot(
                    episodeId: bound.episodeId,
                    label: bound.label,
                    serverUrl: bound.serverUrl,
                    serverLabel: bound.serverLabel,
                    comments: bound.comments,
                    fromBindingCache: true,
                  );
                }
              } catch (_) {
                // Only automatic bindings may fall back after a failed fetch.
              }
            }
          }

          if (result == null &&
              _isCurrent(gen) &&
              !remoteSettled &&
              cached?.isManual != true &&
              activeBinding()?.isManual != true &&
              (cached == null || (allowBoundFallback?.call() ?? true))) {
            final budget = remainingRemoteBudget();
            if (budget > Duration.zero) {
              try {
                final matched = await autoMatchRemote(budget);
                if (matched != null && matched.comments.isNotEmpty) {
                  result = matched;
                  // Persist auto binding without overwriting an explicit manual
                  // user override for this episode. Re-read the cache now: a
                  // manual binding saved while this match was in flight must
                  // win, so the pre-flight snapshot alone is not enough.
                  if (matched.persistBinding && cache != null &&
                      bindingKey.isValid &&
                      _isCurrent(gen) &&
                      !remoteSettled &&
                      cache.get(bindingKey)?.isManual != true) {
                    await cache.put(
                      DanmakuEpisodeBinding(
                        mediaCanonicalId: bindingKey.mediaCanonicalId,
                        episodeKey: bindingKey.episodeKey,
                        episodeId: matched.episodeId,
                        label: matched.label,
                        serverUrl: matched.serverUrl,
                        serverLabel: matched.serverLabel,
                        updatedAt: _clock(),
                        isManual: false,
                      ),
                    );
                  }
                }
              } catch (_) {
                result = null;
              }
            }
          }

          _cancelTimer(remoteTimer);
          finishRemote(result, timedOut: false);
        } catch (_) {
          _cancelTimer(remoteTimer);
          finishRemote(null, timedOut: false);
        }
      }),
    );

    return DanmakuAutoLoadHandle(
      generation: gen,
      localReady: localReadyCompleter.future,
      completed: completedCompleter.future,
    );
  }

  bool _isCurrent(int gen) => !_disposed && gen == _generation;

  DanmakuCancelableTimer _registerTimer(
    Duration duration,
    void Function() onTimeout,
  ) {
    late final DanmakuCancelableTimer timer;
    timer = _timerFactory(duration, () {
      _activeTimers.remove(timer);
      onTimeout();
    });
    _activeTimers.add(timer);
    return timer;
  }

  void _cancelTimer(DanmakuCancelableTimer timer) {
    _activeTimers.remove(timer);
    if (timer.isActive) {
      timer.cancel();
    }
  }

  void _cancelAllTimers() {
    for (final timer in List<DanmakuCancelableTimer>.of(_activeTimers)) {
      if (timer.isActive) {
        timer.cancel();
      }
    }
    _activeTimers.clear();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancelActive();
  }
}

