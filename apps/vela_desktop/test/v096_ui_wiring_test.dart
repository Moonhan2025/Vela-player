import 'dart:async';
import 'dart:convert';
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
import 'package:vela_desktop/src/danmaku/danmaku_block_rule_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart' show
    ControlCenterFakeMediaProvider, ControlCenterFakePlayerBackend,
    ControlCenterFakeQualityEngine, createControlCenterTestController,
    kTestRuntimeConfig, testEnhancementStatus;

void main() {
  test('controller reuses a preconfigured pipeline rule store without disk I/O', () async {
    final directory = _temporaryDirectory();
    final file = File('${directory.path}/rules.json')..writeAsStringSync('original');
    final store = DanmakuBlockRuleStore(file: file, persistToDisk: false);
    final pipeline = VelaDanmakuPipeline(blockRuleStore: store);
    final controller = createControlCenterTestController(danmakuPipeline: pipeline);
    addTearDown(controller.dispose);
    expect(pipeline.blockRuleStore, same(store));
    expect(controller.danmakuBlockRuleStore, same(store));
    await controller.initialize();
    await store.addRule(pattern: '屏蔽我');
    expect(store.current.rules.single.pattern, '屏蔽我');
    expect(file.readAsStringSync(), 'original');
    expect(directory.listSync(), hasLength(1));
  });

  for (final size in [const Size(900, 600), const Size(600, 520)]) {
    testWidgets('audio EQ expands without overflow at ${size.width}px', (tester) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final appearance = await _appearance(tester);
      await _setSize(tester, size);
      await _mountCenter(tester, controller, appearance: appearance);
      await _tapVisible(tester, _key('control-center-nav-audio'));
      final pane = _key('control-center-audio-pane');
      expect(pane, findsOneWidget);
      final night = _key('audio-night-normalize');
      Switch switchIn(Finder row) => tester.widget<Switch>(
        find.descendant(of: row, matching: find.byType(Switch)),
      );
      final initialAccent = switchIn(night).activeThumbColor;

      await tester.runAsync(() => appearance.setAccent(VelaAccentPalette.skyCyan));
      await tester.pumpAndSettle();
      final accent = Color(VelaAccentPalette.skyCyan.primaryArgb);
      expect(switchIn(night).activeThumbColor, accent);
      expect(accent, isNot(initialAccent));
      for (final preset in AudioEqPreset.values.where((preset) => preset != AudioEqPreset.custom)) {
        expect(find.widgetWithText(ChoiceChip, preset.displayLabel), findsOneWidget);
      }

      await _tapVisible(tester, _key('audio-expand-eq'));
      expect(_eqSliders(), findsNWidgets(10));
      final lastSlider = _key('audio-eq-band-9');
      await tester.ensureVisible(lastSlider);
      await tester.pumpAndSettle();
      final slider = tester.widget<Slider>(lastSlider);
      expect(slider.min, -12);
      expect(slider.max, 12);
      expect(Theme.of(tester.element(lastSlider)).colorScheme.primary, accent);
      final drag = await tester.startGesture(tester.getCenter(lastSlider));
      await drag.moveBy(const Offset(25, 0));
      await tester.pump();
      expect(controller.audioCoordinator.preferencesNotifier.value.eq.preset, AudioEqPreset.flat);
      await drag.up();
      await tester.pumpAndSettle();
      expect(controller.audioCoordinator.preferencesNotifier.value.eq.preset, AudioEqPreset.custom);
      await _tapVisible(tester, find.widgetWithText(ChoiceChip, AudioEqPreset.flat.displayLabel));
      expect(tester.widgetList<Slider>(_eqSliders()).map((slider) => slider.value), everyElement(0));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('risky output modes confirm independently and bitstream disables DSP', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final audio = controller.audioCoordinator;
    AudioPreferences prefs() => audio.preferencesNotifier.value;
    await _setSize(tester, const Size(600, 520));
    await _mountCenter(tester, controller, initialSection: ControlCenterSection.audio);

    for (final (key, read, warning) in [
      ('audio-wasapi-exclusive', () => prefs().wasapiExclusiveEnabled, '其他应用可能无声'),
      ('audio-spdif', () => prefs().spdifEnabled, '功放解码'),
    ]) {
      await _tapVisible(tester, _key(key));
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining(warning), findsOneWidget);
      expect(read(), isFalse);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(read(), isFalse);
      await _tapVisible(tester, _key(key));
      await tester.tap(find.text('确认开启'));
      await tester.pumpAndSettle();
      expect(read(), isTrue);
    }

    await _tapVisible(tester, _key('audio-expand-eq'));
    Switch switchIn(Finder row) => tester.widget<Switch>(
      find.descendant(of: row, matching: find.byType(Switch)),
    );
    expect(find.text('源码直通模式下已旁路软件音效'), findsOneWidget);
    expect(switchIn(_key('audio-night-normalize')).onChanged, isNull);
    expect(switchIn(_key('audio-eq-enabled')).onChanged, isNull);
    expect(tester.widgetList<Slider>(_eqSliders()).map((slider) => slider.onChanged), everyElement(isNull));
    expect(tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '原声')).onSelected, isNull);

    audio.onPlaybackRateChanged(1.5);
    await tester.pumpAndSettle();
    expect(find.text('当前非 1.0x 倍速，源码直通已临时退回 PCM'), findsOneWidget);
    expect(switchIn(_key('audio-night-normalize')).onChanged, isNull);
    audio.onPlaybackRateChanged(1);
    await tester.pumpAndSettle();
    expect(switchIn(_key('audio-night-normalize')).onChanged, isNull);

    await _tapVisible(tester, _key('audio-spdif'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(prefs().spdifEnabled, isFalse);
    await _tapVisible(tester, _key('audio-wasapi-exclusive'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(prefs().wasapiExclusiveEnabled, isFalse);
    expect(tester.takeException(), isNull);
  });


  testWidgets('audio pane reports shared fallback and remembers each device delay', (tester) async {
    final backend = _Backend()..rejectExclusive = true;
    final controller = _controller(backend, VelaDanmakuPipeline());
    addTearDown(controller.dispose);
    await controller.initialize();
    await _mountCenter(tester, controller, initialSection: ControlCenterSection.audio);

    final audio = controller.audioCoordinator;
    await _tapVisible(tester, find.widgetWithText(ChoiceChip, '+200 ms'));
    expect(audio.delaySecondsNotifier.value, 0.2);
    await _tapVisible(tester, _key('audio-output-device'));
    await _tapVisible(tester, find.text('测试耳机').last);
    expect(audio.preferencesNotifier.value.deviceName, 'test-headphones');
    expect(audio.delaySecondsNotifier.value, 0);
    await _tapVisible(tester, find.text('−10 ms'));
    expect(audio.delaySecondsNotifier.value, -0.01);
    await _tapVisible(tester, _key('audio-output-device'));
    await _tapVisible(tester, find.text(AudioDeviceInfo.autoDevice.description).last);
    expect(audio.delaySecondsNotifier.value, 0.2);

    await _tapVisible(tester, _key('audio-wasapi-exclusive'));
    await tester.tap(find.text('确认开启'));
    await tester.pumpAndSettle();
    expect(audio.exclusiveFallbackActiveNotifier.value, isTrue);
    expect(find.text('独占模式不可用，已自动退回共享模式。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('appearance choices persist and flow to EmptyStageHome', (tester) async {
    final directory = _temporaryDirectory();
    final appearance = await _appearance(tester, directory: directory);
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await _mountShell(tester, controller, appearance);
    HomeBackgroundTexture texture() =>
        tester.widget<EmptyStageHome>(find.byType(EmptyStageHome)).backgroundTexture;
    expect(texture(), HomeBackgroundTexture.precisionGrid);
    await _tapVisible(tester, _key('empty-open-control-center'));
    await _tapVisible(tester, _key('control-center-nav-appearance'));

    for (final mode in [HomeBackgroundTexture.pure, HomeBackgroundTexture.precisionGrid]) {
      final choice = find.widgetWithText(ChoiceChip, mode.displayLabel);
      await tester.ensureVisible(choice);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(choice);
        final reopened = AppearanceStore(directory: directory);
        try {
          await reopened.load();
          expect(reopened.preferences.backgroundTexture, mode);
        } finally {
          reopened.dispose();
        }
      });
      await tester.pumpAndSettle();
      expect(texture(), mode);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('block rules validate immediately and editing keeps B, Space and Escape local',
      (tester) async {
    final backend = _Backend();
    final store = DanmakuBlockRuleStore(persistToDisk: false);
    final pipeline = VelaDanmakuPipeline(blockRuleStore: store);
    final controller = _controller(backend, pipeline);
    addTearDown(controller.dispose);
    final appearance = await _appearance(tester);
    await _mountShell(tester, controller, appearance);
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    await _loadBursts(pipeline);
    expect(controller.burstPeaksNotifier.value, isNotEmpty);
    await _tapVisible(tester, _key('osd-settings'));
    await _tapVisible(tester, _key('control-center-nav-danmaku'));

    await _tapVisible(tester, _key('danmaku-spoiler-firewall'));
    expect(store.current.spoilerFirewallEnabled, isTrue);
    final field = _key('danmaku-block-pattern');
    await tester.ensureVisible(field);
    await _finishTransition(tester);
    await tester.enterText(field, '剧透词');
    await _tapVisible(tester, _key('danmaku-block-add'));
    expect(store.current.rules.single.pattern, '剧透词');
    await _tapVisible(tester, find.widgetWithText(FilterChip, '正则'));

    await tester.ensureVisible(field);
    await tester.enterText(field, '[unclosed');
    await _finishTransition(tester);
    final input = tester.widget<TextField>(field);
    expect(input.decoration!.errorText, isNotEmpty);
    expect(tester.widget<TextButton>(_key('danmaku-block-add')).onPressed, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    expect(store.current.rules, hasLength(1));
    expect(backend.seeks, isEmpty);
    expect(backend.playPauseToggles, 0);

    await tester.enterText(field, r'^广告\d+$');
    await _tapVisible(tester, _key('danmaku-block-add'));
    expect(store.current.rules.last.isRegex, isTrue);
    final rule = store.current.rules.last;
    await _tapVisible(tester, find.descendant(
      of: find.byKey(ValueKey(rule.id)), matching: find.byType(Switch),
    ));
    expect(store.current.rules.last.enabled, isFalse);
    await _tapVisible(tester, find.byTooltip('删除屏蔽规则').last);
    expect(store.current.rules.single.pattern, '剧透词');

    await tester.ensureVisible(field);
    await tester.tap(field);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    final editor = find.descendant(of: field, matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('block rule input focuses on a real pointer tap and accepts typed input',
      (tester) async {
    final backend = _Backend();
    final store = DanmakuBlockRuleStore(persistToDisk: false);
    final pipeline = VelaDanmakuPipeline(blockRuleStore: store);
    final controller = _controller(backend, pipeline);
    addTearDown(controller.dispose);
    await _mountShell(tester, controller, await _appearance(tester));
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    await _tapVisible(tester, _key('osd-settings'));
    await _tapVisible(tester, _key('control-center-nav-danmaku'));

    final field = _key('danmaku-block-pattern');
    final addButton = _key('danmaku-block-add');
    EditableText editable() => tester.widget<EditableText>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    TextField fieldWidget() => tester.widget<TextField>(field);

    await tester.ensureVisible(field);
    await _finishTransition(tester);
    expect(tester.widget<TextButton>(addButton).onPressed, isNull);

    // Hit-test tap (not enterText/showKeyboard) must hand focus and an IME
    // connection to the field.
    await tester.tap(field);
    await tester.pump();
    expect(editable().focusNode.hasFocus, isTrue);
    expect(tester.testTextInput.hasAnyClients, isTrue);

    // Type through the platform text-input channel, the real keystroke path.
    tester.testTextInput.enterText('名场面');
    await tester.pump();
    expect(fieldWidget().controller!.text, '名场面');
    expect(tester.widget<TextButton>(addButton).onPressed, isNotNull);

    // While the field owns the keyboard, playback hotkeys stay local.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(backend.seeks, isEmpty);
    expect(backend.playPauseToggles, 0);

    // Escape releases the field without closing the centre.
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(editable().focusNode.hasFocus, isFalse);
    expect(find.byType(ControlCenterOverlay), findsOneWidget);

    // Keyboard traversal can also reach the field from the overlay scope.
    var reachedByTab = false;
    for (var i = 0; i < 40 && !reachedByTab; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      reachedByTab = editable().focusNode.hasFocus;
    }
    expect(reachedByTab, isTrue);

    // Invalid regex is rejected inline without crashing; adding stays disabled.
    await _tapVisible(tester, find.widgetWithText(FilterChip, '正则'));
    await tester.tap(field);
    await tester.pump();
    tester.testTextInput.enterText('[unclosed');
    await tester.pump();
    expect(fieldWidget().decoration!.errorText, isNotEmpty);
    expect(tester.widget<TextButton>(addButton).onPressed, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('seekbar truncates hotwords and clears on exit, filters and media close', (tester) async {
    final backend = _Backend();
    final store = DanmakuBlockRuleStore(persistToDisk: false);
    final pipeline = _ExtraHotwordsPipeline(store);
    final controller = _controller(backend, pipeline);
    addTearDown(controller.dispose);
    var bubbledB = 0;
    await _mountShell(
      tester, controller, await _appearance(tester),
      onUnhandledKey: (_, event) {
        if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.keyB) {
          bubbledB++;
        }
        return KeyEventResult.ignored;
      },
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(backend.seeks, isEmpty);
    expect(bubbledB, 1);

    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    await _loadBursts(pipeline);
    await tester.pump();
    final hotwords = _key('osd-seekbar-hotwords');
    final rail = tester.getRect(_key('osd-seekbar'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: rail.centerLeft + Offset(rail.width * 0.15, 0));
    await tester.pump();
    expect(hotwords, findsNothing);
    final peak = controller.burstPeaksNotifier.value.first;
    final peakPoint = rail.centerLeft + Offset(rail.width * peak.peakTimestampMs / 100000, 0);
    await mouse.moveTo(peakPoint);
    await tester.pump();
    expect(find.descendant(of: hotwords, matching: find.byType(Text)), findsNWidgets(3));
    expect(find.text('第四条'), findsNothing);

    await mouse.moveTo(rail.centerRight - const Offset(1, 0));
    await tester.pump();
    expect(hotwords, findsNothing);
    await mouse.moveTo(peakPoint);
    await tester.pump();
    expect(hotwords, findsOneWidget);
    await mouse.down(peakPoint);
    await mouse.moveTo(rail.centerRight - const Offset(1, 0));
    await mouse.moveTo(rail.centerLeft + const Offset(1, 0));
    await mouse.up();
    await mouse.moveTo(const Offset(15, 150));
    await tester.pump();
    expect(hotwords, findsNothing);

    backend.seeks.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pump();
    expect(backend.seeks, [Duration(milliseconds: peak.peakTimestampMs)]);
    expect(bubbledB, 1);
    await store.addRule(pattern: '高能');
    expect(controller.burstPeaksNotifier.value, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.pump();
    expect(backend.seeks, hasLength(1));
    expect(controller.toastListenable.value?.title, '后方暂无更高能波峰');
    await store.removeRule(store.current.rules.single.id);
    expect(controller.burstPeaksNotifier.value, isNotEmpty);
    await pipeline.clear();
    expect(controller.burstPeaksNotifier.value, isEmpty);
    await _loadBursts(pipeline);
    expect(controller.burstPeaksNotifier.value, isNotEmpty);
    final stopGate = backend.stopGate = Completer<void>();
    final closing = controller.closeCurrentMedia();
    try {
      expect(controller.burstPeaksNotifier.value, isEmpty);
      await pipeline.updateFilter(pipeline.filterConfig);
      expect(controller.burstPeaksNotifier.value, isEmpty);
    } finally {
      stopGate.complete();
      await closing;
    }
    await tester.pump();
    expect(controller.burstPeaksNotifier.value, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(backend.seeks, hasLength(1));
    expect(tester.takeException(), isNull);
  });


  testWidgets('volume shortcuts and sleep timer keep the same bottom bar buttons', (tester) async {
    final backend = _Backend();
    final controller = _controller(backend, VelaDanmakuPipeline());
    addTearDown(controller.dispose);
    await _mountShell(tester, controller, await _appearance(tester));
    await controller.openMediaItem(_media, showToast: false);
    await tester.pump();
    final audio = controller.audioCoordinator;
    final bottom = find.ancestor(
      of: _key('osd-seekbar'),
      matching: find.byWidgetPredicate((widget) => widget.runtimeType.toString() == '_OsdBottomControls'),
    );
    final bottomButtons = find.descendant(
      of: bottom, matching: find.byType(VelaInteractiveIconButton),
    );
    final iconsBefore = tester.widgetList<VelaInteractiveIconButton>(bottomButtons)
        .map((button) => button.icon).toList();
    expect(iconsBefore, isNotEmpty);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(10, 150));
    await mouse.moveTo(tester.getCenter(find.byIcon(Icons.volume_up_rounded)));
    await _finishTransition(tester);
    final volumeSlider = _key('osd-volume-slider');
    expect(volumeSlider, findsOneWidget);
    for (final limit in [100, 150, 200]) {
      await audio.setVolumeMax(limit);
      await tester.pump();
      expect(tester.widget<Slider>(volumeSlider).max, limit.toDouble());
    }
    await controller.setVolume(138);
    await tester.pump();
    expect(tester.widget<Slider>(volumeSlider).value, 138);
    expect(_key('osd-volume-clipping'), findsOneWidget);

    final night = find.byTooltip('夜间均衡');
    await mouse.moveTo(tester.getCenter(night));
    await tester.tap(night, kind: PointerDeviceKind.mouse);
    await _finishTransition(tester);
    expect(audio.preferencesNotifier.value.nightNormalizeEnabled, isTrue);
    final device = find.byTooltip('输出设备');
    await mouse.moveTo(tester.getCenter(device));
    await tester.tap(device, kind: PointerDeviceKind.mouse);
    await _finishTransition(tester);
    final headphones = find.text('测试耳机');
    await mouse.moveTo(tester.getCenter(headphones));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(headphones, kind: PointerDeviceKind.mouse);
    await _finishTransition(tester);
    expect(audio.preferencesNotifier.value.deviceName, 'test-headphones');

    await _tapVisible(tester, find.text('1.0x'));
    for (final action in [SleepTimerAction.quitApp, SleepTimerAction.systemSleep, SleepTimerAction.off]) {
      final chip = _key('osd-sleep-${action.storageKey}');
      await _tapVisible(tester, chip);
      expect(tester.widget<ChoiceChip>(chip).selected, isTrue);
      expect(controller.sleepTimerNotifier.value, action);
    }
    expect(tester.widgetList<VelaInteractiveIconButton>(bottomButtons).map((button) => button.icon), iconsBefore);
    expect(tester.takeException(), isNull);
  });
}

Finder _key(String key) => find.byKey(ValueKey(key));

Finder _eqSliders() => find.byWidgetPredicate(
  (widget) => widget is Slider && '${widget.key}'.contains('audio-eq-band-'),
);

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pump();
  await tester.tap(finder);
  await _finishTransition(tester);
}

Future<void> _finishTransition(WidgetTester tester) async {
  await tester.pump();
  // Playback and the focused editor can schedule frames continuously.
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _setSize(WidgetTester tester, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

Directory _temporaryDirectory() {
  final directory = Directory.systemTemp.createTempSync('vela-v096-ui-');
  addTearDown(() => directory.deleteSync(recursive: true));
  return directory;
}

Future<AppearanceStore> _appearance(WidgetTester tester, {Directory? directory}) async {
  final store = AppearanceStore(directory: directory ?? _temporaryDirectory());
  addTearDown(store.dispose);
  await tester.runAsync(store.load);
  return store;
}

Future<void> _mountCenter(
  WidgetTester tester,
  VelaPlayerController controller, {
  AppearanceStore? appearance,
  ControlCenterSection initialSection = ControlCenterSection.playback,
}) async {
  final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
  addTearDown(status.dispose);
  await tester.pumpWidget(MaterialApp(
    theme: velaDesktopTheme(),
    home: Scaffold(body: ControlCenterOverlay(
      controller: controller,
      appearanceStore: appearance,
      initialSection: initialSection,
      enhancementStatus: status,
      onClose: () {},
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnhancementEnabled: (_) async {},
      onSelectEnhancementPreset: (_) async {},
      onRefreshPreflight: () async {},
    )),
  ));
}

Future<void> _mountShell(
  WidgetTester tester,
  VelaPlayerController controller,
  AppearanceStore appearance, {
  FocusOnKeyEventCallback? onUnhandledKey,
}) async {
  await _setSize(tester, const Size(1280, 720));
  final shortcuts = ShortcutCoordinator(directory: _temporaryDirectory());
  addTearDown(shortcuts.dispose);
  await tester.runAsync(shortcuts.load);
  await tester.pumpWidget(MaterialApp(
    theme: velaDesktopTheme(),
    home: Focus(
      onKeyEvent: onUnhandledKey,
      child: VelaShellPage(
        controller: controller,
        startupArgs: const ['skip'],
        shortcutCoordinator: shortcuts,
        appearanceStore: appearance,
      ),
    ),
  ));
  await tester.pump();
}

const _media = MediaItem(
  id: 'ui-wiring-episode',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Episode 01',
  locator: 'ui-wiring-episode.mkv',
);

VelaPlayerController _controller(_Backend backend, VelaDanmakuPipeline pipeline) {
  final provider = ControlCenterFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline,
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
}

Future<DanmakuLoadResult> _loadBursts(VelaDanmakuPipeline pipeline) =>
    pipeline.applyRemoteComments(
      episodeKey: _media.id,
      comments: [
        for (var i = 0; i < 4; i++)
          DanmakuComment(
            id: 'peak-$i',
            sourceId: 'remote',
            timestamp: Duration(milliseconds: 40000 + i * 25),
            text: '高能',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
      ],
      label: 'remote',
      serverUrl: '',
      serverLabel: '',
      sourceId: 'remote',
    );


class _Backend extends ControlCenterFakePlayerBackend {
  final _changes = StreamController<PlaybackState>.broadcast();
  final seeks = <Duration>[];
  int playPauseToggles = 0;
  bool rejectExclusive = false;
  Completer<void>? stopGate;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _changes.stream;

  void _publish(PlaybackState state) {
    _state = state;
    _changes.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async => _publish(_state.copyWith(
    status: PlaybackStatus.playing,
    currentUri: request.uri,
    duration: const Duration(seconds: 100),
    volume: 100,
  ));

  @override
  Future<void> setVolume(double volume) async => _publish(_state.copyWith(volume: volume));

  @override
  Future<void> togglePlayPause() async => playPauseToggles++;

  @override
  Future<void> stop() async => await stopGate?.future;

  @override
  Future<void> seek(Duration position, {bool exact = false}) async => seeks.add(position);

  @override
  Future<void> setEngineProperty(String name, String value) async {
    if (rejectExclusive && name == 'audio-exclusive' && value == 'yes') {
      throw StateError('test device rejected exclusive mode');
    }
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'audio-device-list') {
      return jsonEncode([{'name': 'test-headphones', 'description': '测试耳机'}]);
    }
    return super.getEngineProperty(name);
  }

  @override
  Future<void> dispose() async {
    await _changes.close();
    await super.dispose();
  }
}

class _ExtraHotwordsPipeline extends VelaDanmakuPipeline {
  _ExtraHotwordsPipeline(DanmakuBlockRuleStore store) : super(blockRuleStore: store);

  @override
  List<DanmakuBurstPeak> get currentBurstPeaks => [
    for (final peak in super.currentBurstPeaks)
      DanmakuBurstPeak(
        bucketIndex: peak.bucketIndex,
        startMs: peak.startMs,
        endMs: peak.endMs,
        peakTimestampMs: peak.peakTimestampMs,
        normalizedIntensity: peak.normalizedIntensity,
        hotwords: [...peak.hotwords, '第二条', '第三条', '第四条'],
      ),
  ];
}
