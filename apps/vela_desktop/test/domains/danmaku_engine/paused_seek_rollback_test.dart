import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

import '../../control_center_ui_test.dart';

const original = Duration(milliseconds: 13437);
const target = Duration(milliseconds: 3800);

class _Backend extends ControlCenterFakePlayerBackend {
  final states = StreamController<PlaybackState>.broadcast(sync: true);
  final pending = <Completer<void>>[];
  @override
  Stream<PlaybackState> get stateStream => states.stream;
  @override
  PlaybackState currentState = const PlaybackState();

  void sample(String uri, PlaybackStatus status, Duration position) {
    currentState = PlaybackState(
      status: status,
      currentUri: uri,
      position: position,
      duration: const Duration(minutes: 2),
    );
    states.add(currentState);
  }

  @override
  Future<void> open(MediaOpenRequest request) async =>
      sample(request.uri, PlaybackStatus.paused, original);

  @override
  Future<void> seek(Duration position, {bool exact = false}) {
    final command = Completer<void>();
    pending.add(command);
    return command.future;
  }

  @override
  Future<void> dispose() async {
    await states.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Backend backend;
  late VelaDanmakuPipeline pipeline;
  late VelaPlayerController player;
  setUp(() {
    backend = _Backend();
    pipeline = VelaDanmakuPipeline();
    final provider = ControlCenterFakeMediaProvider();
    player = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: pipeline,
      mediaProvider: provider,
      identityResolver: provider,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(persistToDisk: false),
    );
    addTearDown(player.dispose);
  });

  Future<void> reject(Future<void> result, int index) async {
    final error = StateError('seek rejected');
    final check = expectLater(result, throwsA(same(error)));
    backend.pending[index].completeError(error);
    await check;
  }

  testWidgets('paused rejection restores the painted frame exactly once', (
    tester,
  ) async {
    await player.initialize(dismissEmptyStartup: () => true);
    backend.sample('a.mkv', PlaybackStatus.paused, original);
    await pipeline.applyRemoteComments(
      episodeKey: 'a',
      comments: const [
        DanmakuComment(
          id: 'late',
          sourceId: 's',
          timestamp: Duration(seconds: 12),
          text: 'late',
          mode: DanmakuMode.topFixed,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
      label: '',
      serverUrl: '',
      serverLabel: '',
      sourceId: 's',
    );
    final clock = ValueNotifier(0), paused = ValueNotifier(true);
    addTearDown(clock.dispose);
    addTearDown(paused.dispose);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(),
        child: DanmakuCanvasOverlay(
          pipeline: pipeline,
          repaintListenable: clock,
          positionProvider: () => player.interpolatedPosition,
          visible: true,
          isPausedListenable: paused,
          opacity: 1,
          displayAreaFraction: 1,
        ),
      ),
    ));
    final overlay = tester.state(find.byType(DanmakuCanvasOverlay))
        as DanmakuCanvasOverlayDebugHandle;
    final frame = overlay.paintFrameSeq;
    final generation = player.qaPlaybackGeneration;
    final seek = pipeline.seekRevision;
    final revision = pipeline.timelineRevision;
    final notifications = <Duration>[];
    pipeline.timelineChanges.addListener(() => notifications.add(player.interpolatedPosition));
    expect(overlay.firstActiveItemY, isNotNull);
    final command = player.seekTo(target, exact: true);
    await tester.pump();
    expect(player.interpolatedPosition, target);
    expect(overlay.firstActiveItemY, isNull);
    expect(overlay.paintFrameSeq, frame + 1);
    await reject(command, 0);
    await tester.pump();
    expect(player.interpolatedPosition, original);
    expect(player.playbackState.position, original);
    expect(player.qaPlaybackGeneration, generation);
    expect(pipeline.timelineRevision, revision);
    expect(pipeline.seekRevision, seek + 2);
    expect(notifications, hasLength(2));
    expect(notifications.last, original);
    expect(overlay.firstActiveItemY, isNotNull);
    expect(overlay.paintFrameSeq, frame + 2);
    await tester.pump(const Duration(seconds: 1));
    expect(overlay.paintFrameSeq, frame + 2);
    expect(notifications, hasLength(2));
  });

  for (final scenario in ['success', 'same', 'rapid', 'playing', 'switch']) {
    test('seek notification ownership $scenario', () async {
      await player.initialize();
      MediaItem item(String path) => MediaItem(
        id: path,
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: path,
        locator: path,
      );
      await player.openMediaItem(item('a.mkv'));
      final playing = scenario == 'playing';
      backend.sample('a.mkv', playing ? PlaybackStatus.playing : PlaybackStatus.paused, original);
      final generation = player.qaPlaybackGeneration;
      final seek = pipeline.seekRevision;
      var notices = 0;
      pipeline.timelineChanges.addListener(() => notices++);
      final first = player.seekTo(scenario == 'same' ? original : target);
      expect(pipeline.seekRevision, seek + 1);
      expect(notices, 1);
      if (scenario == 'rapid') {
        const last = Duration(seconds: 9);
        final second = player.seekTo(last);
        await reject(first, 0);
        expect(player.interpolatedPosition, last);
        expect(notices, 2);
        await reject(second, 1);
        expect(player.interpolatedPosition, original);
        expect(notices, 3);
        expect(pipeline.seekRevision, seek + 3);
      } else if (scenario == 'switch') {
        await player.openMediaItem(item('b.mkv'));
        expect(player.qaPlaybackGeneration, greaterThan(generation));
        expect(player.playbackState.currentUri, 'b.mkv');
        final before = (player.interpolatedPosition, notices, pipeline.seekRevision);
        await reject(first, 0);
        expect((player.interpolatedPosition, notices, pipeline.seekRevision), before);
        return;
      } else {
        if (scenario == 'same') {
          await reject(first, 0);
          expect(player.interpolatedPosition, original);
        } else {
          backend.pending.single.complete();
          await first;
          if (playing) {
            expect(player.interpolatedPosition, greaterThanOrEqualTo(target));
            expect(player.interpolatedPosition, lessThan(original));
          } else {
            expect(player.interpolatedPosition, target);
          }
        }
        expect(notices, 1);
        expect(pipeline.seekRevision, seek + 1);
      }
      expect(player.qaPlaybackGeneration, generation);
    });
  }
}
