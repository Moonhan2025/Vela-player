// M4 audit regression (Node 2, Minor 3a): an auto-match that is still in
// flight must never overwrite a manual binding the user saved meanwhile.
//
// The pre-flight cache snapshot is stale by definition once the network call
// has started, so the coordinator has to re-read the cache at persist time.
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

  Future<void> flush() async {
    for (var i = 0; i < 6; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

const _key = DanmakuBindingKey(
  mediaCanonicalId: 'frieren',
  episodeKey: 'md5-ep1',
);

DanmakuEpisodeBinding _binding({
  required int episodeId,
  required bool isManual,
  required DateTime updatedAt,
}) {
  return DanmakuEpisodeBinding(
    mediaCanonicalId: 'frieren',
    episodeKey: 'md5-ep1',
    episodeId: episodeId,
    label: 'EP $episodeId',
    serverUrl: 'http://127.0.0.1:9321',
    serverLabel: 'local',
    updatedAt: updatedAt,
    isManual: isManual,
  );
}

DanmakuRemoteFetchSnapshot _remoteSnap(int epId) {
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
        text: 'remote',
        mode: DanmakuMode.scrollRtl,
        colorArgb: 0xFFFFFFFF,
      ),
    ],
  );
}

void main() {
  for (final throws in [false, true]) {
    test('failed manual binding never rematches, throws=$throws', () async {
      final cache = InMemoryDanmakuBindingCacheStore();
      await cache.put(
        _binding(episodeId: 7007, isManual: true, updatedAt: DateTime.now()),
      );
      final coordinator = DanmakuAutoLoadCoordinator(bindingCache: cache);
      addTearDown(coordinator.dispose);
      var bound = 0;
      var fallback = 0;
      final updates = <DanmakuAutoLoadUpdate>[];
      final handle = coordinator.startLoad(
        bindingKey: _key,
        loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
        queryRemote: true,
        fetchBoundRemote: (_, _) async {
          bound++;
          if (throws) throw TimeoutException('bound fetch');
          return null;
        },
        autoMatchRemote: (_) async {
          fallback++;
          return _remoteSnap(9999);
        },
        onUpdate: updates.add,
      );
      await handle.completed;
      expect(bound, 1);
      expect(fallback, 0);
      expect(cache.get(_key)?.episodeId, 7007);
      expect(updates.every((u) => u.remoteSnapshot == null), isTrue);
    });
  }

  test('a manual binding saved mid-flight is not overwritten by auto-match',
      () async {
    final hub = _FakeTimerHub();
    final cache = InMemoryDanmakuBindingCacheStore();
    final coordinator = DanmakuAutoLoadCoordinator(
      bindingCache: cache,
      clock: () => hub.now,
      timerFactory: hub.create,
    );
    addTearDown(coordinator.dispose);

    final autoMatch = Completer<DanmakuRemoteFetchSnapshot?>();
    final updates = <DanmakuAutoLoadUpdate>[];

    final handle = coordinator.startLoad(
      bindingKey: _key,
      loadLocal: () async => DanmakuLocalLoadSnapshot.empty,
      queryRemote: true,
      fetchBoundRemote: (_, _) async => null,
      autoMatchRemote: (_) => autoMatch.future,
      onUpdate: updates.add,
    );
    await hub.flush();

    // The user saves a manual binding while the auto-match is still running.
    await cache.put(
      _binding(episodeId: 7007, isManual: true, updatedAt: hub.now),
    );

    autoMatch.complete(_remoteSnap(9999));
    await handle.completed;

    final persisted = cache.get(_key);
    expect(persisted, isNotNull);
    expect(persisted!.episodeId, 7007,
        reason: 'the manual binding must win over the late auto-match');
    expect(persisted.isManual, isTrue);
    // A late pool must not be displayed or archived under the manual key.
    expect(updates.every((u) => u.remoteSnapshot == null), isTrue);
    expect(hub.activeTimerCount, 0);
  });
}
