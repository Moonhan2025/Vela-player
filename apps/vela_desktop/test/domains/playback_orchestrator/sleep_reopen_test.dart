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
        position: Duration.zero,
        duration: const Duration(seconds: 24),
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
