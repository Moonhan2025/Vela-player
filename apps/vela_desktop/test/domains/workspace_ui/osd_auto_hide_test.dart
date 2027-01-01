import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost,
        kTestRuntimeConfig;

const _testMedia = MediaItem(
  id: 'w2a-osd-pip-ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'W2A OSD PiP EP01.mkv',
  locator: '/videos/W2A OSD PiP EP01.mkv',
);

const _testMediaPrev = MediaItem(
  id: 'w2a-osd-pip-ep0',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'W2A OSD PiP EP00.mkv',
  locator: '/videos/W2A OSD PiP EP00.mkv',
);

void main() {
  testWidgets(
    'queue stops borrowing hover, modal owns its own three second lease',
    (tester) async {
      await _mountShell(tester, size: const Size(1280, 720));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(300, 200));
      addTearDown(mouse.removePointer);
      final queue = find.byKey(const ValueKey('osd-episode-queue'));
      await mouse.moveTo(tester.getCenter(queue));
      await tester.pump();
      await tester.tap(queue);
      await tester.pump(const Duration(milliseconds: 300));
      await mouse.moveTo(const Offset(300, 200));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      _expectChromeHidden(tester, true);
      await mouse.moveTo(const Offset(310, 210));
      await tester.pump();
      final context = tester.element(find.byType(PlaybackOsdOverlay));
      unawaited(
        showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(content: Text('modal')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      _expectChromeHidden(tester, false);
      Navigator.of(context).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2999));
      _expectChromeHidden(tester, false);
      await tester.pump(const Duration(milliseconds: 1));
      _expectChromeHidden(tester, true);
    },
  );

  for (final fullscreen in [true, false]) {
    testWidgets('lost exit on window transition $fullscreen', (tester) async {
      final env = await _mountShell(tester, size: const Size(1280, 720));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(300, 200));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.tune_rounded)));
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      _expectChromeHidden(tester, false);
      final host = env.backend._host;
      host.emitWindowState(
        host.currentWindowState.copyWith(
          isFullscreen: fullscreen,
          isMaximized: !fullscreen,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 2999));
      _expectChromeHidden(tester, false);
      await tester.pump(const Duration(milliseconds: 1));
      _expectChromeHidden(tester, true);
    });
  }
}

void _expectChromeHidden(WidgetTester tester, bool hidden) {
  final osdIgnore = tester.widget<IgnorePointer>(
    find
        .descendant(
          of: find.byType(PlaybackOsdOverlay),
          matching: find.byType(IgnorePointer),
        )
        .first,
  );
  final osdOpacity = tester.widget<AnimatedOpacity>(
    find
        .descendant(
          of: find.byType(PlaybackOsdOverlay),
          matching: find.byType(AnimatedOpacity),
        )
        .first,
  );
  final titleIgnore = tester.widget<IgnorePointer>(
    find.byKey(const ValueKey<String>('shell-title-bar-hit')),
  );
  final titleOpacity = tester.widget<AnimatedOpacity>(
    find.byKey(const ValueKey<String>('shell-title-bar-opacity')),
  );

  expect(osdIgnore.ignoring, hidden);
  expect(osdOpacity.opacity, hidden ? 0.0 : 1.0);
  expect(titleIgnore.ignoring, hidden);
  expect(titleOpacity.opacity, hidden ? 0.0 : 1.0);
}

Future<({VelaPlayerController controller, _PipTestBackend backend})>
_mountShell(
  WidgetTester tester, {
  required Size size,
  bool longDurationWithPrevEpisode = false,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));

  final dir = Directory.systemTemp.createTempSync('vela_w2c_osd_');
  addTearDown(() => dir.deleteSync(recursive: true));

  final settings = AppSettingsStore(
    stateFilePath: p.join(dir.path, 'vela_settings.json'),
    persistToDisk: false,
  );
  final appearance = AppearanceStore(
    file: File(p.join(dir.path, 'vela_appearance.json')),
  );
  final shortcuts = ShortcutCoordinator(directory: dir);
  final pipeline = VelaDanmakuPipeline();
  await tester.runAsync(() async {
    await settings.load();
    await shortcuts.load();
    await appearance.load();
  });
  addTearDown(pipeline.dispose);
  addTearDown(shortcuts.dispose);
  addTearDown(appearance.dispose);
  addTearDown(settings.dispose);

  final backend = _PipTestBackend(
    initialDuration: longDurationWithPrevEpisode
        ? const Duration(hours: 1, minutes: 30)
        : const Duration(minutes: 24),
  );
  final provider = _PipMediaProvider(
    playlist: longDurationWithPrevEpisode
        ? const <MediaItem>[_testMediaPrev, _testMedia]
        : const <MediaItem>[_testMedia],
  );
  final controller = VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline,
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: settings,
  );
  addTearDown(controller.dispose);

  await tester.pumpWidget(
    VelaDesktopApp(
      controller: controller,
      appearanceStore: appearance,
      shortcutCoordinator: shortcuts,
    ),
  );
  await tester.pump(const Duration(milliseconds: 500));

  await tester.runAsync(
    () => controller.openMediaItem(_testMedia, showToast: false),
  );
  await tester.pump(const Duration(milliseconds: 120));
  return (controller: controller, backend: backend);
}

class _PipTestSurfaceHost extends ControlCenterFakeSurfaceHost {
  @override
  Future<bool> togglePictureInPicture() async {
    final next = !currentWindowState.isPip;
    emitWindowState(
      currentWindowState.copyWith(
        isPip: next,
        isFullscreen: false,
        isMaximized: false,
      ),
    );
    return next;
  }
}

class _PipTestBackend extends ControlCenterFakePlayerBackend {
  _PipTestBackend({required this.initialDuration})
    : _host = _PipTestSurfaceHost();

  final Duration initialDuration;
  final _PipTestSurfaceHost _host;
  final _stateCtrl = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateCtrl.stream;

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: const Duration(minutes: 2),
      duration: initialDuration,
      tracks: const <TrackInfo>[
        TrackInfo(
          id: '1',
          type: TrackType.audio,
          title: '日语 2.0',
          language: 'ja',
          isSelected: true,
        ),
        TrackInfo(
          id: '2',
          type: TrackType.subtitle,
          title: '简体中文',
          language: 'zh',
          isSelected: true,
        ),
        TrackInfo(
          id: '3',
          type: TrackType.subtitle,
          title: 'English',
          language: 'en',
        ),
      ],
    );
    _stateCtrl.add(_state);
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'sid') return '2';
    return super.getEngineProperty(name);
  }

  @override
  Future<void> dispose() async {
    await _stateCtrl.close();
    await _host.dispose();
    await super.dispose();
  }
}

class _PipMediaProvider extends ControlCenterFakeMediaProvider {
  _PipMediaProvider({required this.playlist});

  final List<MediaItem> playlist;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => MediaCatalogPage(items: playlist);
}
