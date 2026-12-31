import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import '../../control_center_ui_test.dart';
import '../../m2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import '../../shell_osd_v091_wiring_test.dart' show thumbnailShellApp;

class _Controller extends VelaPlayerController {
  _Controller(MultiSourceTestBackend backend, ControlCenterFakeMediaProvider source)
      : super(
          runtimeConfig: kTestRuntimeConfig, playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: source, identityResolver: source,
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
        );

  @override
  List<DanmakuDensityBucket> get densityBuckets => [
    for (var i = 0; i < 120; i++)
      DanmakuDensityBucket(
        bucketIndex: i, start: Duration(seconds: i * 12),
        end: Duration(seconds: (i + 1) * 12),
        count: i == 23 ? 1 : 0, normalizedIntensity: i == 23 ? 1 : 0,
      ),
  ];
}

class _Canvas implements Canvas {
  Path? wave;
  @override
  void drawPath(Path path, Paint paint) => wave ??= path;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _Preview implements ThumbnailPreviewService {
  final pending = <int, Completer<ThumbnailPreviewResult?>>{};
  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {bool exact = true, int? bucketStepSeconds, bool immediate = false}
  ) {
    final time = position.inSeconds;
    return (pending[time] ??= Completer<ThumbnailPreviewResult?>()).future;
  }

  void deliver(int time) => pending[time]!.complete(ThumbnailPreviewResult(
    bucketSeconds: time, width: 1, height: 1,
    rgbaBytes: Uint8List.fromList([time, 0, 0, 255]),
  ));

  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {}
  @override
  void cancelPending() {}
  @override
  Future<void> dispose() async {}
}

MediaItem _episode(int n) => MediaItem(
  id: 'e$n', providerId: 'fake', kind: MediaSourceKind.localFile,
  displayTitle: 'show $n', locator: 'show-$n.mkv',
);

void main() {
  final bar = find.byKey(const ValueKey('osd-seekbar'));
  final card = find.byKey(const ValueKey('seekbar-thumbnail-preview-card'));
  late MultiSourceTestBackend backend;
  late _Controller controller;
  late _Preview previews;
  Future<Rect> mount(WidgetTester t, {bool wheel = false}) async {
    await t.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    backend = MultiSourceTestBackend()
      ..chaptersJson = '[{"time":282,"title":"Opening"},{"time":372,"title":"Main"}]';
    controller = _Controller(backend, ControlCenterFakeMediaProvider());
    addTearDown(controller.dispose);
    previews = _Preview();
    final dir = Directory.systemTemp.createTempSync('playback-intent-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final shortcuts = ShortcutCoordinator(directory: dir);
    addTearDown(shortcuts.dispose);
    await t.runAsync(() async {
      await shortcuts.load();
      if (wheel) await shortcuts.setMouseWheelAction(MouseWheelAction.seek);
    });
    await t.pumpWidget(thumbnailShellApp(VelaShellPage(
      controller: controller, startupArgs: const ['skip'], imeGuard: const NoopImeGuard(),
      shortcutCoordinator: shortcuts, thumbnailService: previews,
    )));
    await t.pump();
    await controller.openMediaItem(_episode(1), showToast: false);
    await t.pump(const Duration(milliseconds: 120));
    return t.getRect(bar);
  }

  for (final length in [18123, 30000, 30001, 1440000]) {
    testWidgets('reopened EP02 ignores queued EOF and advances once at D-100ms, D=$length', (t) async {
      await mount(t);
      backend.defaultDuration = Duration(milliseconds: length);
      final paths = [for (var i = 1; i <= 4; i++) _episode(i).locator];
      await controller.handleDroppedPaths([paths[1]]);
      final previous = backend.currentState;
      await controller.openMediaItem(_episode(1));
      await controller.openMediaItem(_episode(2));
      final queue = controller.playbackQueueCoordinator;
      await queue.setLocalPlaylist(paths, paths[1]);
      final generation = controller.qaPlaybackGeneration;
      final live = backend.currentState.copyWith(position: const Duration(milliseconds: 1600),
          tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)]);
      backend.emitState(live.copyWith(position: const Duration(milliseconds: 1500)));
      expect(live.currentUri, previous.currentUri);
      backend.emitState(live);
      backend.states.add(previous.copyWith(status: PlaybackStatus.completed, position: previous.duration));
      await t.pump();
      await queue.persistCurrentWatchProgress(force: true);
      expect(controller.qaPlaybackGeneration, generation);
      expect(controller.playbackState.status, PlaybackStatus.playing);
      expect(controller.historyStore.findByLocator(paths[1])!.lastPosition, live.position);
      expect(backend.openRequests.map((r) => r.uri), [paths[0], paths[1], paths[0], paths[1]]);

      final end = live.copyWith(
        status: PlaybackStatus.completed,
        position: live.duration - const Duration(milliseconds: 100),
      );
      for (final status in [
        PlaybackStatus.completed, PlaybackStatus.paused, PlaybackStatus.buffering, PlaybackStatus.completed,
      ]) {
        backend.emitState(end.copyWith(status: status));
      }
      await t.pump();
      await t.pump(const Duration(seconds: 2));
      expect(backend.openRequests.skip(4).map((r) => r.uri), [paths[2]]);
      expect(controller.currentItem?.locator, paths[2]);
      expect(controller.historyStore.findByLocator(paths[1])!.lastPosition, end.position);
    });
  }

  testWidgets('heat crest, bubble and click align at bucket 23 center', (t) async {
    final rect = await mount(t);
    final painter = t.widget<CustomPaint>(find.descendant(
      of: bar, matching: find.byWidgetPredicate((w) => w is CustomPaint && w.painter != null),
    )).painter!;
    final trace = _Canvas();
    painter.paint(trace, const Size(1440, 30));
    final path = trace.wave!.computeMetrics().first;
    Offset peak = const Offset(0, 30);
    for (var i = 0.0; i < path.length; i += .05) {
      final sample = path.getTangentForOffset(i)!.position;
      if (sample.dy < peak.dy) peak = sample;
    }
    expect(peak.dx, closeTo(282, .1));
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    final point = Offset(rect.left + rect.width * 282 / 1440, rect.center.dy);
    await mouse.moveTo(point);
    await t.pump();
    expect(find.text('04:42'), findsOneWidget);
    expect(find.text('Opening'), findsOneWidget);
    await mouse.moveTo(Offset(rect.left + rect.width * 372 / 1440, rect.center.dy));
    await t.pump();
    expect(find.text('Opening'), findsNothing);
    expect(find.text('06:12'), findsOneWidget);
    await t.tapAt(point);
    expect(backend.currentState.position, const Duration(seconds: 282));
  });

  testWidgets('late coarse 12 cannot display beneath 18 or seek a replacement', (t) async {
    final rect = await mount(t);
    Offset at(double seconds) => Offset(rect.left + rect.width * seconds / 1440, rect.center.dy);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(at(60));
    await mouse.down(at(60));
    await mouse.moveTo(at(12.1), timeStamp: const Duration(milliseconds: 20));
    await mouse.moveTo(at(18.1), timeStamp: const Duration(milliseconds: 40));
    await t.pump();
    expect(previews.pending.keys, containsAll([12, 18]));
    expect(find.text('00:18'), findsOneWidget);
    Future<void> flush(int time) async {
      previews.deliver(time);
      await t.pump();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump();
    }
    await flush(12);
    expect(card, findsNothing);
    await flush(18);
    expect(card, findsOneWidget);
    await controller.openMediaItem(_episode(2), showToast: false);
    await t.pump();
    await mouse.moveTo(at(42), timeStamp: const Duration(milliseconds: 80));
    await mouse.up();
    await t.pump();
    expect(backend.currentState.position, Duration.zero);
    expect(card, findsNothing);
    // Flush the simulated title matcher throttle after replacement.
    await t.pump(const Duration(seconds: 2));
  });

  testWidgets('seek wheel reverses and Ctrl+K repeats once in playback', (t) async {
    await mount(t, wheel: true);
    backend.emitState(backend.currentState.copyWith(position: const Duration(seconds: 60)));
    await t.pump();
    for (final (dy, target) in [(-36, 65), (-36, 70), (-36, 75), (36, 70)]) {
      t.binding.handlePointerEvent(PointerScrollEvent(
        kind: PointerDeviceKind.mouse, position: const Offset(640, 200),
        scrollDelta: Offset(0, dy.toDouble()),
      ));
      await t.pump();
      expect(backend.currentState.position.inSeconds, target);
    }
    final generation = controller.qaPlaybackGeneration;
    await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await t.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await t.pump();
    expect(find.byType(CommandPaletteOverlay), findsOneWidget);
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await t.pump();
    expect(find.byType(CommandPaletteOverlay), findsOneWidget);
    expect(controller.qaPlaybackGeneration, generation);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(find.byType(CommandPaletteOverlay), findsNothing);
  });
}
