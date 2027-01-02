import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_star_orbit_empty_state.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

const _ctrlJ = ShortcutChord(usbHidUsage: 0x0007000d, ctrl: true);
const _shiftF8 = ShortcutChord(usbHidUsage: 0x00070041, shift: true);
const _topLabel = '搜索番剧、片源或命令';
const _emptyLabel = '搜索番剧、观看记录、片源或设置';

Future<(ShortcutCoordinator, VelaPlayerController)> _mount(
  WidgetTester t, {
  bool playing = false,
}) async {
  final dir = Directory.systemTemp.createTempSync('vela-keys-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final controller = emptyShellFixture(dir).controller;
  final shortcuts = ShortcutCoordinator(directory: dir);
  final appearance = AppearanceStore(directory: dir);
  addTearDown(controller.dispose);
  addTearDown(shortcuts.dispose);
  addTearDown(appearance.dispose);
  await t.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.runAsync(() async {
    await appearance.load();
    await appearance.setNavLayout(WorkspaceNavLayout.topBar);
    await shortcuts.load();
    if (playing) {
      await controller.initialize();
      final file = File(p.join(dir.path, 'Example - 01.mkv'))
        ..writeAsStringSync('fake');
      await controller.openMediaItem(
        MediaItem(
          id: file.path,
          providerId: 'local',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Example',
          locator: file.path,
        ),
        showToast: false,
      );
    }
  });
  await t.pumpWidget(
    VelaDesktopApp(
      controller: controller,
      startupArgs: const ['skip'],
      appearanceStore: appearance,
      shortcutCoordinator: shortcuts,
      disposeController: false,
    ),
  );
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
  return (shortcuts, controller);
}

Future<void> _bind(
  WidgetTester t,
  ShortcutCoordinator config,
  ShortcutChord? key, {
  bool secondary = false,
}) async {
  final edit = await t.runAsync(
    () => config.rebind(
      action: ShortcutAction.openCommandPalette,
      isSecondary: secondary,
      chord: key,
    ),
  );
  expect(edit?.accepted, isTrue);
  await t.pump();
}

Future<void> _press(
  WidgetTester t,
  LogicalKeyboardKey key, {
  LogicalKeyboardKey modifier = LogicalKeyboardKey.controlLeft,
  bool repeat = false,
}) async {
  await t.sendKeyDownEvent(modifier);
  await t.sendKeyDownEvent(key);
  if (repeat) await t.sendKeyRepeatEvent(key);
  await t.sendKeyUpEvent(key);
  await t.sendKeyUpEvent(modifier);
  await t.pump();
  await t.pump();
}

void main() {
  final trigger = find.byKey(
    const ValueKey('workspace-top-bar-search-trigger'),
  );
  final orbit = find.byType(WorkspaceStarOrbitEmptyState);
  final page = find.byType(WorkspaceSearchPage);
  final palette = find.byType(CommandPaletteOverlay);
  final field = find.descendant(of: palette, matching: find.byType(TextField));
  Finder under(Finder host, String label) =>
      find.descendant(of: host, matching: find.text(label));

  for (final side in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlRight]) {
    testWidgets('default ${side.keyLabel}+K opens one playback palette and bare K stays separate', (t) async {
      final (config, player) = await _mount(t, playing: true);
      final generation = player.qaPlaybackGeneration;
      final locator = player.currentItem!.locator;
      final actions = <ShortcutAction?>[];
      final modifiers = <Set<LogicalKeyboardKey>>[];
      final keyboard = HardwareKeyboard.instance;
      bool record(KeyEvent event) {
        if (event is KeyDownEvent && event.physicalKey == PhysicalKeyboardKey.keyK) {
          modifiers.add(keyboard.logicalKeysPressed.toSet());
          actions.add(config.resolveKeyEvent(event));
        }
        return false;
      }

      keyboard.addHandler(record);
      addTearDown(() => keyboard.removeHandler(record));
      await _press(t, LogicalKeyboardKey.keyK, modifier: side);
      expect(palette, findsOneWidget);
      expect(page, findsNothing);
      final state = t.state(palette);
      await _press(t, LogicalKeyboardKey.keyK, modifier: side, repeat: true);
      expect(t.state(palette), same(state));
      expect(t.widget<TextField>(field).focusNode!.hasFocus, isTrue);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      await t.pump();
      expect(palette, findsNothing);
      expect(player.qaPlaybackGeneration, generation);
      expect(player.currentItem!.locator, locator);
      expect(keyboard.isControlPressed, isFalse);
      await t.sendKeyEvent(LogicalKeyboardKey.keyK);
      await t.pump();
      expect(palette, findsNothing);
      expect(modifiers, [
        {side, LogicalKeyboardKey.keyK},
        {side, LogicalKeyboardKey.keyK},
        {LogicalKeyboardKey.keyK},
      ]);
      expect(actions, [
        ShortcutAction.openCommandPalette,
        ShortcutAction.openCommandPalette,
        null,
      ]);
      expect(player.qaPlaybackGeneration, generation);
      expect(player.currentItem!.locator, locator);
    });
  }

  testWidgets('top-bar key, assistive hint and pointer follow both slots', (
    t,
  ) async {
    final (config, _) = await _mount(t);
    String hint() => t.getSemantics(find.bySemanticsLabel(_topLabel)).hint;
    expect(under(trigger, 'Ctrl+K'), findsOneWidget);
    expect(hint(), 'Ctrl+K');
    await _bind(t, config, _ctrlJ);
    await _bind(t, config, _shiftF8, secondary: true);
    expect(under(trigger, 'Ctrl+K'), findsNothing);
    expect(under(trigger, 'Ctrl+J'), findsOneWidget);
    expect(hint(), 'Ctrl+J 或 Shift+F8');
    await _bind(t, config, null);
    expect(under(trigger, 'Shift+F8'), findsOneWidget);
    expect(hint(), 'Shift+F8');
    await _bind(t, config, null, secondary: true);
    expect(under(trigger, 'Shift+F8'), findsNothing);
    expect(hint(), isEmpty);
    await t.tap(trigger);
    await t.pump();
    await t.pump();
    expect(page, findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(page, findsNothing);
  });

  testWidgets(
    'empty workspace exposes a real current key and still works unbound',
    (t) async {
      final (config, _) = await _mount(t);
      expect(orbit, findsOneWidget);
      final button = find.ancestor(
        of: under(orbit, _emptyLabel),
        matching: find.byType(TextButton),
      );
      expect(under(orbit, 'Ctrl+K'), findsOneWidget);
      await _bind(t, config, _ctrlJ);
      expect(under(orbit, 'Ctrl+K'), findsNothing);
      expect(under(orbit, 'Ctrl+J'), findsOneWidget);
      expect(under(orbit, '默认快捷键'), findsNothing);
      expect(t.getSemantics(button).hint, 'Ctrl+J');
      await _bind(t, config, null);
      expect(under(orbit, 'Ctrl+J'), findsNothing);
      expect(t.getSemantics(button).hint, isEmpty);
      await _press(t, LogicalKeyboardKey.keyK);
      expect(page, findsNothing);
      await t.tap(under(orbit, _emptyLabel));
      await t.pump();
      await t.pump();
      expect(page, findsOneWidget);
      expect(field, findsOneWidget);
    },
  );

  testWidgets(
    'search list rejects old binding and restores only the current editor',
    (t) async {
      final (config, _) = await _mount(t);
      await _bind(t, config, _ctrlJ);
      await _press(t, LogicalKeyboardKey.keyJ);
      expect(page, findsOneWidget);
      final original = t.state(page);
      await t.enterText(field, 'Emby');
      await t.pump();
      final editor = t.widget<TextField>(field);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pump();
      expect(editor.focusNode!.hasFocus, isFalse);
      await _press(t, LogicalKeyboardKey.keyK);
      expect(editor.focusNode!.hasFocus, isFalse);
      await _press(t, LogicalKeyboardKey.keyJ, repeat: true);
      expect(editor.focusNode!.hasFocus, isTrue);
      expect(editor.controller!.text, 'Emby');
      await _bind(t, config, _shiftF8, secondary: true);
      await _bind(t, config, null);
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pump();
      expect(editor.focusNode!.hasFocus, isFalse);
      await _press(t, LogicalKeyboardKey.keyJ);
      expect(editor.focusNode!.hasFocus, isFalse);
      await _press(
        t,
        LogicalKeyboardKey.f8,
        modifier: LogicalKeyboardKey.shiftLeft,
      );
      expect(editor.focusNode!.hasFocus, isTrue);
      expect(t.state(page), same(original));
      expect(editor.controller!.text, 'Emby');
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pump();
      await t.pump();
      expect(page, findsNothing);
    },
  );

  testWidgets('playback palette owns rebound keys without toggle or dispatch', (
    t,
  ) async {
    final (config, player) = await _mount(t, playing: true);
    final generation = player.qaPlaybackGeneration;
    final locator = player.currentItem!.locator;
    expect(player.mediaVisible, isTrue);
    await _bind(t, config, _ctrlJ);
    await _press(t, LogicalKeyboardKey.keyJ);
    expect(palette, findsOneWidget);
    expect(page, findsNothing);
    final original = t.state(palette);
    await t.enterText(field, '保留');
    await t.pump();
    await _press(t, LogicalKeyboardKey.keyJ, repeat: true);
    expect(palette, findsOneWidget);
    expect(t.state(palette), same(original));
    expect(t.widget<TextField>(field).controller!.text, '保留');
    await _bind(t, config, _shiftF8, secondary: true);
    await _press(
      t,
      LogicalKeyboardKey.f8,
      modifier: LogicalKeyboardKey.shiftLeft,
    );
    expect(palette, findsOneWidget);
    await t.showKeyboard(field);
    const composing = TextEditingValue(
      text: 'pin',
      selection: TextSelection.collapsed(offset: 3),
      composing: TextRange(start: 0, end: 3),
    );
    t.testTextInput.updateEditingValue(composing);
    await t.pump();
    await _press(t, LogicalKeyboardKey.keyJ);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(t.widget<TextField>(field).controller!.value, composing);
    await t.enterText(field, '拼');
    await t.pump();
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pump();
    expect(palette, findsNothing);
    expect(player.qaPlaybackGeneration, generation);
    expect(player.currentItem!.locator, locator);
    expect(player.mediaVisible, isTrue);
  });
}
