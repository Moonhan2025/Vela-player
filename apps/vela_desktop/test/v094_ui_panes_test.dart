// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/appearance_settings_pane.dart';
import 'package:vela_desktop/src/ui/control_center/shortcuts_settings_pane.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

void main() {
  for (final width in [600.0, 900.0]) {
    testWidgets('both panes fit at ${width.toInt()} px', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final shortcuts = _ShortcutsHarness();
      await tester.pumpWidget(_host(shortcuts.pane()));
      for (final category in ShortcutCategory.values) {
        expect(find.text(category.displayLabel), findsOneWidget);
      }
      for (final action in ShortcutAction.values) {
        expect(shortcuts.slot(action), findsOneWidget);
        expect(shortcuts.slot(action, secondary: true), findsOneWidget);
      }
      expect(find.byType(EditableText), findsNothing);
      await tester.ensureVisible(shortcuts.slot(ShortcutAction.openDiagnostics));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final prefs = ValueNotifier(AppearancePreferences.defaults);
      addTearDown(prefs.dispose);
      await tester.pumpWidget(_host(AppearanceSettingsPane(
        preferencesListenable: prefs,
        onAccentChanged: (value) => prefs.value = prefs.value.copyWith(accent: value),
        onOledPureBlackChanged: (value) =>
            prefs.value = prefs.value.copyWith(oledPureBlack: value),
        onBackgroundTextureChanged: (value) =>
            prefs.value = prefs.value.copyWith(backgroundTexture: value),
        onReduceMotionChanged: (value) =>
            prefs.value = prefs.value.copyWith(reduceMotion: value),
      )));
      for (final palette in VelaAccentPalette.values) {
        expect(find.byTooltip(palette.displayLabel), findsNothing);
        expect(find.bySemanticsLabel(palette.displayLabel), findsOneWidget);
      }
      final cyan = find.bySemanticsLabel(VelaAccentPalette.skyCyan.displayLabel);
      await tester.tap(cyan);
      await tester.pumpAndSettle();
      expect(prefs.value.accent, VelaAccentPalette.skyCyan);
      expect(find.descendant(of: cyan, matching: find.byIcon(Icons.check)),
          findsOneWidget);
      final switches = find.byType(Switch);
      expect(switches, findsOneWidget);
      expect(find.text('减弱动画（Reduce Motion）'), findsNothing);
      await tester.tap(switches.first);
      await tester.pumpAndSettle();
      expect(prefs.value.oledPureBlack, isTrue);
      expect(find.textContaining('系统标题栏'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('appearance tokens fall back and react to scope updates', (tester) async {
    late VelaVisualTokens actual;
    final probe = Builder(builder: (context) {
      actual = VelaAppearanceScope.of(context);
      return const SizedBox.shrink();
    });
    const normal = Duration(milliseconds: 200);
    await tester.pumpWidget(_host(probe));
    expect(actual.accentColor, const Color(0xFFFB7299));
    expect(actual.accentSoftColor, const Color(0xFFFF9DB8));
    expect(actual.stageMaskColor, const Color(0xFF0D0D0D));
    expect(actual.surfaceColor, const Color(0xFF14161D));
    expect(actual.insetSurfaceColor, const Color(0xFF0F1117));
    expect(actual.hairlineBorderColor, const Color(0x1FFFFFFF));
    expect(actual.effectiveDuration(normal), normal);

    final tokens = ValueNotifier(actual);
    addTearDown(tokens.dispose);
    await tester.pumpWidget(_host(ValueListenableBuilder(
      valueListenable: tokens,
      builder: (context, value, child) =>
          VelaAppearanceScope(tokens: value, child: child!),
      child: probe,
    )));
    tokens.value = VelaVisualTokens.fromPreferences(const AppearancePreferences(
      accent: VelaAccentPalette.skyCyan,
      oledPureBlack: true,
      reduceMotion: true,
    ));
    await tester.pump();
    expect(actual.accentColor, const Color(0xFF00AEEC));
    expect(actual.stageMaskColor, const Color(0xFF000000));
    expect(actual.effectiveDuration(normal), Duration.zero);
  });

  testWidgets('Escape cancels recording and releases it to parent on next press',
      (tester) async {
    final shortcuts = _ShortcutsHarness();
    var parentEscapes = 0;
    await tester.pumpWidget(_host(Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent && event.physicalKey == PhysicalKeyboardKey.escape) {
          parentEscapes++;
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: shortcuts.pane(),
    )));
    await shortcuts.tapSlot(tester, ShortcutAction.togglePlayPause);
    expect(shortcuts.recording, [true]);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(shortcuts.recording, [true, false]);
    expect(shortcuts.rebinds, isEmpty);
    expect(find.text('清除绑定'), findsNothing);
    expect(parentEscapes, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(parentEscapes, 1);
  });

  testWidgets('retargets recording, ignores modifiers alone and binds physical HID',
      (tester) async {
    final shortcuts = _ShortcutsHarness();
    await tester.pumpWidget(_host(shortcuts.pane()));
    await shortcuts.tapSlot(tester, ShortcutAction.togglePlayPause);
    await shortcuts.tapSlot(tester, ShortcutAction.seekBackward, secondary: true);
    expect(shortcuts.recording, [true]);
    expect(find.text('清除绑定'), findsOneWidget);

    for (final modifier in [
      LogicalKeyboardKey.controlRight,
      LogicalKeyboardKey.altLeft,
      LogicalKeyboardKey.shiftRight,
      LogicalKeyboardKey.metaLeft,
    ]) {
      await tester.sendKeyEvent(modifier);
      expect(shortcuts.rebinds, isEmpty);
    }
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(
      LogicalKeyboardKey.keyQ,
      physicalKey: PhysicalKeyboardKey.keyD,
    );
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();

    expect(shortcuts.rebinds, [(
      ShortcutAction.seekBackward,
      true,
      ShortcutChord(
        usbHidUsage: PhysicalKeyboardKey.keyD.usbHidUsage,
        ctrl: true,
        shift: true,
      ),
    )]);
    expect(shortcuts.config.value.bindingFor(ShortcutAction.togglePlayPause),
        ShortcutConfig.defaults.bindingFor(ShortcutAction.togglePlayPause));
    expect(shortcuts.toasts.single, contains(ShortcutAction.openDiagnostics.displayLabel));
    expect(shortcuts.recording, [true, false]);
  });

  testWidgets('clears a slot and restores defaults through callbacks', (tester) async {
    final shortcuts = _ShortcutsHarness();
    const action = ShortcutAction.togglePlayPause;
    await tester.pumpWidget(_host(shortcuts.pane()));
    await shortcuts.tapSlot(tester, action);
    await tester.tap(find.text('清除绑定'));
    await tester.pumpAndSettle();
    expect(shortcuts.rebinds, [(action, false, null)]);
    expect(shortcuts.config.value.bindingFor(action).primary, isNull);
    expect(shortcuts.recording, [true, false]);
    await shortcuts.tapSlot(tester, action, secondary: true);
    await tester.tap(find.byTooltip('${action.displayLabel} · 恢复默认'));
    await tester.pumpAndSettle();
    expect(shortcuts.config.value.bindingFor(action), ShortcutConfig.defaults.bindingFor(action));
    expect(shortcuts.recording, [true, false, true, false]);
    await shortcuts.tapSlot(tester, action, secondary: true);
    await tester.ensureVisible(find.text('全部恢复默认'));
    await tester.tap(find.text('全部恢复默认'));
    expect(shortcuts.resetAllCount, 1);
    expect(shortcuts.recording, [true, false, true, false, true, false]);
  });

  testWidgets('shows stored hold-boost rate and dispatches the three preferences',
      (tester) async {
    final shortcuts = _ShortcutsHarness();
    await tester.pumpWidget(_host(shortcuts.pane(holdBoostRate: 1.25)));
    expect(find.text('1.25x'), findsOneWidget);

    Future<void> choose<T>(String option) async {
      final dropdown = find.byWidgetPredicate((widget) => widget is ControlCenterDropdown<T>);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(option).last);
      await tester.pumpAndSettle();
    }

    await choose<double>('2.5x');
    await choose<MouseWheelAction>(MouseWheelAction.seek.displayLabel);
    await choose<MouseDoubleClickAction>(MouseDoubleClickAction.togglePlayPause.displayLabel);
    expect(shortcuts.changedRate, 2.5);
    expect(shortcuts.config.value.mouseWheelAction, MouseWheelAction.seek);
    expect(shortcuts.config.value.mouseDoubleClickAction, MouseDoubleClickAction.togglePlayPause);
  });

  testWidgets('removing the recording pane releases the outer recording state',
      (tester) async {
    final shortcuts = _ShortcutsHarness();
    await tester.pumpWidget(_host(shortcuts.pane()));
    await shortcuts.tapSlot(tester, ShortcutAction.togglePlayPause);
    await tester.pumpWidget(_host(const SizedBox.shrink()));
    await tester.pump();
    expect(shortcuts.recording, [true, false]);
    expect(shortcuts.rebinds, isEmpty);
  });

  testWidgets('bottom-fixed lane honors live margin and legacy avoidance',
      (tester) async {
    final showOverlay = await _mountBottomComment(tester, height: 600);
    final pipeline = showOverlay.pipeline;
    final debug = showOverlay.debug;

    expect(debug.firstActiveItemY, closeTo(554.1, 0.01));
    await showOverlay.pump(avoidSubtitles: true);
    expect(debug.firstActiveItemY, closeTo(464.1, 0.01));
    await pipeline.updateFilter(pipeline.filterConfig.copyWith(bottomSafeMarginPx: 50));
    await tester.pump();
    expect(debug.firstActiveItemY, closeTo(464.1, 0.01));

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(bottomSafeMarginPx: 140));
    await tester.pump();
    expect(debug.firstActiveItemY, closeTo(414.1, 0.01));
    await showOverlay.pump();
    expect(debug.firstActiveItemY, closeTo(414.1, 0.01));

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(bottomSafeMarginPx: 0));
    await tester.pump();
    expect(debug.firstActiveItemY, closeTo(554.1, 0.01));
  });

  testWidgets('bottom-fixed item is dropped when the safe margin fills the canvas',
      (tester) async {
    final showOverlay = await _mountBottomComment(tester, height: 200);
    expect(showOverlay.debug.firstActiveItemY, closeTo(154.1, 0.01));
    final pipeline = showOverlay.pipeline;

    await pipeline.updateFilter(pipeline.filterConfig.copyWith(bottomSafeMarginPx: 240));
    await tester.pump();

    expect(showOverlay.debug.firstActiveItemY, isNull);
    expect(tester.takeException(), isNull);
  });
}

Widget _host(Widget child) => MaterialApp(
  theme: ThemeData.dark(),
  home: Scaffold(body: child),
);

class _ShortcutsHarness {
  _ShortcutsHarness() {
    addTearDown(config.dispose);
  }

  final config = ValueNotifier(ShortcutConfig.defaults);
  final recording = <bool>[];
  final rebinds = <(ShortcutAction, bool, ShortcutChord?)>[];
  final toasts = <String>[];
  int resetAllCount = 0;
  double? changedRate;

  Finder slot(ShortcutAction action, {bool secondary = false}) =>
      find.byKey(ValueKey((action, secondary)));

  Future<void> tapSlot(
    WidgetTester tester,
    ShortcutAction action, {
    bool secondary = false,
  }) async {
    await tester.tap(slot(action, secondary: secondary));
    await tester.pumpAndSettle();
  }

  Widget pane({double holdBoostRate = 2}) => ShortcutsSettingsPane(
    configListenable: config,
    holdBoostRate: holdBoostRate,
    onRebind: (action, secondary, chord) {
      rebinds.add((action, secondary, chord));
      final result = config.value.rebind(
        action: action,
        isSecondary: secondary,
        chord: chord,
      );
      config.value = result.config;
      return result;
    },
    onResetAction: (action) => config.value = config.value.resetAction(action),
    onResetAll: () {
      resetAllCount++;
      config.value = config.value.resetAll();
    },
    onHoldBoostRateChanged: (value) => changedRate = value,
    onMouseWheelActionChanged: (value) =>
        config.value = config.value.copyWith(mouseWheelAction: value),
    onMouseDoubleClickActionChanged: (value) =>
        config.value = config.value.copyWith(mouseDoubleClickAction: value),
    onRecordingStateChanged: recording.add,
    onToast: toasts.add,
  );
}

Future<({
  VelaDanmakuPipeline pipeline,
  DanmakuCanvasOverlayDebugHandle debug,
  Future<void> Function({bool avoidSubtitles}) pump,
})> _mountBottomComment(WidgetTester tester, {required double height}) async {
  final pipeline = VelaDanmakuPipeline();
  final position = ValueNotifier(const Duration(seconds: 2));
  addTearDown(pipeline.dispose);
  addTearDown(position.dispose);
  await pipeline.applyRemoteComments(
    episodeKey: 'episode',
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

  Future<void> pump({bool avoidSubtitles = false}) => tester.pumpWidget(
    MaterialApp(
      home: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 600,
          height: height,
          child: DanmakuCanvasOverlay(
            repaintListenable: position,
            pipeline: pipeline,
            positionProvider: () => position.value,
            visible: true,
            opacity: 1,
            displayAreaFraction: 0.55,
            scaleWithScreen: false,
            avoidSubtitles: avoidSubtitles,
          ),
        ),
      ),
    ),
  );

  await pump();
  final debug = tester.state(find.byType(DanmakuCanvasOverlay))
      as DanmakuCanvasOverlayDebugHandle;
  return (pipeline: pipeline, debug: debug, pump: pump);
}
