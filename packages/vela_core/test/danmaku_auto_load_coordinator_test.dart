import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

class _FakeTimer implements DanmakuCancelableTimer {
  _FakeTimer(this.dueAt, this.onTimeout, this._hub);

  final DateTime dueAt;
  final void Function() onTimeout;
  final _FakeTimerHub _hub;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  void cancel() {
    if (!_active) return;
    _active = false;
    _hub._timers.remove(this);
  }

  void fire() {
    if (!_active) return;
    _active = false;
    _hub._timers.remove(this);
    onTimeout();
  }
}

class _FakeTimerHub {
  DateTime now = DateTime.utc(2026, 11, 30, 12, 0, 0);
  final List<_FakeTimer> _timers = <_FakeTimer>[];

  int get activeTimerCount => _timers.length;

  DanmakuCancelableTimer create(Duration duration, void Function() onTimeout) {
    final timer = _FakeTimer(now.add(duration), onTimeout, this);
    _timers.add(timer);
    return timer;
  }

  Future<void> advance(Duration delta) async {
    final target = now.add(delta);
    while (true) {
      await _flushMicrotasks();
      _FakeTimer? next;
      for (final t in _timers) {
        if (!t.isActive || t.dueAt.isAfter(target)) continue;
        if (next == null || t.dueAt.isBefore(next.dueAt)) {
          next = t;
        }
      }
      if (next == null) break;
      now = next.dueAt;
      next.fire();
    }
    now = target;
    await _flushMicrotasks();
  }

  Future<void> _flushMicrotasks() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

DanmakuRemoteFetchSnapshot _remoteSnap(int epId, String text) {
  return DanmakuRemoteFetchSnapshot(
    episodeId: epId,
    label: 'EP $epId',
    serverUrl: 'http://127.0.0.1:9321',
    serverLabel: 'local',
    comments: <DanmakuComment>[
      DanmakuComment(
        id: 'r-$epId',
        sourceId: 'danmu_api',
        timestamp: const Duration(seconds: 5),
        text: text,
        mode: DanmakuMode.scrollRtl,
        colorArgb: 0xFFFFFFFF,
      ),
    ],
  );
}

void main() {
  group('DanmakuAutoLoadCoordinator (C2)', () {
    test('uses 2.5s local and 12s remote default budgets with override support', () {
      const defaults = DanmakuLoadBudgetConfig();
      expect(defaults.localSidecarBudget, const Duration(milliseconds: 2500));
      expect(defaults.totalRemoteBudget, const Duration(milliseconds: 12000));

      const custom = DanmakuLoadBudgetConfig(
        localSidecarBudget: Duration(milliseconds: 1000),
        totalRemoteBudget: Duration(milliseconds: 5500),
      );
      expect(custom.localSidecarBudget, const Duration(milliseconds: 1000));
      expect(custom.totalRemoteBudget, const Duration(milliseconds: 5500));
    });

    test('14 seconds of startup leave all 12 seconds for content', () async {
      final hub = _FakeTimerHub();
      final ready = Completer<bool>();
      final coordinator = DanmakuAutoLoadCoordinator(
        clock: () => hub.now,
        timerFactory: hub.create,
      );
      final updates = <DanmakuAutoLoadUpdate>[];
      Duration? available;
      final handle = coordinator.startLoad(
        bindingKey: const DanmakuBindingKey(
          mediaCanonicalId: 'A',
          episodeKey: '01',
        ),
        queryRemote: true,
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        prepareRemote: () => ready.future,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (remaining) async {
          available = remaining;
          return _remoteSnap(1, 'ok');
        },
        onUpdate: updates.add,
      );
      await hub.advance(const Duration(seconds: 14));
      expect(updates.single.phase, DanmakuAutoLoadPhase.localReady);
      ready.complete(true);
      await handle.completed;
      expect(available, const Duration(seconds: 12));
      expect(updates.last.remoteSnapshot?.episodeId, 1);
      expect(hub.activeTimerCount, 0);
    });

    test('returns local sidecar immediately and supplements remote within 12s', () async {
      final hub = _FakeTimerHub();
      final cache = InMemoryDanmakuBindingCacheStore();
      final coordinator = DanmakuAutoLoadCoordinator(
        bindingCache: cache,
        clock: () => hub.now,
        timerFactory: hub.create,
      );

      final localDone = Completer<DanmakuLocalLoadSnapshot>();
      final remoteDone = Completer<DanmakuRemoteFetchSnapshot?>();
      final updates = <DanmakuAutoLoadUpdate>[];

      const key = DanmakuBindingKey(
        mediaCanonicalId: 'frieren',
        episodeKey: 'md5-ep1',
      );

      final handle = coordinator.startLoad(
        bindingKey: key,
        loadLocal: () => localDone.future,
        queryRemote: true,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (_) => remoteDone.future,
        onUpdate: updates.add,
      );

      // Local returns fast at 100ms while remote is still pending.
      await hub.advance(const Duration(milliseconds: 100));
      localDone.complete(
        const DanmakuLocalLoadSnapshot(
          hasExternalSidecar: true,
          totalMergedCount: 120,
        ),
      );
      await handle.localReady;

      expect(updates.map((u) => u.phase), <DanmakuAutoLoadPhase>[
        DanmakuAutoLoadPhase.localReady,
      ]);
      expect(updates.single.hasAnyExternalSource, isTrue);

      // Remote completes at 4.0s (< 12s budget) and supplements in background.
      await hub.advance(const Duration(milliseconds: 3900));
      remoteDone.complete(_remoteSnap(1001, 'remote-hi'));
      await handle.completed;

      expect(updates.map((u) => u.phase), <DanmakuAutoLoadPhase>[
        DanmakuAutoLoadPhase.localReady,
        DanmakuAutoLoadPhase.remoteSupplemented,
        DanmakuAutoLoadPhase.completed,
      ]);
      expect(cache.get(key)?.episodeId, 1001);
      expect(hub.activeTimerCount, 0);
    });

    test('cuts off hung remote at 12s and drops late arrival without timer leak', () async {
      final hub = _FakeTimerHub();
      final coordinator = DanmakuAutoLoadCoordinator(
        clock: () => hub.now,
        timerFactory: hub.create,
      );

      final remoteHang = Completer<DanmakuRemoteFetchSnapshot?>();
      final updates = <DanmakuAutoLoadUpdate>[];

      final handle = coordinator.startLoad(
        bindingKey: const DanmakuBindingKey(
          mediaCanonicalId: 'show',
          episodeKey: 'md5-ep2',
        ),
        loadLocal: () async => const DanmakuLocalLoadSnapshot(
          hasExternalSidecar: true,
          totalMergedCount: 40,
        ),
        queryRemote: true,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (_) => remoteHang.future,
        onUpdate: updates.add,
      );

      await handle.localReady;
      await hub.advance(const Duration(milliseconds: 11999));
      expect(updates.length, 1);

      await hub.advance(const Duration(milliseconds: 1));
      await handle.completed;

      expect(updates.last.phase, DanmakuAutoLoadPhase.completed);
      expect(updates.last.remoteTimedOut, isTrue);
      // Local sidecar already succeeded -> must NOT report missing danmaku.
      expect(updates.last.hasAnyExternalSource, isTrue);

      // Late remote arrival at 15s is silently discarded.
      await hub.advance(const Duration(seconds: 3));
      remoteHang.complete(_remoteSnap(999, 'stale-late'));
      await hub.advance(Duration.zero);
      expect(updates.length, 2);
      expect(hub.activeTimerCount, 0);
    });

    test('rapid episode switch fences stale remote results completely', () async {
      final hub = _FakeTimerHub();
      final coordinator = DanmakuAutoLoadCoordinator(
        clock: () => hub.now,
        timerFactory: hub.create,
      );

      final ep1Remote = Completer<DanmakuRemoteFetchSnapshot?>();
      final ep2Remote = Completer<DanmakuRemoteFetchSnapshot?>();
      final updates = <DanmakuAutoLoadUpdate>[];

      coordinator.startLoad(
        bindingKey: const DanmakuBindingKey(
          mediaCanonicalId: 'show',
          episodeKey: 'ep-1',
        ),
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        queryRemote: true,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (_) => ep1Remote.future,
        onUpdate: updates.add,
      );
      await hub.advance(const Duration(milliseconds: 500));

      // Switch to ep2 before ep1 remote finishes.
      final handle2 = coordinator.startLoad(
        bindingKey: const DanmakuBindingKey(
          mediaCanonicalId: 'show',
          episodeKey: 'ep-2',
        ),
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        queryRemote: true,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (_) => ep2Remote.future,
        onUpdate: updates.add,
      );

      // Stale ep1 remote arrives now -> MUST be dropped.
      ep1Remote.complete(_remoteSnap(101, 'ep1-pollution'));
      await hub.advance(const Duration(milliseconds: 200));

      ep2Remote.complete(_remoteSnap(102, 'ep2-clean'));
      await handle2.completed;

      final remoteEvents = updates
          .where((u) => u.phase == DanmakuAutoLoadPhase.remoteSupplemented)
          .toList();
      expect(remoteEvents, hasLength(1));
      expect(remoteEvents.single.bindingKey.episodeKey, 'ep-2');
      expect(remoteEvents.single.remoteSnapshot?.episodeId, 102);
      expect(hub.activeTimerCount, 0);
    });

    test('an automatic binding falls back if the bound fetch is empty', () async {
      final hub = _FakeTimerHub();
      final cache = InMemoryDanmakuBindingCacheStore();
      const key = DanmakuBindingKey(
        mediaCanonicalId: 'frieren',
        episodeKey: 'md5-ep3',
      );
      await cache.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'frieren',
          episodeKey: 'md5-ep3',
          episodeId: 3003,
          label: '葬送的芙莉莲 · 第3话',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'local',
          updatedAt: hub.now,
          isManual: false,
        ),
      );

      final coordinator = DanmakuAutoLoadCoordinator(
        bindingCache: cache,
        clock: () => hub.now,
        timerFactory: hub.create,
      );

      var autoMatchCalls = 0;
      var boundCalls = 0;
      final updates = <DanmakuAutoLoadUpdate>[];

      final handle = coordinator.startLoad(
        bindingKey: key,
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        queryRemote: true,
        fetchBoundRemote: (binding, _) async {
          boundCalls++;
          return _remoteSnap(binding.episodeId, 'cached-hit');
        },
        autoMatchRemote: (_) async {
          autoMatchCalls++;
          return _remoteSnap(9999, 'discovery');
        },
        onUpdate: updates.add,
      );
      await handle.completed;

      expect(boundCalls, 1);
      expect(autoMatchCalls, 0);
      expect(
        updates
            .firstWhere((u) => u.phase == DanmakuAutoLoadPhase.remoteSupplemented)
            .remoteSnapshot
            ?.fromBindingCache,
        isTrue,
      );

      // Automatic cache entries can be replaced by a better match.
      final handle2 = coordinator.startLoad(
        bindingKey: key,
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        queryRemote: true,
        fetchBoundRemote: (_, _) async => null,
        autoMatchRemote: (_) async {
          autoMatchCalls++;
          return _remoteSnap(4004, 'fallback-match');
        },
        onUpdate: (_) {},
      );
      await handle2.completed;

      expect(autoMatchCalls, 1);
      expect(cache.get(key)?.episodeId, 4004);
      expect(cache.get(key)?.isManual, isFalse);
      expect(hub.activeTimerCount, 0);
    });
  });
}

