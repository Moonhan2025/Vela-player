import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final reject in [false, true]) {
    test(
      'system sleep reject=$reject returns home and opens another episode',
      () async {
        var sleeps = 0;
        final opens = <String>[];
        final dir = await Directory.systemTemp.createTemp('vela-sleep-');
        addTearDown(() => dir.delete(recursive: true));
        final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
        final replaced = Completer<void>();
        VelaPlayerController create() {
          final provider = ControlCenterFakeMediaProvider();
          final library = DesktopLibrary(
            data,
            recorder: StartupTimingRecorder()
              ..startMain()
              ..markAppFirstFrame(),
            endOfFrame: () async {},
          );
          addTearDown(library.close);
          return VelaPlayerController(
            runtimeConfig: kTestRuntimeConfig,
            playerBackend: _Backend(opens),
            qualityEngine: ControlCenterFakeQualityEngine(),
            danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
            mediaProvider: provider,
            identityResolver: provider,
            dataDir: data,
            library: library,
            historyStore: library.history,
            onRequestSystemSleep: () async {
              sleeps++;
              if (reject) throw StateError('denied');
            },
          );
        }

        final root = VelaPlayerController.createSleepRecovery(
          kTestRuntimeConfig,
          create: create,
        );
        root.addListener(replaced.complete);
        var current = root.value;
        addTearDown(() async {
          root.dispose();
          await pumpEventQueue();
        });
        await current.initialize();
        await current.syncStageBounds(const Rect.fromLTWH(0, 0, 720, 480), 1);
        await current.openMediaItem(_episode(1));
        await pumpEventQueue();
        await current.setSleepTimerAction(SleepTimerAction.systemSleep);
        final old = current;
        final repository = old.library!.repository;
        expect(repository, isNotNull);
        final stale = old.systemWatchAidsCoordinator.onSleepReturn!;
        expect(
          old.playerBackend.surfaceHost.currentWindowState.isStageVisible,
          isTrue,
        );
        (old.playerBackend as _Backend).complete();
        await replaced.future;
        current = root.value;
        stale(true);
        expect(root.value, same(current));
        expect(old.library!.repository, isNull);
        expect(
          old.playerBackend.surfaceHost.currentWindowState.isStageVisible,
          isFalse,
        );
        expect(current.playerBackend, isNot(same(old.playerBackend)));
        expect(current.audioCoordinator, isNot(same(old.audioCoordinator)));
        expect(current.qualityEngine, isNot(same(old.qualityEngine)));
        expect(current.danmakuPipeline, isNot(same(old.danmakuPipeline)));
        expect(current.library, isNot(same(old.library)));
        expect(current.mediaVisible, isFalse);
        expect(current.currentItem, isNull);
        if (reject) expect(current.statusMessage, contains('无法执行睡眠'));
        await current.initialize();
        await current.ensureHistoryLoaded();
        expect(current.library!.repository, isNotNull);
        expect(current.library!.repository, isNot(same(repository)));
        expect(
          current.historyStore.findByLocator(_episode(1).locator)?.lastPosition,
          const Duration(seconds: 24),
        );
        expect(sleeps, 1);
        expect(opens, hasLength(1));
        await current.openMediaItem(_episode(2));
        await pumpEventQueue();
        expect(
          opens,
          hasLength(2),
          reason: 'second episode must reach backend after sleep',
        );
        expect(opens.last, isNot(opens.first));
        await current.closeCurrentMedia();
      },
    );
  }

  for (final scenario in [
    'old first',
    'latest first',
    'three generations',
    'refused sleep',
    'cancel',
    'dispose',
    'update',
    'close',
  ]) {
    test('pending EOF ownership: $scenario', () async {
      final history = _History();
      final writes = <Completer<void>>[];
      var exits = 0;
      var sleeps = 0;
      VelaPlayerController create() {
        final provider = ControlCenterFakeMediaProvider();
        return VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: _Backend([]),
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: provider,
          identityResolver: provider,
          historyStore: history,
          onRequestAppExit: () async {
            exits++;
          },
          onRequestSystemSleep: () async {
            sleeps++;
            throw StateError('denied');
          },
        );
      }

      final root = VelaPlayerController.createSleepRecovery(
        kTestRuntimeConfig,
        create: create,
      );
      final player = root.value;
      final backend = player.playerBackend as _Backend;
      final aids = player.systemWatchAidsCoordinator;
      addTearDown(() async {
        root.dispose();
        for (final write in writes) {
          if (!write.isCompleted) write.complete();
        }
        await pumpEventQueue();
      });
      await player.initialize();

      Future<void> complete(int id, SleepTimerAction action) async {
        await player.openMediaItem(_episode(id));
        await pumpEventQueue();
        expect(backend.currentState.currentUri, _episode(id).locator);
        await player.setSleepTimerAction(action);
        final before = history.saves;
        final write = Completer<void>();
        writes.add(write);
        history.gate = write;
        backend.complete();
        backend.complete();
        await pumpEventQueue();
        history.gate = null;
        expect(history.saves, before + 1);
        expect(aids.pendingCompletion, isNotNull);
        expect(aids.sleepTimerRunning, isTrue);
      }

      await complete(1, SleepTimerAction.systemSleep);
      final three = scenario == 'three generations';
      if (three) await complete(2, SleepTimerAction.systemSleep);
      final reject = scenario == 'refused sleep';
      await complete(
        three ? 3 : 2,
        reject ? SleepTimerAction.systemSleep : SleepTimerAction.quitApp,
      );
      final latest = aids.pendingCompletion;
      final saves = history.saves;
      expect((sleeps, exits, backend.disposals), (0, 0, 0));
      if (scenario == 'old first' || three) {
        if (three) writes[1].complete();
        writes.first.complete();
        await pumpEventQueue();
        expect(aids.pendingCompletion, same(latest));
        expect(aids.sleepTimerRunning, isTrue);
        backend.complete();
        await pumpEventQueue();
        expect(history.saves, saves);
        expect((sleeps, exits), (0, 0));
      }

      if (scenario == 'cancel') {
        await player.setSleepTimerAction(SleepTimerAction.off);
      }
      if (scenario == 'dispose') root.dispose();
      if (scenario == 'update') {
        final release = player.shutdownForUpdate();
        expect(player.shutdownForUpdate(), same(release));
        await release;
      }
      final closing = scenario == 'close' ? player.closeWindow() : null;
      writes.last.complete();
      await closing;
      await pumpEventQueue();
      if (scenario == 'close') expect(history.saves, saves);
      final quit =
          scenario == 'old first' || scenario == 'latest first' || three;
      expect(exits, quit ? 1 : 0);
      expect(sleeps, reject ? 1 : 0);
      if (!writes.first.isCompleted) writes.first.complete();
      await pumpEventQueue();
      expect(exits, quit ? 1 : 0);
      expect(sleeps, reject ? 1 : 0);
      if (scenario == 'cancel') {
        expect(player.autoNextEnabled, isTrue);
        expect(backend.disposals, 0);
      } else if (scenario != 'close') {
        expect(backend.disposals, 1);
      }
      if (reject) {
        expect(root.value, isNot(same(player)));
        await root.value.initialize();
        await root.value.openMediaItem(_episode(3));
        expect(root.value.currentItem?.id, _episode(3).id);
      } else if (scenario != 'dispose') {
        expect(root.value, same(player));
        expect(player.sleepTimerNotifier.value, SleepTimerAction.off);
      }
    });
  }

  for (final scenario in [
    'quit',
    'close',
    'dispose',
    'unbound',
    'closingDuringSave',
  ]) {
    test('sleep ownership: $scenario', () async {
      final history = _History();
      final backend = _Backend([])..blockStop = scenario == 'unbound';
      final gate = Completer<void>();
      if (scenario == 'closingDuringSave') history.gate = gate;
      var exits = 0;
      var sleeps = 0;
      final provider = ControlCenterFakeMediaProvider();
      VelaPlayerController create() => VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: history,
        onRequestAppExit: () async {
          exits++;
        },
        onRequestSystemSleep: scenario == 'unbound'
            ? null
            : () async {
                sleeps++;
                await gate.future;
              },
      );
      final root = scenario == 'unbound'
          ? null
          : VelaPlayerController.createSleepRecovery(
              kTestRuntimeConfig,
              create: create,
            );
      final current = root?.value ?? create();
      addTearDown(() async {
        if (root != null) {
          root.dispose();
        } else {
          current.dispose();
        }
        await pumpEventQueue();
      });
      await current.initialize();
      await current.openMediaItem(_episode(1));
      await pumpEventQueue();
      await current.setSleepTimerAction(
        scenario == 'quit'
            ? SleepTimerAction.quitApp
            : SleepTimerAction.systemSleep,
      );
      backend.complete();
      backend.complete();
      await pumpEventQueue();
      expect(history.saves, 1);
      if (scenario == 'closingDuringSave') {
        final closing = current.closeWindow();
        await pumpEventQueue();
        gate.complete();
        await closing;
        await pumpEventQueue();
        expect(history.saves, 1);
        expect(sleeps, 0);
        return;
      }
      if (scenario == 'unbound') {
        expect(backend.disposals, 0);
        expect(current.statusMessage, contains('已取消休眠'));
        await current.openMediaItem(_episode(2));
        expect(backend.opens, hasLength(2));
        return;
      }
      expect(backend.disposals, 1);
      expect(exits, scenario == 'quit' ? 1 : 0);
      expect(sleeps, scenario == 'quit' ? 0 : 1);
      if (scenario == 'close') {
        await Future.wait([current.closeWindow(), current.closeWindow()]);
      }
      if (scenario == 'dispose') root!.dispose();
      gate.complete();
      await pumpEventQueue();
      expect(root!.value, same(current));
      expect(backend.disposals, 1);
      expect(history.saves, 1);
    });
  }
}

class _History extends LocalWatchHistoryStore {
  _History() : super(persistToDisk: false);
  int saves = 0;
  Completer<void>? gate;
  @override
  Future<void> upsert(RecentWatchEntry entry) async {
    if (entry.lastPosition == const Duration(seconds: 24)) {
      saves++;
      await gate?.future;
    }
    await super.upsert(entry);
  }
}

MediaItem _episode(int id) => MediaItem(
  id: 'ep-$id',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Series 0$id',
  locator: 'Series 0$id.mkv',
);

class _Backend extends ControlCenterFakePlayerBackend {
  _Backend(this.opens);
  final List<String> opens;
  int disposals = 0;
  bool blockStop = false;
  @override
  Future<void> stop() async {
    // Never reach native suspend even if the missing-owner guard regresses.
    if (blockStop) throw StateError('unbound root must not release');
  }

  final states = StreamController<PlaybackState>.broadcast();
  @override
  PlaybackState currentState = const PlaybackState(status: PlaybackStatus.idle);
  @override
  Stream<PlaybackState> get stateStream => states.stream;
  @override
  Future<void> open(MediaOpenRequest request) async {
    opens.add(request.uri.toString());
    states.add(
      currentState = currentState.copyWith(
        status: PlaybackStatus.playing,
        currentUri: request.uri,
        position: const Duration(milliseconds: 40),
        duration: const Duration(seconds: 24),
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      ),
    );
  }

  void complete() => states.add(
    currentState = currentState.copyWith(
      status: PlaybackStatus.completed,
      position: const Duration(seconds: 24),
    ),
  );
  @override
  Future<void> dispose() async {
    disposals++;
    await states.close();
    await super.dispose();
  }
}
