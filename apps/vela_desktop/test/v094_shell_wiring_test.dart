import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart';

const _stagePoint = Offset(640, 200);
const _media = MediaItem(
  id: 'shell-test',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Episode 01',
  locator: 'episode-01.mkv',
);

void main() {
  testWidgets('opening Control Center restores a live S0 comparison', (tester) async {
    final engine = ControlCenterFakeQualityEngine();
    final controller = await _mountShell(tester, engine: engine);
    await controller.openMediaItem(_media, preferredSlot: 1, showToast: false);
    await tester.pump();
    controller.handleHoldCompareKeyDown();
    await tester.pump(kHoldCompareDebounce);
    expect(engine.activeSlot, 0);

    await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
    await tester.pump();
    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    expect(engine.activeSlot, 1);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
  });

  testWidgets('compare key enters S0 and window deactivation restores the slot', (tester) async {
    final engine = ControlCenterFakeQualityEngine();
    final controller = await _mountShell(tester, engine: engine);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await controller.openMediaItem(_media, preferredSlot: 1, showToast: false);
    await tester.pump();
    final cutout = find.byKey(const ValueKey<String>('plan-b-stage-cutout'));
    final before = tester.widget(cutout);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
    await tester.pump(kHoldCompareDebounce);
    expect(engine.activeSlot, 0);
    expect(find.text('原画对比中 (S0)'), findsOneWidget);
    expect(tester.widget(cutout), same(before));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(engine.activeSlot, 1);
    expect(find.text('原画对比中 (S0)'), findsNothing);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
  });

  testWidgets('closing media restores the held slot and ignores the late key-up', (tester) async {
    final engine = ControlCenterFakeQualityEngine();
    final controller = await _mountShell(tester, engine: engine);
    await controller.openMediaItem(_media, preferredSlot: 1, showToast: false);
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.backquote);
    await tester.pump(kHoldCompareDebounce);
    expect(engine.activeSlot, 0);

    await controller.closeCurrentMedia();
    await tester.pump();
    expect(engine.activeSlot, 1);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
    expect(find.text('原画对比中 (S0)'), findsNothing);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.backquote);
    await tester.pump(kHoldCompareDebounce);
    expect(engine.activeSlot, 1);
  });

  testWidgets('wheel failure reports once and the next step uses the confirmed base', (tester) async {
    final backend = _RecordingBackend();
    final controller = await _mountShell(tester, backend: backend);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    await controller.audioCoordinator.setVolume(50);
    backend.rejectNext = true;
    _scroll(tester, _stagePoint);
    _scroll(tester, _stagePoint, dy: 36);
    await tester.pump();
    expect(backend.volumes, [50, 45]);
    expect(controller.activeToast?.title, '无法调整音量');
  });

  testWidgets('wheel bursts use confirmed volume through a cap change', (tester) async {
    final backend = _RecordingBackend();
    final controller = await _mountShell(tester, backend: backend);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    final audio = controller.audioCoordinator;
    await audio.setVolume(50);
    _scroll(tester, _stagePoint);
    _scroll(tester, _stagePoint);
    await tester.pump();
    expect(backend.volumes, [50, 55, 60]);
    await audio.setVolume(50);
    _scroll(tester, _stagePoint);
    _scroll(tester, _stagePoint, dy: 36);
    await tester.pump();
    expect(backend.volumes.skip(3), [50, 55, 50]);
    await audio.setVolumeMax(200);
    final pending = [
      audio.setVolume(150),
      audio.setVolumeMax(100),
      audio.setVolumeMax(200),
    ];
    _scroll(tester, _stagePoint);
    await Future.wait(pending);
    await tester.pump();
    expect(backend.volumes.skip(6), [150, 100, 105]);
    expect(backend.muteWrites, isEmpty);
  });

  testWidgets('stage wheel adjusts volume without leaking through modal layers', (tester) async {
    final backend = _RecordingBackend();
    final controller = await _mountShell(tester, backend: backend);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    expect(controller.audioCoordinator.preferencesNotifier.value.volumeMax, 100);
    expect(controller.playbackState.volume, 100);

    _scroll(tester, _stagePoint, dy: 36);
    await tester.pump();
    expect(backend.volumes, [95.0]);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.pump();
    _scroll(tester, _stagePoint);
    await tester.pump();
    expect(backend.volumes, hasLength(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
    await tester.pump(const Duration(milliseconds: 240));
    _scroll(tester, tester.getCenter(find.byType(ControlCenterOverlay)));
    await tester.pump();
    expect(backend.volumes, hasLength(1));

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('osd-episode-queue')));
    await tester.pump(const Duration(milliseconds: 240));
    _scroll(tester, const Offset(1160, 260));
    _scroll(tester, _stagePoint);
    await tester.pump();
    expect(backend.volumes, hasLength(1));
  });

  testWidgets('rebound Ctrl+J taps seek and holds 2.5x even if Ctrl is released first', (tester) async {
    final shortcuts = ShortcutCoordinator(directory: _tempDirectory());
    addTearDown(shortcuts.dispose);
    await tester.runAsync(() => shortcuts.rebind(
      action: ShortcutAction.seekForward,
      isSecondary: false,
      chord: ShortcutChord(usbHidUsage: PhysicalKeyboardKey.keyJ.usbHidUsage, ctrl: true),
    ));
    final backend = _RecordingBackend();
    final controller = await _mountShell(tester, backend: backend, shortcuts: shortcuts);
    await controller.setHoldBoostRate(2.5);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    backend.rates.clear();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    expect(backend.seeks, isEmpty);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    expect(backend.seeks, [const Duration(seconds: 5)]);
    expect(backend.rates, isEmpty);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyJ);
    await tester.pump(const Duration(milliseconds: 250));
    expect(backend.rates, [2.5]);
    expect(find.text('2.5x 快进中'), findsOneWidget);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyJ);
    await tester.pump();
    expect(backend.rates, [2.5, 1.0]);
    expect(backend.seeks, hasLength(1));
    expect(find.text('2.5x 快进中'), findsNothing);

    final press = await tester.startGesture(_stagePoint, kind: PointerDeviceKind.mouse);
    await tester.pump(kLongPressTimeout);
    expect(backend.rates, [2.5, 1.0, 2.5]);
    expect(find.text('2.5x 快进中'), findsOneWidget);
    await press.up();
    await tester.pump();
    expect(backend.rates, [2.5, 1.0, 2.5, 1.0]);
  });

  testWidgets('mouse bindings switch live and wheel seek wakes the OSD', (tester) async {
    final shortcuts = ShortcutCoordinator(directory: _tempDirectory());
    addTearDown(shortcuts.dispose);
    await tester.runAsync(() async {
      await shortcuts.setMouseWheelAction(MouseWheelAction.seek);
      await shortcuts.setMouseDoubleClickAction(MouseDoubleClickAction.togglePlayPause);
    });
    final backend = _RecordingBackend();
    final controller = await _mountShell(tester, backend: backend, shortcuts: shortcuts);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    expect(tester.widget<PlaybackOsdOverlay>(find.byType(PlaybackOsdOverlay)).visible, isFalse);

    _scroll(tester, _stagePoint);
    await tester.pump();
    expect(tester.widget<PlaybackOsdOverlay>(find.byType(PlaybackOsdOverlay)).visible, isTrue);
    _scroll(tester, _stagePoint, dy: 36);
    await tester.pump();
    // The backend has not acknowledged a position. Reverse the pending target.
    expect(backend.seeks, const [Duration(seconds: 5), Duration.zero]);
    expect(backend.volumes, isEmpty);
    await _doubleTap(tester);
    expect(backend.playPauseToggles, 1);

    await tester.runAsync(() async {
      await shortcuts.setMouseWheelAction(MouseWheelAction.none);
      await shortcuts.setMouseDoubleClickAction(MouseDoubleClickAction.none);
    });
    _scroll(tester, _stagePoint);
    await _doubleTap(tester);
    expect(backend.seeks, hasLength(2));
    expect(backend.playPauseToggles, 1);

    await tester.runAsync(() => shortcuts.setMouseWheelAction(MouseWheelAction.seek));
    await tester.pump();
    for (final dy in [-36.0, -36.0, 36.0]) {
      _scroll(tester, _stagePoint, dy: dy);
      await tester.pump();
    }
    expect(backend.seeks, const [
      Duration(seconds: 5), Duration.zero,
      Duration(seconds: 5), Duration(seconds: 10), Duration(seconds: 5),
    ]);
    expect(backend.volumes, isEmpty);
  });

  testWidgets('changing appearance preserves the shell and live danmaku stage', (tester) async {
    final directory = _tempDirectory();
    final appearance = AppearanceStore(directory: directory);
    final shortcuts = ShortcutCoordinator(directory: directory);
    addTearDown(appearance.dispose);
    addTearDown(shortcuts.dispose);
    await tester.runAsync(() async {
      await appearance.load();
      await shortcuts.load();
    });
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = _controller();
    await tester.pumpWidget(VelaDesktopApp(
      controller: controller,
      startupArgs: const ['skip'],
      appearanceStore: appearance,
      shortcutCoordinator: shortcuts,
    ));
    await controller.openMediaItem(_media, showToast: false);
    // Flush the normal native-stage synchronization from opening the media.
    await tester.pump();
    await tester.pump();
    final shell = tester.widget(find.byType(VelaShellPage));
    final canvas = tester.widget(find.byType(DanmakuCanvasOverlay));
    final cutout = find.byKey(const ValueKey<String>('plan-b-stage-cutout'));
    final stage = tester.element(cutout);

    final next = const AppearancePreferences(
      accent: VelaAccentPalette.skyCyan,
      oledPureBlack: true,
      reduceMotion: true,
    );
    await tester.runAsync(() => appearance.update(next));
    await tester.pump();
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.theme?.colorScheme, velaDesktopTheme(AppFontConfig.defaults, next.accent).colorScheme);
    expect(app.themeAnimationDuration, Duration.zero);
    expect(tester.widget(find.byType(VelaShellPage)), same(shell));
    expect(tester.widget(find.byType(DanmakuCanvasOverlay)), same(canvas));
    expect(tester.element(cutout), same(stage));
    expect(tester.widget<ColoredBox>(cutout).color, const Color(0x01000000));

    await controller.closeCurrentMedia();
    // Mount the returning shelf before measuring its first-screen animation.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final mask = tester.widget<ColoredBox>(
      find.byKey(const ValueKey<String>('empty-stage-mask')),
    );
    expect(mask.color, const Color(0xFF000000));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('Chinese composition shields all new bare-letter shortcuts', (tester) async {
    final backend = _RecordingBackend();
    final engine = ControlCenterFakeQualityEngine();
    final controller = await _mountShell(tester, backend: backend, engine: engine);
    await controller.openMediaItem(_media, preferredSlot: 1, showToast: false);
    await tester.pump();
    await tester.tap(find.byType(TextField).first);
    await tester.pump();
    tester.testTextInput.updateEditingValue(const TextEditingValue(
      text: '中文',
      selection: TextSelection.collapsed(offset: 2),
      composing: TextRange(start: 0, end: 2),
    ));
    backend.properties.clear();
    for (final key in [
      LogicalKeyboardKey.keyQ,
      LogicalKeyboardKey.keyZ,
      LogicalKeyboardKey.keyX,
      LogicalKeyboardKey.keyA,
      LogicalKeyboardKey.keyS,
      LogicalKeyboardKey.keyG,
      LogicalKeyboardKey.keyM,
    ]) {
      await tester.sendKeyEvent(key);
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
    await tester.pump(kHoldCompareDebounce);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
    expect(engine.activeSlot, 1);
    expect(controller.holdCompareListenable.value.phase, HoldComparePhase.idle);
    expect(backend.properties, isEmpty);
    expect(backend.muteWrites, isEmpty);
    expect(backend.seeks, isEmpty);
    expect(find.text('中文'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
    expect(controller.subDelaySecondsListenable.value, closeTo(0.1, 0.001));
    expect(backend.muteWrites, [true]);
  });

  testWidgets('reduced motion immediately shows accent toast and omits icon transforms', (tester) async {
    const toast = VelaToastMessage(id: 1, title: 'shell toast');
    await tester.pumpWidget(
      VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(
          reduceMotion: true,
          accent: VelaAccentPalette.skyCyan,
        )),
        child: MaterialApp(
          home: Scaffold(
            body: Column(children: [
              const VelaLeftSlideToast(toast: toast),
              VelaInteractiveIconButton(
                icon: Icons.settings,
                onTap: () {},
                rotateOnHoverDegrees: -45,
              ),
            ]),
          ),
        ),
      ),
    );
    expect(find.text(toast.title), findsOneWidget);
    final accent = find.byWidgetPredicate((widget) =>
        widget is Container && (widget.decoration as BoxDecoration?)?.color ==
            const Color(0xFF00AEEC));
    expect(accent, findsOneWidget);
    expect(find.descendant(
      of: find.byType(VelaInteractiveIconButton),
      matching: find.byType(Transform),
    ), findsNothing);
  });

  testWidgets('OLED empty stage has an opaque black mask', (tester) async {
    await _mountShell(
      tester,
      appearance: const AppearancePreferences(oledPureBlack: true),
    );
    final mask = tester.widget<ColoredBox>(
      find.byKey(const ValueKey<String>('empty-stage-mask')),
    );
    expect(mask.color, const Color(0xFF000000));
    expect(mask.color.a, 1.0);
  });

  testWidgets('idle empty shell schedules no recurring frames', (tester) async {
    await _mountShell(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('reduced-motion OLED splash paints black and completes immediately', (tester) async {
    var finished = 0;
    await tester.pumpWidget(
      VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          const AppearancePreferences(oledPureBlack: true, reduceMotion: true),
        ),
        child: MaterialApp(
          home: VelaStartupSplash(onFinished: () => finished++),
        ),
      ),
    );
    final mask = tester.widget<ColoredBox>(
      find.byKey(const ValueKey<String>('vela-startup-splash')),
    );
    expect(finished, 1);
    expect(mask.color, const Color(0xFF000000));
    expect(mask.color.a, 1.0);
    expect(tester.binding.transientCallbackCount, 0);
  });
}

void _scroll(WidgetTester tester, Offset position, {double dy = -36}) {
  tester.binding.handlePointerEvent(PointerScrollEvent(
    kind: PointerDeviceKind.mouse,
    position: position,
    scrollDelta: Offset(0, dy),
  ));
}

Future<void> _doubleTap(WidgetTester tester) async {
  await tester.tapAt(_stagePoint, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 60));
  await tester.tapAt(_stagePoint, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 350));
}

Future<VelaPlayerController> _mountShell(
  WidgetTester tester, {
  ControlCenterFakePlayerBackend? backend,
  ControlCenterFakeQualityEngine? engine,
  ShortcutCoordinator? shortcuts,
  AppearancePreferences appearance = AppearancePreferences.defaults,
}) async {
  await tester.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final controller = _controller(backend: backend, engine: engine);
  addTearDown(controller.dispose);
  final directory = _tempDirectory();
  final appearanceStore = AppearanceStore(directory: directory);
  final coordinator = shortcuts ?? ShortcutCoordinator(directory: directory);
  addTearDown(appearanceStore.dispose);
  if (shortcuts == null) addTearDown(coordinator.dispose);
  await tester.runAsync(() async {
    await coordinator.load();
    await appearanceStore.load();
  });
  await tester.pumpWidget(
    VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(appearance),
      child: MaterialApp(
        theme: velaDesktopTheme(),
        home: VelaShellPage(
          controller: controller,
          startupArgs: const ['skip'],
          shortcutCoordinator: coordinator,
          appearanceStore: appearanceStore,
        ),
      ),
    ),
  );
  await tester.pump();
  return controller;
}

VelaPlayerController _controller({
  ControlCenterFakePlayerBackend? backend,
  ControlCenterFakeQualityEngine? engine,
}) {
  final provider = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend ?? ControlCenterFakePlayerBackend(),
    qualityEngine: engine ?? ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

Directory _tempDirectory() {
  final directory = Directory.systemTemp.createTempSync('vela-shell-wiring-');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory;
}

class _RecordingBackend extends ControlCenterFakePlayerBackend {
  final volumes = <double>[];
  bool rejectNext = false;
  final rates = <double>[];
  final seeks = <Duration>[];
  final muteWrites = <bool>[];
  final properties = <String>[];
  int playPauseToggles = 0;

  @override
  Future<void> togglePlayPause() async => playPauseToggles++;

  @override
  Future<void> setMuted(bool muted) async => muteWrites.add(muted);

  @override
  Future<void> setEngineProperty(String name, String value) async =>
      properties.add(name);

  @override
  Future<String?> getEngineProperty(String name) async =>
      name == 'volume' && volumes.isNotEmpty ? volumes.last.toString() : super.getEngineProperty(name);

  @override
  Future<void> setVolume(double volume) async {
    if (rejectNext) {
      rejectNext = false;
      throw StateError('write failed');
    }
    volumes.add(volume);
  }

  @override
  Future<void> setRate(double rate) async => rates.add(rate);

  @override
  Future<void> seek(Duration position, {bool exact = false}) async =>
      seeks.add(position);
}
