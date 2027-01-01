import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';

final LogicalEpisodeKey _episode = LogicalEpisodeKey('orbit', 's01e02');

SourceItemRef _item(String id, {String series = 'orbit', String episode = 's01e02'}) => SourceItemRef(
  endpointId: 'ep-$id',
  providerItemId: 'item-$id',
  kind: MediaSourceKind.localFile,
  locator: '$id.mkv',
  seriesCanonicalId: series,
  episodeKey: episode,
);

StreamOpenIntent _intent(
  List<SourceItemRef> candidates, {
  LogicalEpisodeKey? episode,
  SourceItemKey? manual,
  Map<SourceItemKey, StreamIdentity> streams = const {},
  StreamIdentity? reference,
  SourceItemKey? lastSource,
  Set<String> disabledEndpoints = const {},
  Set<SourceItemKey> failed = const {},
  Map<SourceItemKey, SourceItemFacts> facts = const {},
  bool automatic = false,
  bool isPlaying = false,
}) {
  final key = episode ?? _episode;
  return StreamOpenIntent(
    episode: key,
    candidates: candidates,
    selection: SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
      manualSource: manual,
      lastSource: lastSource,
      streamIdentities: streams,
      referenceStream: reference,
      disabledEndpoints: disabledEndpoints,
      failed: failed,
      facts: facts,
    ),
    automatic: automatic,
    isPlaying: isPlaying,
  );
}

StreamOpenCallbacks _callbacks({
  required Future<StreamProbeResult> Function(SourceItemRef candidate, StreamOpenTaskControl control) probe,
  Future<StreamResolvedRequest> Function(SourceItemRef candidate, StreamOpenTaskControl control)? resolve,
  Future<StreamOpenAttemptResult> Function(SourceItemRef candidate, StreamResolvedRequest request, StreamOpenTaskControl control)?
  open,
  Future<bool> Function(SourceItemRef candidate, StreamOpenTaskControl control)? refreshAuth,
  Future<void> Function(SourceItemRef candidate)? barrier,
  void Function(StreamOpenFeedback feedback)? feedback,
}) => StreamOpenCallbacks(
  probe: probe,
  resolve: resolve ?? (candidate, control) async => StreamResolvedRequest(sourceKey: candidate.key),
  open: open ?? (candidate, request, control) async => const StreamOpenAttemptResult.opened(),
  refreshAuth: refreshAuth,
  awaitUnloadBarrier: barrier,
  onFeedback: feedback,
);

Future<void> _pump([int turns = 5]) async {
  for (var i = 0; i < turns; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

final class _HintedFailure implements Exception, StreamOpenFailureHint {
  const _HintedFailure(this.userHint);
  @override
  final String userHint;
}

void main() {
  testWidgets('Helium probe completing at the round boundary survives query expiry', (tester) async {
    final a = _item('a'), b = _item('b');
    final second = Completer<StreamProbeResult>();
    var releases = 0;
    final attempts = <SourceItemKey>[];
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a, b]),
      callbacks: StreamOpenCallbacks(
        singleWinner: true,
        probe: (item, control) async {
          if (item.key == a.key) return const StreamProbeResult.matched();
          control.registerClose(() async { releases++; });
          return second.future;
        },
        resolve: (item, control) async {
          if (item.key == a.key) {
            // Deliver B between A's resolve and the round stop notification.
            scheduleMicrotask(() => scheduleMicrotask(() =>
                second.complete(const StreamProbeResult.matched())));
          }
          return StreamResolvedRequest(sourceKey: item.key);
        },
        open: (item, request, control) async {
          attempts.add(item.key);
          if (item.key == b.key) return const StreamOpenAttemptResult.opened();
          await Future<void>.delayed(const Duration(seconds: 13));
          return const StreamOpenAttemptResult.business(StreamOpenBusinessFailure.rejected);
        },
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 13));
    final result = await future;
    expect(attempts, [a.key, b.key]);
    expect(result.stats.startedProbes, 2);
    expect(result.stats.completedProbes, 2);
    expect(result.stats.qualifiedCandidates, 2);
    expect(releases, 1);
  });
  test('throwing open unloads once and releases even if the barrier fails', () async {
    final events = <String>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([_item('failed')]),
      callbacks: _callbacks(
        probe: (_, _) async => const StreamProbeResult.matched(),
        open: (_, _, control) async {
          control.registerClose(() async => events.add('cancel'));
          control.releaseAfterUnload(() async => events.add('release'));
          throw StateError('open failed');
        },
        barrier: (_) async {
          events.add('unload');
          throw StateError('stop failed');
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, contains(StreamOpenShardFailure.unloadBarrierFailed));
    expect(events, ['cancel', 'unload', 'release']);
  });

  test('defaults and candidate statistics stay distinct', () async {
    const config = StreamOpenBudgetConfig();
    expect(config.maxConcurrentProbes, 6);
    expect(config.maxProbes, isNull);
    expect(config.queryTimeout, const Duration(seconds: 12));
    expect(config.maxOpenAttempts, 3);
    expect(config.maxAuthRefreshes, 1);
    expect(config.resolveTimeout, const Duration(seconds: 10));
    expect(config.outputTimeout, const Duration(seconds: 18));
    expect(config.totalTimeout, const Duration(seconds: 30));
    expect(config.feedbackDelay, const Duration(seconds: 2));

    final candidates = [for (var i = 0; i < 5; i++) _item('c$i')];
    final firstProbe = Completer<void>();
    final fastProbes = Completer<void>();
    var fastCount = 0;
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          if (candidate.key == candidates.first.key) {
            await firstProbe.future;
          } else {
            fastCount++;
            if (fastCount == 4 && !fastProbes.isCompleted) {
              fastProbes.complete();
            }
          }
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async => const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid),
      ),
    );
    await fastProbes.future;
    await _pump();
    firstProbe.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.stats.configuredCandidates, 5);
    expect(result.stats.selectableCandidates, 5);
    expect(result.stats.queriedCandidates, 5);
    expect(result.stats.qualifiedCandidates, 4);
    expect(result.stats.qualifiedAttempts, inInclusiveRange(3, 4));
    expect(result.stats.openAttempts, 3);
    expect(result.shardFailures, {StreamOpenShardFailure.outputInvalid});
    expect(result.stats.shardFailures, 3);
    expect(result.businessFailures, isEmpty);
  });

  test('explicit four-probe budget overrides the six-probe default', () async {
    final candidates = [for (var i = 0; i < 5; i++) _item('n$i')];
    final gates = <SourceItemKey, Completer<void>>{for (final candidate in candidates) candidate.key: Completer<void>()};
    final started = <SourceItemKey>[];
    final openGate = Completer<void>();
    var active = 0;
    var peak = 0;
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      config: const StreamOpenBudgetConfig(maxConcurrentProbes: 4),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          started.add(candidate.key);
          active++;
          if (active > peak) peak = active;
          await gates[candidate.key]!.future;
          active--;
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async {
          await openGate.future;
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    await _pump();
    expect(started.length, 4);
    expect(peak, 4);
    gates[candidates[0].key]!.complete();
    gates[candidates[1].key]!.complete();
    await _pump();
    expect(started.length, 5);
    expect(peak, 4);
    gates[candidates[2].key]!.complete();
    gates[candidates[3].key]!.complete();
    await _pump();
    expect(started.length, 5);
    gates[candidates[4].key]!.complete();
    await _pump();
    openGate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, candidates.first.key);
    expect(peak, 4);
  });

  test('wrong work season and episode never consume open attempts', () async {
    final candidates = [for (var i = 0; i < 4; i++) _item('w$i')];
    final probed = <SourceItemKey>[];
    final opened = <SourceItemKey>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          probed.add(candidate.key);
          final index = candidates.indexWhere((c) => c.key == candidate.key);
          return switch (index) {
            0 => const StreamProbeResult.wrongWork(),
            1 => const StreamProbeResult.wrongSeason(),
            2 => const StreamProbeResult.wrongEpisode(),
            _ => const StreamProbeResult.matched(),
          };
        },
        open: (candidate, request, control) async {
          opened.add(candidate.key);
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    expect(probed, [for (final candidate in candidates) candidate.key]);
    expect(opened, [candidates[3].key]);
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, candidates[3].key);
    expect(result.stats.configuredCandidates, 4);
    expect(result.stats.queriedCandidates, 4);
    expect(result.stats.qualifiedCandidates, 1);
    expect(result.stats.qualifiedAttempts, 1);
    expect(result.stats.openAttempts, 1);
    expect(result.businessFailures, {
      StreamOpenBusinessFailure.wrongWork,
      StreamOpenBusinessFailure.wrongSeason,
      StreamOpenBusinessFailure.wrongEpisode,
    });
    expect(result.stats.businessFailures, 3);
    expect(result.shardFailures, isEmpty);
  });

  test('query count limit is independent from candidate configuration', () async {
    final candidates = [for (var i = 0; i < 4; i++) _item('q$i')];
    final probed = <SourceItemKey>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          probed.add(candidate.key);
          return candidate.key == candidates[3].key ? const StreamProbeResult.matched() : const StreamProbeResult.wrongWork();
        },
      ),
      config: const StreamOpenBudgetConfig(maxProbes: 3),
    );
    expect(probed.length, 3);
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.stats.configuredCandidates, 4);
    expect(result.stats.selectableCandidates, 4);
    expect(result.stats.queriedCandidates, 3);
    expect(result.stats.qualifiedCandidates, 0);
    expect(result.stats.openAttempts, 0);
    expect(result.businessFailures, {StreamOpenBusinessFailure.wrongWork});
    expect(result.shardFailures, isEmpty);
  });

  test('query has its own total timeout and closes in-flight probes', () async {
    final candidates = [for (var i = 0; i < 4; i++) _item('t$i')];
    final barriers = <SourceItemKey>[];
    final closes = <SourceItemKey>[];
    final pending = <Completer<void>>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          final index = candidates.indexWhere((c) => c.key == candidate.key);
          if (index < 2) return const StreamProbeResult.wrongWork();
          final gate = Completer<void>();
          pending.add(gate);
          control.registerClose(() async {
            closes.add(candidate.key);
          });
          await gate.future;
          return const StreamProbeResult.matched();
        },
        barrier: (candidate) async {
          barriers.add(candidate.key);
        },
      ),
      config: const StreamOpenBudgetConfig(queryTimeout: Duration(milliseconds: 40)),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.stats.queriedCandidates, 4);
    expect(result.stats.qualifiedCandidates, 0);
    expect(result.stats.openAttempts, 0);
    expect(result.businessFailures, {StreamOpenBusinessFailure.wrongWork});
    expect(result.shardFailures, {StreamOpenShardFailure.probeTimeout});
    expect(result.stats.shardFailures, 2);
    expect(closes.toSet(), {candidates[2].key, candidates[3].key});
    expect(barriers.toSet(), {candidates[2].key, candidates[3].key});
    for (final gate in pending) {
      if (!gate.isCompleted) gate.complete();
    }
  });

  test('resolve timeout closes request and waits unload barrier before next open', () async {
    final a = _item('ra');
    final b = _item('rb');
    final events = <String>[];
    final barrierGate = Completer<void>();
    final resultFuture = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        resolve: (candidate, control) async {
          if (candidate.key == a.key) {
            control.registerClose(() async {
              events.add('close-a');
            });
            await Completer<void>().future;
          }
          return StreamResolvedRequest(sourceKey: candidate.key);
        },
        open: (candidate, request, control) async {
          events.add('open-${candidate.providerItemId}');
          return const StreamOpenAttemptResult.opened();
        },
        barrier: (candidate) async {
          events.add('barrier-${candidate.providerItemId}');
          if (candidate.key == a.key) await barrierGate.future;
          events.add('barrier-done-${candidate.providerItemId}');
        },
      ),
      config: const StreamOpenBudgetConfig(maxConcurrentResolves: 1, resolveTimeout: Duration(milliseconds: 30)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 55));
    expect(events, contains('close-a'));
    expect(events, isNot(contains('open-item-rb')));
    barrierGate.complete();
    final result = await resultFuture;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, b.key);
    expect(result.stats.qualifiedAttempts, 2);
    expect(result.stats.openAttempts, 1);
    expect(result.shardFailures, {StreamOpenShardFailure.resolveTimeout});
    expect(events.indexOf('close-a'), lessThan(events.indexOf('barrier-item-ra')));
    expect(events.indexOf('barrier-done-item-ra'), lessThan(events.indexOf('open-item-rb')));
  });

  test('valid output timeout closes request and waits barrier before next open', () async {
    final a = _item('oa');
    final b = _item('ob');
    final events = <String>[];
    final barrierGate = Completer<void>();
    final resultFuture = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async {
          if (candidate.key == a.key) {
            events.add('open-a');
            control.registerClose(() async {
              events.add('close-a');
            });
            await Completer<void>().future;
          }
          events.add('open-b');
          return const StreamOpenAttemptResult.opened();
        },
        barrier: (candidate) async {
          events.add('barrier-${candidate.providerItemId}');
          if (candidate.key == a.key) await barrierGate.future;
          events.add('barrier-done-${candidate.providerItemId}');
        },
      ),
      config: const StreamOpenBudgetConfig(outputTimeout: Duration(milliseconds: 30)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 55));
    expect(events, ['open-a', 'close-a', 'barrier-item-oa']);
    barrierGate.complete();
    final result = await resultFuture;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, b.key);
    expect(result.stats.openAttempts, 2);
    expect(result.shardFailures, {StreamOpenShardFailure.outputTimeout});
    expect(events, ['open-a', 'close-a', 'barrier-item-oa', 'barrier-done-item-oa', 'open-b']);
  });

  test('total budget cancels active work and reports total timeout', () async {
    final a = _item('xa');
    var closed = false;
    final started = Completer<void>();
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        resolve: (candidate, control) async {
          control.registerClose(() async {
            closed = true;
          });
          started.complete();
          await Completer<void>().future;
          return StreamResolvedRequest(sourceKey: candidate.key);
        },
      ),
      config: const StreamOpenBudgetConfig(totalTimeout: Duration(milliseconds: 40)),
    );
    expect(started.isCompleted, isTrue);
    expect(closed, isTrue);
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, {StreamOpenShardFailure.totalTimeout});
    expect(result.stats.openAttempts, 0);
    expect(result.stats.qualifiedAttempts, 1);
  });

  test('cancel closes active open request and waits for unload barrier', () async {
    final a = _item('ca');
    final b = _item('cb');
    final lifecycle = StreamOpenLifecycle();
    final openStarted = Completer<void>();
    final barrierGate = Completer<void>();
    final events = <String>[];
    var completed = false;
    StreamOpenOutcome? outcome;
    final resultFuture = openStreamWithBudget(
      lifecycle: lifecycle,
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async {
          events.add('open');
          control.registerClose(() async {
            events.add('close');
          });
          if (!openStarted.isCompleted) openStarted.complete();
          await Completer<void>().future;
          return const StreamOpenAttemptResult.opened();
        },
        barrier: (candidate) async {
          events.add('barrier');
          await barrierGate.future;
          events.add('barrier-done');
        },
      ),
    );
    unawaited(
      resultFuture.then((value) {
        completed = true;
        outcome = value.outcome;
      }),
    );
    await openStarted.future;
    lifecycle.cancel();
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(completed, isFalse);
    expect(events, ['open', 'close', 'barrier']);
    barrierGate.complete();
    await resultFuture;
    expect(outcome, StreamOpenOutcome.cancelled);
    expect(events, ['open', 'close', 'barrier', 'barrier-done']);
  });

  test('auth refresh once counts toward open attempts', () async {
    final a = _item('aa');
    var openCalls = 0;
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async {
          openCalls++;
          return openCalls == 1 ? const StreamOpenAttemptResult.authRequired() : const StreamOpenAttemptResult.opened();
        },
        refreshAuth: (candidate, control) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, a.key);
    expect(result.stats.authRefreshes, 1);
    expect(result.stats.openAttempts, 2);
    expect(result.businessFailures, isEmpty);
  });

  test('auth refresh is not repeated and remaining attempts continue', () async {
    final a = _item('ab');
    final b = _item('bb');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async {
          if (candidate.key == a.key) {
            return const StreamOpenAttemptResult.authRequired();
          }
          return const StreamOpenAttemptResult.opened();
        },
        refreshAuth: (candidate, control) async => true,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, b.key);
    expect(result.stats.authRefreshes, 1);
    expect(result.stats.openAttempts, 3);
    expect(result.businessFailures, {StreamOpenBusinessFailure.authenticationRequired});
  });

  test('failed auth refresh reports sanitized business failure', () async {
    final a = _item('ac');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async => const StreamOpenAttemptResult.authRequired(),
        refreshAuth: (candidate, control) async => false,
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.authenticationRefreshFailed});
    expect(result.stats.authRefreshes, 1);
    expect(result.stats.openAttempts, 1);
  });

  test('superseded intents cannot open or steal after late results', () async {
    final a = _item('seq-a');
    final b = _item('seq-b');
    final c = _item('seq-c');
    final lifecycle = StreamOpenLifecycle();
    final gates = <SourceItemKey, Completer<void>>{a.key: Completer<void>(), b.key: Completer<void>(), c.key: Completer<void>()};
    final openOrder = <SourceItemKey>[];
    StreamOpenCallbacks buildCallbacks() => _callbacks(
      probe: (candidate, control) async {
        await gates[candidate.key]!.future;
        return const StreamProbeResult.matched();
      },
      open: (candidate, request, control) async {
        openOrder.add(candidate.key);
        return const StreamOpenAttemptResult.opened();
      },
    );
    final futureA = openStreamWithBudget(lifecycle: lifecycle, intent: _intent([a]), callbacks: buildCallbacks());
    await _pump();
    final futureB = openStreamWithBudget(lifecycle: lifecycle, intent: _intent([b]), callbacks: buildCallbacks());
    final resultA = await futureA;
    expect(resultA.outcome, StreamOpenOutcome.superseded);
    await _pump();
    final futureC = openStreamWithBudget(lifecycle: lifecycle, intent: _intent([c]), callbacks: buildCallbacks());
    final resultB = await futureB;
    expect(resultB.outcome, StreamOpenOutcome.superseded);
    gates[c.key]!.complete();
    final resultC = await futureC;
    expect(resultC.outcome, StreamOpenOutcome.opened);
    expect(resultC.openedSource?.key, c.key);
    gates[a.key]!.complete();
    gates[b.key]!.complete();
    await _pump();
    expect(openOrder, [c.key]);
    expect(resultA.stats.openAttempts, 0);
    expect(resultB.stats.openAttempts, 0);
  });

  test('manual candidate wins priority over late arriving auto candidate', () async {
    final auto = _item('ma');
    final manual = _item('mm');
    final manualGate = Completer<void>();
    final openOrder = <SourceItemKey>[];
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([auto, manual], manual: manual.key),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          if (candidate.key == manual.key) {
            await manualGate.future;
          }
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async {
          openOrder.add(candidate.key);
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(openOrder, isEmpty);
    manualGate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, manual.key);
    expect(openOrder, [manual.key]);
  });

  test('manual intent supersedes automatic intent and ignores late probe', () async {
    final auto = _item('ia');
    final manual = _item('im');
    final lifecycle = StreamOpenLifecycle();
    final autoGate = Completer<void>();
    final openOrder = <SourceItemKey>[];
    StreamOpenCallbacks buildCallbacks() => _callbacks(
      probe: (candidate, control) async {
        if (candidate.key == auto.key) await autoGate.future;
        return const StreamProbeResult.matched();
      },
      open: (candidate, request, control) async {
        openOrder.add(candidate.key);
        return const StreamOpenAttemptResult.opened();
      },
    );
    final autoFuture = openStreamWithBudget(
      lifecycle: lifecycle,
      intent: _intent([auto], automatic: true),
      callbacks: buildCallbacks(),
    );
    await _pump();
    final manualFuture = openStreamWithBudget(
      lifecycle: lifecycle,
      intent: _intent([manual], manual: manual.key),
      callbacks: buildCallbacks(),
    );
    final autoResult = await autoFuture;
    expect(autoResult.outcome, StreamOpenOutcome.superseded);
    final manualResult = await manualFuture;
    expect(manualResult.outcome, StreamOpenOutcome.opened);
    expect(manualResult.openedSource?.key, manual.key);
    autoGate.complete();
    await _pump();
    expect(openOrder, [manual.key]);
  });

  test('automatic failover while playing never crosses unknown or different versions', () async {
    final same = _item('same');
    final unknown = _item('unknown');
    final noIdentity = _item('noid');
    final other = _item('other');
    final current = _item('current');
    final timeline = StreamTimelineEvidence(fingerprint: 'timeline-r1', trackId: 'track-1', trusted: true);
    final reference = StreamIdentity(
      episode: _episode,
      sourceKey: current.key,
      assetRevision: 'r1',
      bindingRevision: 'b1',
      timeline: timeline,
    );
    final streams = <SourceItemKey, StreamIdentity>{
      current.key: reference,
      same.key: StreamIdentity(
        episode: _episode,
        sourceKey: same.key,
        assetRevision: 'r1',
        bindingRevision: 'b1',
        timeline: timeline,
      ),
      unknown.key: StreamIdentity(episode: _episode, sourceKey: unknown.key, assetRevision: null, bindingRevision: 'b1'),
      other.key: StreamIdentity(episode: _episode, sourceKey: other.key, assetRevision: 'r2', bindingRevision: 'b1'),
    };
    final probed = <SourceItemKey>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(
        [unknown, noIdentity, other, same],
        streams: streams,
        reference: reference,
        lastSource: current.key,
        automatic: true,
        isPlaying: true,
      ),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          probed.add(candidate.key);
          return const StreamProbeResult.matched();
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, same.key);
    expect(probed, [same.key]);
    expect(result.stats.configuredCandidates, 4);
    expect(result.stats.selectableCandidates, 1);

    final blocked = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(
        [unknown, noIdentity, other],
        streams: streams,
        reference: reference,
        lastSource: current.key,
        automatic: true,
        isPlaying: true,
      ),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          probed.add(candidate.key);
          return const StreamProbeResult.matched();
        },
      ),
    );
    expect(blocked.outcome, StreamOpenOutcome.failed);
    expect(blocked.businessFailures, {StreamOpenBusinessFailure.crossVersionBlocked});
    expect(blocked.stats.queriedCandidates, 0);
    expect(blocked.stats.openAttempts, 0);

    final manual = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([other], streams: streams, reference: reference, lastSource: current.key, automatic: false, isPlaying: true),
      callbacks: _callbacks(probe: (candidate, control) async => const StreamProbeResult.matched()),
    );
    expect(manual.outcome, StreamOpenOutcome.opened);
    expect(manual.openedSource?.key, other.key);
  });

  test('business and shard failures are sanitized and counted separately', () async {
    final candidates = [for (var i = 0; i < 4; i++) _item('f$i')];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(candidates),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          final index = candidates.indexWhere((c) => c.key == candidate.key);
          return switch (index) {
            0 => const StreamProbeResult.wrongWork(),
            1 => const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
            2 => const StreamProbeResult.wrongSeason(),
            _ => const StreamProbeResult.wrongEpisode(),
          };
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {
      StreamOpenBusinessFailure.wrongWork,
      StreamOpenBusinessFailure.wrongSeason,
      StreamOpenBusinessFailure.wrongEpisode,
    });
    expect(result.shardFailures, {StreamOpenShardFailure.probeTransport});
    expect(result.stats.queriedCandidates, 4);
    expect(result.stats.qualifiedCandidates, 0);
    expect(result.stats.openAttempts, 0);
    expect(result.stats.businessFailures, 3);
    expect(result.stats.shardFailures, 1);
  });

  test('open rejections stay classified as business or shard enums', () async {
    final a = _item('ba');
    final b = _item('bb');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        open: (candidate, request, control) async {
          if (candidate.key == a.key) {
            return const StreamOpenAttemptResult.business(StreamOpenBusinessFailure.rejected);
          }
          return const StreamOpenAttemptResult.shard(StreamOpenShardFailure.outputInvalid);
        },
      ),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.rejected});
    expect(result.shardFailures, {StreamOpenShardFailure.outputInvalid});
    expect(result.stats.openAttempts, 2);
    expect(result.stats.businessFailures, 1);
    expect(result.stats.shardFailures, 1);
  });

  test('feedback fires once at the delay while work remains pending', () async {
    final a = _item('fb');
    final gate = Completer<void>();
    final updates = <StreamOpenFeedback>[];
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          await gate.future;
          return const StreamProbeResult.matched();
        },
        feedback: updates.add,
      ),
      config: const StreamOpenBudgetConfig(feedbackDelay: Duration(milliseconds: 25)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(updates, hasLength(1));
    expect(updates.single.phase, StreamOpenFeedbackPhase.querying);
    gate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(updates, hasLength(1));
  });

  test('no feedback is emitted when open completes before the delay', () async {
    final a = _item('fc');
    final updates = <StreamOpenFeedback>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(probe: (candidate, control) async => const StreamProbeResult.matched(), feedback: updates.add),
      config: const StreamOpenBudgetConfig(feedbackDelay: Duration(milliseconds: 100)),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(updates, isEmpty);
  });

  test('source selection policy filters configured candidates before probing', () async {
    final failedItem = _item('sa');
    final disabled = _item('sb');
    final offline = _item('sc');
    final good = _item('sd');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent(
        [failedItem, disabled, offline, good],
        failed: {failedItem.key},
        disabledEndpoints: {disabled.endpointId},
        facts: {offline.key: SourceItemFacts(sourceKey: offline.key, availability: SourceItemAvailability.offline)},
      ),
      callbacks: _callbacks(probe: (candidate, control) async => const StreamProbeResult.matched()),
    );
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, good.key);
    expect(result.stats.configuredCandidates, 4);
    expect(result.stats.selectableCandidates, 1);
    expect(result.stats.queriedCandidates, 1);
    expect(result.stats.openAttempts, 1);
  });

  test('no selectable candidate reports a sanitized business failure', () async {
    final otherEpisode = _item('se', episode: 's01e09');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([otherEpisode]),
      callbacks: _callbacks(probe: (candidate, control) async => const StreamProbeResult.matched()),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.noQualifiedCandidate});
    expect(result.stats.configuredCandidates, 1);
    expect(result.stats.selectableCandidates, 0);
    expect(result.stats.queriedCandidates, 0);
    expect(result.stats.openAttempts, 0);
  });

  test('unconfirmed cross-source same r1 asset cannot auto inherit', () async {
    final same = _item('r1-same');
    final current = _item('r1-current');
    final reference = StreamIdentity(episode: _episode, sourceKey: current.key, assetRevision: 'r1', bindingRevision: 'b1');
    final streams = <SourceItemKey, StreamIdentity>{
      current.key: reference,
      same.key: StreamIdentity(episode: _episode, sourceKey: same.key, assetRevision: 'r1', bindingRevision: 'b1'),
    };
    var probed = false;
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([same], streams: streams, reference: reference, lastSource: current.key, automatic: true, isPlaying: true),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          probed = true;
          return const StreamProbeResult.matched();
        },
      ),
    );
    expect(probed, isFalse);
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.businessFailures, {StreamOpenBusinessFailure.crossVersionBlocked});
    expect(result.stats.selectableCandidates, 0);
    expect(result.stats.queriedCandidates, 0);
    expect(result.stats.openAttempts, 0);
  });

  test('highest priority qualified candidate opens without waiting for slow lower probe', () async {
    final fast = _item('fast');
    final slow = _item('slow');
    final slowGate = Completer<void>();
    var slowClosed = false;
    final opened = <SourceItemKey>[];
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([fast, slow]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          if (candidate.key == fast.key) {
            return const StreamProbeResult.matched();
          }
          control.registerClose(() async {
            slowClosed = true;
          });
          await slowGate.future;
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async {
          opened.add(candidate.key);
          return const StreamOpenAttemptResult.opened();
        },
      ),
    ).timeout(const Duration(milliseconds: 500));
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, fast.key);
    expect(opened, [fast.key]);
    expect(slowClosed, isTrue);
    if (!slowGate.isCompleted) slowGate.complete();
  });

  test('slow higher priority probe cannot delay lower priority', () async {
    final high = _item('high');
    final low = _item('low');
    final gate = Completer<void>();
    final opened = <SourceItemKey>[];
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([high, low]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          if (candidate.key == high.key) {
            await gate.future;
            return const StreamProbeResult.wrongWork();
          }
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async {
          opened.add(candidate.key);
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(opened, [low.key]);
    gate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, low.key);
    expect(opened, [low.key]);
  });

  test('failed manual probe falls back without preempting active manual check', () async {
    final auto = _item('m-auto');
    final manual = _item('m-manual');
    final manualGate = Completer<void>();
    final openOrder = <SourceItemKey>[];
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([auto, manual], manual: manual.key),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          if (candidate.key == manual.key) {
            await manualGate.future;
            return const StreamProbeResult.wrongWork();
          }
          return const StreamProbeResult.matched();
        },
        open: (candidate, request, control) async {
          openOrder.add(candidate.key);
          return const StreamOpenAttemptResult.opened();
        },
      ),
    );
    await _pump();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(openOrder, isEmpty);
    manualGate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(result.openedSource?.key, auto.key);
    expect(openOrder, [auto.key]);
  });

  test('cancel aborts unfinished probes and waits unload barrier', () async {
    final a = _item('pca');
    final b = _item('pcb');
    final lifecycle = StreamOpenLifecycle();
    final probeStarted = Completer<void>();
    final barrierGate = Completer<void>();
    final events = <String>[];
    var completed = false;
    StreamOpenOutcome? outcome;
    final future = openStreamWithBudget(
      lifecycle: lifecycle,
      intent: _intent([a, b]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          control.registerClose(() async {
            events.add('close-${candidate.providerItemId}');
          });
          if (!probeStarted.isCompleted) probeStarted.complete();
          await Completer<void>().future;
          return const StreamProbeResult.matched();
        },
        barrier: (candidate) async {
          events.add('barrier-${candidate.providerItemId}');
          await barrierGate.future;
          events.add('barrier-done-${candidate.providerItemId}');
        },
      ),
    );
    unawaited(
      future.then((value) {
        completed = true;
        outcome = value.outcome;
      }),
    );
    await probeStarted.future;
    await _pump();
    lifecycle.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(completed, isFalse);
    expect(events, containsAll(<String>['close-item-pca', 'close-item-pcb', 'barrier-item-pca', 'barrier-item-pcb']));
    expect(events.where((event) => event.startsWith('barrier-done')).isEmpty, isTrue);
    barrierGate.complete();
    await future;
    expect(outcome, StreamOpenOutcome.cancelled);
    expect(events.where((event) => event.startsWith('close-')).length, 2);
    expect(events.where((event) => event.startsWith('barrier-done')).length, 2);
  });

  test('total budget covers probe phase and aborts unfinished probe', () async {
    final a = _item('tx');
    var closed = false;
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          control.registerClose(() async {
            closed = true;
          });
          await Completer<void>().future;
          return const StreamProbeResult.matched();
        },
      ),
      config: const StreamOpenBudgetConfig(totalTimeout: Duration(milliseconds: 40)),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, {StreamOpenShardFailure.totalTimeout});
    expect(result.stats.queriedCandidates, 1);
    expect(result.stats.openAttempts, 0);
    expect(closed, isTrue);
  });

  test('default feedback fires at two seconds during slow probing', () async {
    final a = _item('fb2');
    final gate = Completer<void>();
    final feedbackSignal = Completer<StreamOpenFeedback>();
    final updates = <StreamOpenFeedback>[];
    final watch = Stopwatch()..start();
    final future = openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async {
          await gate.future;
          return const StreamProbeResult.matched();
        },
        feedback: (update) {
          updates.add(update);
          if (!feedbackSignal.isCompleted) feedbackSignal.complete(update);
        },
      ),
    );
    final update = await feedbackSignal.future.timeout(const Duration(seconds: 5));
    final elapsedMs = watch.elapsedMilliseconds;
    expect(elapsedMs, greaterThanOrEqualTo(1900));
    expect(elapsedMs, lessThan(5000));
    expect(update.phase, StreamOpenFeedbackPhase.querying);
    gate.complete();
    final result = await future;
    expect(result.outcome, StreamOpenOutcome.opened);
    expect(updates, hasLength(1));
  });

  test('captures user-safe failure hint from resolve errors', () async {
    final a = _item('hint');
    final result = await openStreamWithBudget(
      lifecycle: StreamOpenLifecycle(),
      intent: _intent([a]),
      callbacks: _callbacks(
        probe: (candidate, control) async => const StreamProbeResult.matched(),
        resolve: (candidate, control) async => throw const _HintedFailure('流媒体 403 拒绝'),
      ),
      config: const StreamOpenBudgetConfig(resolveTimeout: Duration(seconds: 1), totalTimeout: Duration(seconds: 2)),
    );
    expect(result.outcome, StreamOpenOutcome.failed);
    expect(result.shardFailures, {StreamOpenShardFailure.resolveTransport});
    expect(result.failureHint, '流媒体 403 拒绝');
  });
}
