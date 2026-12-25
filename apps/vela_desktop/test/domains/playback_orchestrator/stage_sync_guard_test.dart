import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_stage_coordinator.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';

class _RecordingStageHost extends Win32PlanBSurfaceHost {
  final syncs = <({SurfaceRect rect, double dpr, bool visible})>[];
  int reassertions = 0;
  bool failNextSync = false;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    bool visible = true,
  }) async {
    if (failNextSync) {
      failNextSync = false;
      throw StateError('transient sync failure');
    }
    syncs.add((rect: logicalRect, dpr: devicePixelRatio, visible: visible));
  }

  @override
  Future<void> reassertStageRect() async {
    reassertions++;
  }
}

class _FakeBackend implements PlayerBackend {
  _FakeBackend(this._host);
  final Win32PlanBSurfaceHost _host;

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  PlaybackStageCoordinator createCoordinator(
    _RecordingStageHost host, {
    required int Function() generation,
    bool Function()? disposed,
  }) {
    return PlaybackStageCoordinator(
      playerBackend: _FakeBackend(host),
      isDisposed: disposed ?? () => false,
      isInitialized: () => true,
      isCurrent: (g) => g == generation(),
      readGeneration: generation,
      readPlayback: () => const PlaybackState(),
      preferences: ValueNotifier(const PlaybackPreferences()),
      notifyListeners: () {},
      cancelHoldCompare: () {},
      saveBounds: () {},
      closeWindow: () async {},
    );
  }

  Future<void> pumpReveal(WidgetTester tester, PlaybackStageCoordinator stage, int generation) async {
    var done = false;
    final future = stage.reveal(generation).whenComplete(() => done = true);
    for (var i = 0; i < 10 && !done; i++) {
      await tester.pump();
    }
    await future;
  }

  testWidgets('ignores non-finite coordinates, invalid DPR, and transient empty rects while visible', (tester) async {
    final host = _RecordingStageHost();
    var generation = 1;
    final stage = createCoordinator(host, generation: () => generation);
    addTearDown(stage.dispose);

    await stage.syncStageBounds(const Rect.fromLTWH(double.nan, 0, 1280, 720), 1.0);
    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, double.infinity), 1.0);
    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 0);
    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), double.nan);
    expect(host.syncs, isEmpty);

    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 1.25);
    expect(host.syncs, hasLength(1));
    expect(host.syncs.single.visible, isFalse);

    await pumpReveal(tester, stage, generation);
    expect(stage.mediaVisible, isTrue);
    expect(host.syncs, hasLength(2));
    expect(host.syncs.last.visible, isTrue);

    // Transient zero/negative rect during fullscreen/work-area switch is ignored while visible.
    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 0, 720), 1.25);
    await stage.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 0), 1.25);
    expect(host.syncs, hasLength(2));
  });

  testWidgets('dedupes identical stage syncs and retries after failure or visibility change', (tester) async {
    final host = _RecordingStageHost();
    var generation = 1;
    final stage = createCoordinator(host, generation: () => generation);
    addTearDown(stage.dispose);

    const rect = Rect.fromLTWH(16, 40, 1280, 720);
    await stage.syncStageBounds(rect, 1.0);
    await stage.syncStageBounds(rect, 1.0);
    expect(host.syncs, hasLength(1));

    // A failed sync must not poison the dedupe cache.
    host.failNextSync = true;
    const resized = Rect.fromLTWH(16, 40, 1920, 1080);
    await expectLater(stage.syncStageBounds(resized, 1.0), throwsStateError);
    expect(host.syncs, hasLength(1));

    await stage.syncStageBounds(resized, 1.0);
    expect(host.syncs, hasLength(2));

    // Visibility flip triggers sync even when rect and DPR are unchanged.
    await pumpReveal(tester, stage, generation);
    expect(host.syncs, hasLength(3));
    expect(host.syncs.last.visible, isTrue);

    await stage.syncStageBounds(resized, 1.0);
    expect(host.syncs, hasLength(3));

    stage.hide();
    await stage.syncStageBounds(resized, 1.0);
    expect(host.syncs, hasLength(4));
    expect(host.syncs.last.visible, isFalse);
  });

  testWidgets('reassert dedupes duplicate bursts per generation and resets on hide', (tester) async {
    final host = _RecordingStageHost();
    var generation = 1;
    final stage = createCoordinator(host, generation: () => generation);
    addTearDown(stage.dispose);

    await stage.reassert(host, generation);
    await stage.reassert(host, generation);
    expect(host.reassertions, 1);

    await tester.pump(const Duration(milliseconds: 350));
    expect(host.reassertions, 2);

    // Still deduped for the same open generation.
    await stage.reassert(host, generation);
    expect(host.reassertions, 2);

    // After hide, the next open generation runs cleanly.
    stage.hide();
    generation = 2;
    await stage.reassert(host, generation);
    expect(host.reassertions, 3);
    stage.cancelReassert();
    await tester.pump(const Duration(milliseconds: 350));
    expect(host.reassertions, 3);
  });
}
