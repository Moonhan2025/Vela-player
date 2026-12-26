import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost,
        kTestRuntimeConfig;

const _episode = MediaItem(
  id: 'v094-episode',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Episode 01',
  locator: 'episode-01.mkv',
);

const _settingsButton = ValueKey('osd-settings');
const _centerKey = ValueKey('control-center-overlay');
const _marginSlider = ValueKey('danmaku-bottom-safe-margin-slider');
const _overlayAnimation = Duration(milliseconds: 240);
const _beforeDebounce = Duration(milliseconds: 149);
const _oneMillisecond = Duration(milliseconds: 1);

void main() {
  testWidgets('corrupt startup files recover through the shell and preserve S-01',
      (tester) async {
    final directory = _temporaryDirectory();
    const damagedFiles = {
      'vela_appearance.json': '{"accent":',
      'vela_shortcuts.json': '{"bindings":',
      'vela_settings.json': '{"playback":',
    };
    for (final entry in damagedFiles.entries) {
      File(p.join(directory.path, entry.key)).writeAsStringSync(entry.value);
    }

    final appearance = AppearanceStore(directory: directory);
    final shortcuts = ShortcutCoordinator(directory: directory);
    addTearDown(appearance.dispose);
    addTearDown(shortcuts.dispose);
    final controller = _controller(
      _RecordingBackend(),
      settings: AppSettingsStore(
        stateFilePath: p.join(directory.path, 'vela_settings.json'),
      ),
    );
    await _mount(tester, controller, appearance: appearance, shortcuts: shortcuts);
    for (final entry in damagedFiles.entries) {
      final backup = File(p.join(directory.path, '${entry.key}.corrupt.bak'));
      expect(backup.readAsStringSync(), entry.value);
    }
    expect(appearance.preferences, AppearancePreferences.defaults);
    expect(shortcuts.config.toJson(), ShortcutConfig.defaults.toJson());
    expect(controller.playbackPreferencesNotifier.value, PlaybackPreferences.defaults);

    final tokens = appearance.tokens;
    expect(tokens.stageMaskColor, const Color(0xFF0D0D0D));
    expect(tokens.surfaceColor, const Color(0xFF14161D));
    expect(tokens.insetSurfaceColor, const Color(0xFF0F1117));
    expect(tokens.accentColor, const Color(0xFFFB7299));

    await _open(tester, controller);
    await _showControlCenter(tester, 'shortcuts');
    final center = find.byKey(_centerKey);
    final binding = find.byKey(const ValueKey((ShortcutAction.togglePlayPause, false)));
    await tester.ensureVisible(binding);
    await tester.tap(binding);
    await tester.pump();
    await tester.pump(_overlayAnimation);
    expect(find.text('清除绑定'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(_overlayAnimation);
    expect(find.text('清除绑定'), findsNothing);
    expect(center, findsOneWidget);
    expect(shortcuts.config.toJson(), ShortcutConfig.defaults.toJson());

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(_overlayAnimation);
    expect(center, findsNothing);

    await _showControlCenter(tester, 'appearance');
    final pane = find.byType(AppearanceSettingsPane);
    expect(pane, findsOneWidget);
    expect(find.descendant(
      of: pane,
      matching: find.textContaining('系统标题栏', skipOffstage: false),
    ), findsNothing);
    // OLED moved to the theme selector.
    expect(find.descendant(of: pane, matching: find.byType(Switch)), findsNWidgets(4));
    for (final label in ['跟随系统', '减少动态效果', '主页封面环境光微渗色', '极简模式隐藏顶栏']) {
      expect(find.descendant(of: pane, matching: find.text(label)), findsOneWidget);
    }

    await tester.runAsync(() => appearance.setOledPureBlack(true));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(_overlayAnimation);
    await tester.runAsync(controller.closeCurrentMedia);
    await tester.pump();
    await tester.pump(_overlayAnimation);
    final mask = tester.widget<ColoredBox>(
      find.byKey(const ValueKey('empty-stage-mask')),
    );
    expect(appearance.tokens.stageMaskColor, const Color(0xFF000000));
    expect(appearance.tokens.stageMaskColor.a, 1.0);
    expect(mask.color, const Color(0xFF000000));
    expect(mask.color.a, 1.0);
    expect(controller.playerBackend.surfaceHost.currentWindowState.isStageVisible, isFalse);
  });

  testWidgets('compare key debounces both edges and restores real RIFE policy on blur',
      (tester) async {
    final directory = _temporaryDirectory();
    final conf = File(p.join(directory.path, 'animejanai.conf'))
      ..writeAsStringSync('''
[global]
backend=TensorRT
[slot_1]
profile_name=RIFE
chain_1_rife=yes
''');
    final runtime = VelaRuntimeConfig(
      ajiRuntimeRoot: directory.path,
      animejanaiConfPath: conf.path,
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    );
    final dllMarker = File(runtime.ajiDllPath);
    dllMarker.parent.createSync(recursive: true);
    dllMarker.createSync();

    final backend = _RecordingBackend();
    final engine = (await tester.runAsync(() async =>
        AnimeJaNaiQualityEngine(backend: backend)))!;
    final controller = _controller(backend, engine: engine, runtime: runtime);
    await _mount(tester, controller);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await _open(tester, controller, preferredSlot: 1);
    expect(controller.activeSlotSpec.usesRife, isTrue);
    expect(backend.properties['video-sync'], 'audio');
    expect(backend.properties['interpolation'], 'no');
    backend.commands.clear();
    backend.propertyWrites.clear();

    const compareKey = LogicalKeyboardKey.keyC;
    await tester.sendKeyDownEvent(compareKey);
    await tester.pump(_beforeDebounce);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.pendingPress);
    await tester.sendKeyUpEvent(compareKey);
    await tester.pump(kHoldCompareDebounce);
    expect(engine.activeSlot, 1);
    expect(backend.commands, isEmpty);
    expect(backend.propertyWrites, isEmpty);

    Future<void> waitForSlot(int slot) async {
      // Keep the fake clock still while the real runtime existence check runs.
      for (var attempts = 0; engine.activeSlot != slot && attempts < 100; attempts++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(engine.activeSlot, slot);
    }

    await tester.sendKeyDownEvent(compareKey);
    await tester.pump(_beforeDebounce);
    expect(backend.commands, isEmpty);
    await tester.pump(_oneMillisecond);
    await waitForSlot(0);
    expect(find.text('原画对比中 (S0)'), findsOneWidget);
    expect(backend.properties['video-sync'], 'display-resample');
    expect(backend.properties['interpolation'], 'yes');
    expect(backend.properties['tscale'], 'oversample');

    // A quick re-press while release is pending keeps S0 uninterrupted.
    await tester.sendKeyUpEvent(compareKey);
    await tester.pump(_beforeDebounce);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.pendingRelease);
    await tester.sendKeyDownEvent(compareKey);
    await tester.pump(_oneMillisecond);
    expect(backend.commands, [
      ['vf-command', 'aji', 'slot', '0'],
    ]);

    await tester.sendKeyUpEvent(compareKey);
    await tester.pump(_beforeDebounce);
    expect(engine.activeSlot, 0);
    await tester.pump(_oneMillisecond);
    await waitForSlot(1);
    expect(backend.properties['video-sync'], 'audio');
    expect(backend.properties['interpolation'], 'no');

    await tester.sendKeyDownEvent(compareKey);
    await tester.pump(kHoldCompareDebounce);
    await waitForSlot(0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await waitForSlot(1);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
    expect(find.text('原画对比中 (S0)'), findsNothing);
    expect(backend.properties['video-sync'], 'audio');
    expect(backend.properties['interpolation'], 'no');
    await tester.sendKeyUpEvent(compareKey);
    await tester.pump(kHoldCompareDebounce);
    expect(backend.commands, [
      ['vf-command', 'aji', 'slot', '0'],
      ['vf-command', 'aji', 'slot', '1'],
      ['vf-command', 'aji', 'slot', '0'],
      ['vf-command', 'aji', 'slot', '1'],
    ]);
  });

  testWidgets('new chapter reveals the title bar once without rebuilding the stage', (tester) async {
    final backend = _RecordingBackend();
    final controller = _controller(backend);
    await _mount(tester, controller);
    await _open(tester, controller);
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(_overlayAnimation);
    final titleOpacity = find.byKey(const ValueKey('shell-title-bar-opacity'));
    expect(tester.widget<AnimatedOpacity>(titleOpacity).opacity, 0);

    final stage = find.byType(DanmakuCanvasOverlay);
    final originalCanvas = tester.widget<DanmakuCanvasOverlay>(stage);
    final titleBar = find.byType(CustomTitleBar);
    final originalTitleBar = tester.widget(titleBar);
    expect(originalCanvas.topPadding, 28.0);
    final suggestions = controller.skipSuggestionListenable as ValueNotifier<ChapterSkipSuggestion?>;
    const chapter = MediaChapter(
      index: 1, title: 'Opening', start: Duration(seconds: 10), kind: ChapterSegmentKind.opening,
    );
    suggestions.value = const ChapterSkipSuggestion(chapter: chapter, targetPosition: Duration(seconds: 20));
    await tester.pump();
    expect(tester.widget<AnimatedOpacity>(titleOpacity).opacity, 1);
    expect(tester.widget(stage), same(originalCanvas));
    expect(tester.widget(titleBar), same(originalTitleBar));

    await tester.pump(const Duration(seconds: 2));
    suggestions.value = const ChapterSkipSuggestion(chapter: chapter, targetPosition: Duration(seconds: 21));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(_overlayAnimation);
    expect(tester.widget<AnimatedOpacity>(titleOpacity).opacity, 0);
    expect(find.text('跳过片头').hitTestable(), findsNothing);

    await tester.runAsync(() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyG);
      await pumpEventQueue(times: 2);
    });
    expect(backend.seeks, [(const Duration(seconds: 21), true)]);

    final host = backend.surfaceHost as ControlCenterFakeSurfaceHost;
    host.emitWindowState(host.currentWindowState.copyWith(isFullscreen: true));
    await tester.pump();
    expect(tester.widget<DanmakuCanvasOverlay>(stage).topPadding, 12.0);
  });

  testWidgets('MKV chapters drive seekbar ticks and manual OP plus automatic ED skip',
      (tester) async {
    final backend = _RecordingBackend();
    final controller = _controller(backend);
    await _mount(tester, controller);
    await _open(tester, controller);

    const openingEnd = Duration(seconds: 20);
    const episodeEnd = Duration(seconds: 100);
    backend.position(const Duration(seconds: 12));
    await tester.pump();
    expect(controller.chaptersListenable.value.map((chapter) => chapter.kind), [
      ChapterSegmentKind.regular,
      ChapterSegmentKind.opening,
      ChapterSegmentKind.regular,
      ChapterSegmentKind.ending,
    ]);
    final marks = find.descendant(
      of: find.byKey(const ValueKey('osd-seekbar')),
      matching: find.byType(CustomPaint),
    );
    final painter = tester.widget<CustomPaint>(marks).painter!;
    expect((Canvas canvas) => painter.paint(canvas, tester.getSize(marks)),
        paintsExactlyCountTimes(#drawLine, 3));

    await tester.runAsync(() async {
      await tester.tap(find.text('跳过片头'));
      await pumpEventQueue(times: 2);
    });
    await tester.pump();
    expect(backend.seeks, [(openingEnd, true)]);
    expect(find.text('跳过片头'), findsNothing);
    await tester.runAsync(() async {
      await controller.setAutoSkipOpEd(true);
      backend.position(const Duration(seconds: 90));
      await pumpEventQueue(times: 2);
    });
    await tester.pump();
    expect(backend.seeks, [(openingEnd, true), (episodeEnd, true)]);
    expect(controller.activeToast?.title, '已自动跳过片尾');
    await tester.runAsync(() async {
      backend.position(const Duration(seconds: 91));
      await pumpEventQueue(times: 2);
    });
    await tester.pump();
    expect(backend.seeks, hasLength(2));
  });

  testWidgets('drop, delay shortcuts and native screenshot use the active engine session',
      (tester) async {
    final directory = _temporaryDirectory();
    final drops = StreamController<List<String>>();
    addTearDown(drops.close);
    final backend = _RecordingBackend();
    final controller = _controller(backend, drops: drops.stream, screenshots: directory);
    await _mount(tester, controller);
    await _open(tester, controller);

    await tester.runAsync(() async {
      drops.add(['alternate audio.FLAC']);
      await pumpEventQueue(times: 2);
    });
    await tester.pump();
    expect(backend.commands, [
      ['audio-add', 'alternate audio.FLAC', 'select'],
    ]);
    expect(controller.activeToast?.title, '已加载外挂音轨');

    await tester.runAsync(() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await pumpEventQueue(times: 2);
    });
    await tester.pump();
    expect(backend.properties['sub-delay'], '0.1');
    expect(backend.properties['audio-delay'], '-0.05');
    expect(controller.subDelaySecondsListenable.value, 0.1);
    expect(controller.audioDelaySecondsListenable.value, -0.05);

    await tester.runAsync(() async {
      for (final mode in ['subtitles', 'video']) {
        await controller.setScreenshotIncludeSubtitles(mode == 'subtitles');
        final path = await controller.captureScreenshot();
        expect(path, isNotNull);
        expect(p.dirname(path!), directory.path);
        expect(p.extension(path), '.png');
        expect(backend.commands.last, ['screenshot-to-file', path, mode]);
        expect(File(path).lengthSync(), greaterThan(0));
      }
    });
  });

  testWidgets('control center bottom safe margin moves live bottom-fixed danmaku',
      (tester) async {
    final backend = _RecordingBackend();
    final pipeline = VelaDanmakuPipeline();
    final controller = _controller(backend, pipeline: pipeline);
    await _mount(tester, controller);
    await _open(tester, controller);
    await pipeline.applyRemoteComments(
      episodeKey: 'v094-episode',
      comments: const [
        DanmakuComment(
          id: 'bottom',
          sourceId: 'remote',
          timestamp: Duration(seconds: 1),
          text: 'Bottom',
          mode: DanmakuMode.bottomFixed,
          colorArgb: 0xFFFFFFFF,
        ),
      ],
      label: 'remote',
      serverUrl: '',
      serverLabel: '',
      sourceId: 'remote',
    );
    backend.position(const Duration(seconds: 2));
    await tester.pump();
    final canvas = find.byType(DanmakuCanvasOverlay);
    final debug = tester.state(canvas) as DanmakuCanvasOverlayDebugHandle;
    final originalY = debug.firstActiveItemY;
    expect(originalY, isNotNull);

    await _showControlCenter(tester, 'danmaku');
    final margin = find.byKey(_marginSlider);
    await tester.ensureVisible(margin);
    final slider = tester.widget<Slider>(margin);
    expect(slider.min, 0);
    expect(slider.max, 240);
    slider.onChanged!(240);
    await tester.pump();
    expect(pipeline.filterConfig.bottomSafeMarginPx, 240);
    expect(find.text('240 px'), findsOneWidget);
    expect(debug.firstActiveItemY, lessThan(originalY!));
    expect(tester.getSize(canvas).height - debug.firstActiveItemY!, greaterThan(240));

    tester.widget<Slider>(margin).onChanged!(0);
    await tester.pump();
    expect(debug.firstActiveItemY, originalY);
  });

  testWidgets(
    'playback title bar paints above danmaku with a light scrim and click-through tail',
    (tester) async {
      final backend = _RecordingBackend();
      final controller = _controller(backend);
      await _mount(tester, controller);

      final chromeStrip = find.byKey(
        const ValueKey<String>('workspace-window-chrome-strip'),
      );
      expect(tester.getSize(chromeStrip).height, 42.0);

      await _open(tester, controller);
      final scrimFinder = find.byKey(const ValueKey<String>('custom-title-bar-scrim'));
      expect(tester.getSize(scrimFinder).height, 72.0);

      final scrimBox = tester.widget<DecoratedBox>(scrimFinder).decoration as BoxDecoration;
      final gradient = scrimBox.gradient! as LinearGradient;
      expect(gradient.colors, const [
        Color(0x8C000000),
        Color(0x4D000000),
        Color(0x1A000000),
        Colors.transparent,
      ]);

      final shellStack = tester.widget<Stack>(
        find.descendant(of: find.byType(Scaffold), matching: find.byType(Stack)).first,
      );
      final stageIndex = shellStack.children.indexWhere(
        (child) =>
            find
                .descendant(
                  of: find.byWidget(child),
                  matching: find.byType(DanmakuCanvasOverlay),
                )
                .evaluate()
                .isNotEmpty,
      );
      final titleBarIndex = shellStack.children.indexWhere(
        (child) =>
            find
                .descendant(
                  of: find.byWidget(child),
                  matching: find.byType(CustomTitleBar),
                )
                .evaluate()
                .isNotEmpty,
      );
      expect(stageIndex, greaterThanOrEqualTo(0));
      expect(titleBarIndex, greaterThan(stageIndex));

      // Tapping inside the 48 px title strip does not toggle playback, whereas
      // tapping the lower 24 px gradient tail passes through to the video stage.
      await tester.tapAt(const Offset(420, 24));
      await tester.pump(const Duration(milliseconds: 350));
      expect(backend.playPauseCalls, 0);

      await tester.tapAt(const Offset(420, 60));
      await tester.pump(const Duration(milliseconds: 350));
      expect(backend.playPauseCalls, 1);
    },
  );
}

Directory _temporaryDirectory() {
  final directory = Directory.systemTemp.createTempSync('vela-v094-regression-');
  addTearDown(() => directory.delete(recursive: true));
  return directory;
}

VelaPlayerController _controller(
  _RecordingBackend backend, {
  QualityProfileEngine? engine,
  VelaRuntimeConfig runtime = kTestRuntimeConfig,
  AppSettingsStore? settings,
  DanmakuPipeline? pipeline,
  Stream<List<String>>? drops,
  Directory? screenshots,
}) {
  final provider = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: runtime,
    playerBackend: backend,
    qualityEngine: engine ?? ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline ?? ControlCenterFakeDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: settings,
    droppedFilesStream: drops,
    screenshotDirectory: screenshots,
    screenshotFallbackDirectory: screenshots,
  );
}

Future<void> _mount(
  WidgetTester tester,
  VelaPlayerController controller, {
  AppearanceStore? appearance,
  ShortcutCoordinator? shortcuts,
}) async {
  final directory = _temporaryDirectory();
  final appearanceStore = appearance ?? AppearanceStore(directory: directory);
  final coordinator = shortcuts ?? ShortcutCoordinator(directory: directory);
  if (appearance == null) addTearDown(appearanceStore.dispose);
  if (shortcuts == null) addTearDown(coordinator.dispose);

  await tester.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.runAsync(
    () => Future.wait([
      appearanceStore.load(),
      coordinator.load(),
      controller.initialize(),
    ]),
  );
  await tester.pumpWidget(VelaDesktopApp(
    controller: controller,
    startupArgs: const ['skip'],
    appearanceStore: appearanceStore,
    shortcutCoordinator: coordinator,
  ));
  await tester.pump();
}

Future<void> _open(
  WidgetTester tester,
  VelaPlayerController controller, {
  int? preferredSlot,
}) async {
  await tester.runAsync(() => controller.openMediaItem(
    _episode,
    preferredSlot: preferredSlot,
    showToast: false,
  ));
  await tester.pump();
  expect(controller.playbackState.hasMedia, isTrue);
}

Future<void> _showControlCenter(WidgetTester tester, String section) async {
  await tester.tap(find.byKey(_settingsButton));
  await tester.pump();
  await tester.pump(_overlayAnimation);
  await tester.tap(find.byKey(ValueKey('control-center-nav-$section')));
  await tester.pump();
  await tester.pump(_overlayAnimation);
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final commands = <List<String>>[];
  final properties = <String, String>{};
  final propertyWrites = <(String, String)>[];
  final seeks = <(Duration, bool)>[];
  int playPauseCalls = 0;
  final _playback = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState();

  @override
  Future<void> togglePlayPause() async {
    playPauseCalls++;
    _emit(_state.copyWith(
      status: _state.isPlaying ? PlaybackStatus.paused : PlaybackStatus.playing,
    ));
  }

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _playback.stream;

  void _emit(PlaybackState state) {
    _state = state;
    _playback.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    _emit(PlaybackState(
      currentUri: request.uri,
      status: PlaybackStatus.playing,
      duration: const Duration(seconds: 100),
    ));
  }

  void position(Duration value) => _emit(_state.copyWith(position: value));

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seeks.add((position, exact));
    this.position(position);
  }

  @override
  Future<void> stop() async => _emit(const PlaybackState());

  @override
  Future<String?> getEngineProperty(String name) async =>
      name == 'chapter-list'
          ? '[{"title":"Cold open","time":0},{"title":"OP","time":10},'
              '{"title":"Part A","time":20},{"title":"ED","time":85}]'
          : properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
    propertyWrites.add((name, value));
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
    if (command.first == 'screenshot-to-file') {
      await File(command[1]).writeAsBytes([1]);
    }
  }

  @override
  Future<void> dispose() async {
    await _playback.close();
    await super.dispose();
  }
}
