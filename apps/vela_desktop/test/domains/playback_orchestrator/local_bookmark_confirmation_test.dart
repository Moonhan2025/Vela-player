import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;

class _Telemetry extends ControlCenterFakePlayerBackend implements PlaybackTelemetryControl {
  _Telemetry(this.source);
  final MultiSourceTestBackend source;
  Future<PlaybackTelemetry?> Function()? poll;
  @override
  Future<PlaybackTelemetry?> pollTelemetry() async => poll?.call();
  @override
  void setTelemetryObserved(bool observed) {}
  @override
  PlaybackState get currentState => source.currentState;
  @override
  Stream<PlaybackState> get stateStream => source.stateStream;
  @override
  Future<void> open(MediaOpenRequest request) => source.open(request);
  @override
  Future<void> stop() => source.stop();
  @override
  Future<void> seek(Duration position, {bool exact = false}) => source.seek(position, exact: exact);
  @override
  Future<void> dispose() async {
    await source.dispose();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MultiSourceTestBackend backend;
  late _Telemetry telemetry;
  late VelaPlayerController player;
  late LocalFileMediaSourceProvider local;
  late LocalWatchHistoryStore history;
  late VelaDataDir data;
  late MediaItem item;
  late int elapsed;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-local-rewind-');
    addTearDown(() => root.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final repository = await SqliteLibraryRepository.open(data);
    addTearDown(repository.close);
    history = LocalWatchHistoryStore(repository: repository);
    addTearDown(history.close);
    final file = File(p.join(root.path, 'Show 03.mkv'))..writeAsBytesSync([1, 2, 3]);
    backend = MultiSourceTestBackend()..defaultDuration = const Duration(minutes: 30);
    local = LocalFileMediaSourceProvider(historyStore: history);
    item = await local.createLocalPlaybackItemAsync(file.path);
    elapsed = 0;
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: telemetry = _Telemetry(backend),
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      settingsStore: AppSettingsStore(persistToDisk: false),
      historyStore: history,
      mediaProvider: local,
      identityResolver: ControlCenterFakeMediaProvider(),
      dataDir: data,
      watchElapsedMs: () => elapsed,
    );
    addTearDown(player.dispose);
    await player.initialize();
    await player.ensureHistoryLoaded();
  });

  Future<List<int>> persisted() async {
    await history.flush();
    final db = await SqliteLibraryRepository.open(data);
    try {
      final rows = await db.readSnapshot((r) => r.watchHistory());
      return rows.map((r) => r.lastPositionMs).toList();
    } finally {
      await db.close();
    }
  }

  void emit(int ms, [PlaybackStatus status = PlaybackStatus.playing, bool video = true]) {
    backend.emitState(backend.currentState.copyWith(
      position: Duration(milliseconds: ms), status: status,
      tracks: video ? const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)] : const [],
    ));
  }

  for (final mode in ['output', 'busy', 'late', 'empty', 'clock only', 'slow']) {
    test('automatic video selection checks only fresh output dimensions: $mode', () async {
      await player.openMediaItem(item);
      const output = PlaybackTelemetry(outputWidth: 1920, outputHeight: 1080);
      final held = Completer<PlaybackTelemetry?>();
      var calls = 0;
      telemetry.poll = () async {
        calls++;
        if (mode == 'late') return held.future;
        if (mode == 'empty') return const PlaybackTelemetry(outputWidth: 1920);
        if (mode == 'busy' && calls == 1 || mode == 'slow' && calls < 4) return null;
        return output;
      };
      void frame(int ms) => backend.emitState(backend.currentState.copyWith(
        position: Duration(milliseconds: ms), status: PlaybackStatus.playing,
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: false)],
      ));
      if (mode == 'clock only') {
        emit(1000, PlaybackStatus.playing, false);
        await pumpEventQueue();
        emit(2000, PlaybackStatus.playing, false);
        await player.closeCurrentMedia();
        expect(await persisted(), isEmpty);
        expect(calls, 0);
        return;
      }
      frame(1000);
      await pumpEventQueue();
      if (mode == 'late') {
        await player.closeCurrentMedia();
        await player.openMediaItem(item);
        telemetry.poll = null;
        held.complete(output);
        await pumpEventQueue();
      }
      if (mode == 'busy') await Future<void>.delayed(const Duration(milliseconds: 300));
      for (var i = 1; i <= 20; i++) {
        if (mode == 'slow' && i <= 3) {
          await Future<void>.delayed(Duration(milliseconds: i == 3 ? 8100 : 300));
        }
        frame(1000 + i * 40);
        if (i == 1 || i == 3) await pumpEventQueue();
      }
      await player.closeCurrentMedia();
      expect(await persisted(), mode == 'late' || mode == 'empty' ? <int>[] : [1800]);
      expect(calls, mode == 'slow' ? 4 : mode == 'busy' ? 2 : 1);
    });
  }

  for (final (scenario, prior, expected) in [
    ('open only', false, null), ('clock close', false, null), ('clock error', false, null),
    ('clock at tail', false, null), ('first frame error', false, null), ('stale after error', false, null),
    ('premature EOF', true, 600000), ('clock premature EOF', true, 600000),
    ('clock past bookmark', true, 600000), ('first frame error', true, 600000),
    ('quick close', false, 1000), ('short natural end', false, 895),
    ('unselected video', false, null), ('isolated EOF', false, null),
  ]) {
    test('direct output admission $scenario prior=$prior survives SQLite reopen', () async {
      final short = scenario == 'short natural end';
      backend.defaultDuration = Duration(milliseconds: short ? 900 : 1200000);
      if (prior) {
        await history.upsert(RecentWatchEntry(
          locator: item.locator, episodeKey: item.id, localFileRevision: item.metadata['localFileRevision'],
          displayTitle: item.displayTitle, lastPosition: const Duration(seconds: 600),
          duration: backend.defaultDuration, lastOpenedAt: DateTime.now().subtract(const Duration(minutes: 10)),
        ));
      }
      final before = history.entries.map((e) => e.toJson()).toList();
      await player.openMediaItem(item);
      expect(backend.openRequests.single.startPosition.inSeconds, prior ? 595 : 0);
      final video = !scenario.startsWith('clock');
      final sample = short ? 150 : prior ? (scenario.contains('EOF') ? 596000 : 601000) : 1000;
      elapsed = 6000;
      if (scenario == 'unselected video') {
        for (final at in [1000, 2000]) {
          backend.emitState(backend.currentState.copyWith(
            position: Duration(milliseconds: at), status: PlaybackStatus.playing,
            tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: false)],
          ));
        }
      } else if (scenario != 'open only' && scenario != 'isolated EOF') {
        emit(sample, PlaybackStatus.playing, video);
      }
      if (scenario.contains('error')) {
        await history.flush();
        emit(sample, PlaybackStatus.error, video);
        if (scenario.startsWith('stale')) {
          emit(2000);
          emit(3000);
        }
      } else if (scenario.contains('EOF')) {
        emit(scenario == 'isolated EOF' ? 1199940 : sample, PlaybackStatus.completed, video);
      } else if (scenario == 'clock at tail') {
        emit(1199940, PlaybackStatus.completed, false);
      } else if (short) {
        emit(895, PlaybackStatus.completed);
        expect(player.playbackState.status, PlaybackStatus.completed);
      }
      if (scenario.contains('EOF') || scenario == 'clock at tail') {
        expect(player.playbackState.status, PlaybackStatus.error);
        expect(player.playbackEndState?.next, isNull);
      }
      await player.closeCurrentMedia();
      expect(await persisted(), [?expected]);
      if (expected == null || prior) expect(history.entries.map((e) => e.toJson()), before);
    });
  }

  for (final (action, expected) in [
    ('rewind', 600), ('successful seek', 300), ('rejected seek', 600),
    ('no acknowledgement', 600), ('natural', 601), ('failed open', 600), ('early seek', 300),
  ]) {
    test('direct file keeps only confirmed bookmark on $action and SQLite reopen', () async {
      await history.upsert(RecentWatchEntry(
        locator: item.locator,
        episodeKey: item.id,
        localFileRevision: item.metadata['localFileRevision'],
        displayTitle: item.displayTitle,
        lastPosition: const Duration(seconds: 600),
        duration: backend.defaultDuration,
        lastOpenedAt: DateTime.now().subtract(const Duration(minutes: 10)),
      ));
      if (action == 'failed open') backend.failOpenByUri[item.locator] = StateError('failed');
      await player.openMediaItem(item);
      expect(backend.openRequests.single.startPosition.inSeconds, 595);
      if (action != 'failed open') {
        elapsed = 1000;
        if (action != 'early seek') emit(596000);
        if (action == 'natural') emit(601000);
        if (action.endsWith('seek') || action == 'no acknowledgement') {
          final rejected = action == 'rejected seek';
          if (rejected) backend.seekFailure = StateError('rejected');
          final command = player.seekTo(const Duration(seconds: 300), exact: true);
          if (action != 'no acknowledgement') emit(300000);
          if (rejected) {
            await expectLater(command, throwsStateError);
            emit(300000);
          } else {
            await command;
          }
        }
        await player.closeCurrentMedia();
      }
      expect(await persisted(), [expected * 1000]);
      expect(history.entries.single.lastPosition.inSeconds, expected);
    });
  }

  for (final delay in [4000, 5001]) {
    test('natural last episode commits 8958/9000 before close after ${delay}ms', () async {
      backend.defaultDuration = const Duration(seconds: 9);
      await player.openMediaItem(item);
      elapsed = 6000;
      emit(4958);
      await history.flush();
      elapsed += delay;
      emit(8958, PlaybackStatus.completed);
      emit(0, PlaybackStatus.paused);
      emit(4958, PlaybackStatus.buffering);
      await pumpEventQueue();
      expect(player.playbackState.status, PlaybackStatus.completed);
      expect(player.playbackState.position.inMilliseconds, 8958);
      final beforeClose = await persisted();
      await player.closeCurrentMedia();
      expect(await persisted(), [8958]);
      expect(beforeClose, [8958]);
      expect(local.resolveLocalPlaybackStart(item).startPosition, Duration.zero);
    });
  }
}
