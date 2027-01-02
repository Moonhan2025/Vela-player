import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;
import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

const _ctrlF7 = ShortcutChord(usbHidUsage: 0x00070040, ctrl: true);

Future<void> _sendCombo(
  WidgetTester tester,
  List<LogicalKeyboardKey> modifiers,
  LogicalKeyboardKey key, {
  bool repeat = false,
}) async {
  for (final mod in modifiers) {
    await tester.sendKeyDownEvent(mod);
  }
  if (repeat) {
    await simulateKeyRepeatEvent(key);
  } else {
    await tester.sendKeyDownEvent(key);
    await tester.sendKeyUpEvent(key);
  }
  for (final mod in modifiers.reversed) {
    await tester.sendKeyUpEvent(mod);
  }
  await tester.pump(const Duration(milliseconds: 120));
}

Future<void> _pressCtrlShiftD(WidgetTester tester, {bool repeat = false}) =>
    _sendCombo(
      tester,
      const [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft],
      LogicalKeyboardKey.keyD,
      repeat: repeat,
    );

Future<void> _pressCtrlShiftAltD(WidgetTester tester) => _sendCombo(
  tester,
  const [
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.altLeft,
  ],
  LogicalKeyboardKey.keyD,
);

Future<void> _pressCtrlF7(WidgetTester tester, {bool repeat = false}) =>
    _sendCombo(
      tester,
      const [LogicalKeyboardKey.controlLeft],
      LogicalKeyboardKey.f7,
      repeat: repeat,
    );

Future<void> _pressCtrlAltF7(WidgetTester tester) => _sendCombo(
  tester,
  const [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.altLeft],
  LogicalKeyboardKey.f7,
);

Finder _diagnosticsPane() =>
    find.byKey(const ValueKey<String>('control-center-diagnostics-pane'));

Widget _standaloneOverlay({
  required VelaPlayerController controller,
  required ValueNotifier<EnhancementStatus> status,
  required VoidCallback onClose,
  ShortcutCoordinator? shortcutCoordinator,
  ControlCenterSection initialSection = ControlCenterSection.updatesAndDiagnostics,
}) => MaterialApp(
  home: Scaffold(
    body: ControlCenterOverlay(
      controller: controller,
      enhancementStatus: status,
      shortcutCoordinator: shortcutCoordinator,
      initialSection: initialSection,
      onClose: onClose,
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnhancementEnabled: (_) async {},
      onSelectEnhancementPreset: (_) async {},
      onRefreshPreflight: () async {},
    ),
  ),
);

Future<(Directory, ShortcutCoordinator, AppearanceStore, VelaPlayerController)>
_mountShell(
  WidgetTester tester, {
  Directory? existingDir,
}) async {
  final dir = existingDir ?? Directory.systemTemp.createTempSync('vela-diag-key-');
  if (existingDir == null) {
    addTearDown(() => dir.deleteSync(recursive: true));
  }
  final controller = emptyShellFixture(dir).controller;
  final shortcuts = ShortcutCoordinator(directory: dir);
  final appearance = AppearanceStore(directory: dir);
  addTearDown(controller.dispose);
  addTearDown(shortcuts.dispose);
  addTearDown(appearance.dispose);
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.runAsync(() async {
    await appearance.load();
    await shortcuts.load();
  });
  await tester.pumpWidget(
    VelaDesktopApp(
      controller: controller,
      startupArgs: const ['skip'],
      appearanceStore: appearance,
      shortcutCoordinator: shortcuts,
      disposeController: false,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  return (dir, shortcuts, appearance, controller);
}

void main() {
  group('Diagnostics shortcut rebind (standalone ControlCenterOverlay)', () {
    testWidgets(
      'without coordinator uses exact default chord and rejects extra Alt modifier',
      (WidgetTester tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        addTearDown(status.dispose);
        var closed = 0;

        await tester.pumpWidget(
          _standaloneOverlay(
            controller: controller,
            status: status,
            onClose: () => closed++,
          ),
        );
        await tester.pump();

        // Extra Alt modifier must not match default Ctrl+Shift+D.
        await _pressCtrlShiftAltD(tester);
        expect(closed, 0);

        // Held key repeat must not close.
        await _pressCtrlShiftD(tester, repeat: true);
        expect(closed, 0);

        // Exact Ctrl+Shift+D closes once.
        await _pressCtrlShiftD(tester);
        expect(closed, 1);
      },
    );

    testWidgets(
      'with coordinator rebound to Ctrl+F7 closes on Ctrl+F7 and ignores old Ctrl+Shift+D',
      (WidgetTester tester) async {
        final dir = Directory.systemTemp.createTempSync('vela-diag-standalone-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final shortcuts = ShortcutCoordinator(directory: dir);
        addTearDown(shortcuts.dispose);
        await tester.runAsync(() async {
          await shortcuts.load();
          final res = await shortcuts.rebind(
            action: ShortcutAction.openDiagnostics,
            isSecondary: false,
            chord: _ctrlF7,
          );
          expect(res.accepted, isTrue);
        });

        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        addTearDown(status.dispose);
        var closed = 0;

        await tester.pumpWidget(
          _standaloneOverlay(
            controller: controller,
            status: status,
            shortcutCoordinator: shortcuts,
            onClose: () => closed++,
          ),
        );
        await tester.pump();

        // Old binding must be ignored.
        await _pressCtrlShiftD(tester);
        expect(closed, 0);

        // Rebound key with extra Alt must be ignored.
        await _pressCtrlAltF7(tester);
        expect(closed, 0);

        // Repeat of rebound key must be ignored.
        await _pressCtrlF7(tester, repeat: true);
        expect(closed, 0);

        // Exact rebound Ctrl+F7 closes once.
        await _pressCtrlF7(tester);
        expect(closed, 1);
      },
    );

    testWidgets(
      'recording mode does not close on old or new diagnostics shortcut; Esc cancels recording first',
      (WidgetTester tester) async {
        final dir = Directory.systemTemp.createTempSync('vela-diag-rec-');
        addTearDown(() => dir.deleteSync(recursive: true));
        final shortcuts = ShortcutCoordinator(directory: dir);
        addTearDown(shortcuts.dispose);
        await tester.runAsync(() => shortcuts.load());

        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        addTearDown(status.dispose);
        var closed = 0;

        await tester.pumpWidget(
          _standaloneOverlay(
            controller: controller,
            status: status,
            shortcutCoordinator: shortcuts,
            initialSection: ControlCenterSection.shortcuts,
            onClose: () => closed++,
          ),
        );
        await tester.pump();

        final slotButton = find.byKey(
          const ValueKey((ShortcutAction.openDiagnostics, false)),
        );
        await tester.ensureVisible(slotButton);
        await tester.tap(slotButton);
        await tester.pump();
        expect(find.textContaining('请按键（Esc 取消）'), findsOneWidget);

        // Rebinding via recording to Ctrl+F7 must not close the overlay.
        await _pressCtrlF7(tester);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
        expect(closed, 0);
        final recorded =
            shortcuts.config.bindingFor(ShortcutAction.openDiagnostics).primary;
        expect(recorded, _ctrlF7, reason: 'recorded=${recorded?.displayLabel}');

        // Start recording again, press Esc -> cancels recording instead of closing.
        await tester.ensureVisible(slotButton);
        await tester.tap(slotButton);
        await tester.pump();
        expect(find.textContaining('请按键（Esc 取消）'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 0);
        expect(find.textContaining('请按键（Esc 取消）'), findsNothing);

        // Second Esc now closes the overlay.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 1);
      },
    );

    testWidgets(
      'search box focus and Chinese IME composing keep overlay open on bound shortcut and Esc',
      (WidgetTester tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        final status = ValueNotifier<EnhancementStatus>(testEnhancementStatus());
        addTearDown(status.dispose);
        var closed = 0;

        await tester.pumpWidget(
          _standaloneOverlay(
            controller: controller,
            status: status,
            onClose: () => closed++,
          ),
        );
        await tester.pump();

        // Open and focus the ControlCenter search box.
        await tester.tap(find.byIcon(Icons.search));
        await tester.pump();
        final searchField = find.byKey(const ValueKey('control-center-search'));
        expect(searchField, findsOneWidget);
        await tester.tap(searchField);
        await tester.pump();
        await tester.enterText(searchField, 'zhenduan');
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorStateOfType<EditableTextState>(),
          isNotNull,
        );

        // Bound shortcut while typing must not close overlay.
        await _pressCtrlShiftD(tester);
        expect(closed, 0);

        // Simulate active Chinese IME composing range.
        final editable = tester.state<EditableTextState>(
          find.descendant(of: searchField, matching: find.byType(EditableText)),
        );
        editable.widget.controller.value = const TextEditingValue(
          text: 'zhenduan',
          selection: TextSelection.collapsed(offset: 8),
          composing: TextRange(start: 0, end: 8),
        );
        await tester.pump();

        await _pressCtrlShiftD(tester);
        expect(closed, 0);

        // Esc during composing must yield to IME without closing overlay.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 0);

        // Clear composing, search text stays focused; first Esc collapses/unfocuses.
        editable.widget.controller.value = const TextEditingValue(
          text: '诊断',
          selection: TextSelection.collapsed(offset: 2),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(closed, 0);
      },
    );
  });

  group('Diagnostics shortcut rebind (VelaDesktopApp shell integration)', () {
    testWidgets(
      'rebound Ctrl+F7 toggles single-shot without double toggle, ignores old Ctrl+Shift+D and Ctrl+Shift+Alt+D, and persists across restart',
      (WidgetTester tester) async {
        final (dir, shortcuts, _, _) = await _mountShell(tester);

        // Default Ctrl+Shift+D opens and closes once (no double toggle).
        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(_diagnosticsPane(), findsOneWidget);
        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsNothing);

        // Ctrl+Shift+Alt+D must not open.
        await _pressCtrlShiftAltD(tester);
        expect(find.byType(ControlCenterOverlay), findsNothing);

        // Rebind openDiagnostics -> Ctrl+F7.
        final rebindResult = await tester.runAsync(
          () => shortcuts.rebind(
            action: ShortcutAction.openDiagnostics,
            isSecondary: false,
            chord: _ctrlF7,
          ),
        );
        expect(rebindResult?.accepted, isTrue);
        await tester.pump();

        // New key opens once.
        await _pressCtrlF7(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(_diagnosticsPane(), findsOneWidget);

        // Old Ctrl+Shift+D and Ctrl+Shift+Alt+D and Ctrl+Alt+F7 must NOT close.
        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        await _pressCtrlShiftAltD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        await _pressCtrlAltF7(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);

        // Repeat of Ctrl+F7 must NOT close.
        await _pressCtrlF7(tester, repeat: true);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);

        // Open and focus the ControlCenter search box: Ctrl+F7 must NOT close.
        await tester.tap(find.byIcon(Icons.search));
        await tester.pump();
        final searchField = find.byKey(const ValueKey('control-center-search'));
        expect(searchField, findsOneWidget);
        await tester.tap(searchField);
        await tester.pump();
        await tester.enterText(searchField, '诊断');
        await tester.pump();
        expect(
          FocusManager.instance.primaryFocus?.context
              ?.findAncestorStateOfType<EditableTextState>(),
          isNotNull,
        );
        await _pressCtrlF7(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);

        // Esc collapses the search bar without closing ControlCenter.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(searchField, findsNothing);

        // Rebound Ctrl+F7 closes cleanly once (no reopen via bubbling).
        await _pressCtrlF7(tester);
        expect(find.byType(ControlCenterOverlay), findsNothing);

        // Simulate restart: dispose old tree & mount fresh app loading same dir.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await _mountShell(tester, existingDir: dir);

        // Persisted Ctrl+F7 opens and closes; old Ctrl+Shift+D stays dead.
        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsNothing);

        await _pressCtrlF7(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(_diagnosticsPane(), findsOneWidget);

        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);

        await _pressCtrlF7(tester);
        expect(find.byType(ControlCenterOverlay), findsNothing);
      },
    );

    testWidgets(
      'shell mount stays open when pressing old diagnostics shortcut during recording before closing',
      (WidgetTester tester) async {
        final (_, shortcuts, _, _) = await _mountShell(tester);

        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('control-center-nav-shortcuts')),
        );
        await tester.pump();

        final slotButton = find.byKey(
          const ValueKey((ShortcutAction.openDiagnostics, false)),
        );
        await tester.ensureVisible(slotButton);
        await tester.tap(slotButton);
        await tester.pump();

        // Pressing Ctrl+Shift+D during recording must not close the overlay.
        await _pressCtrlShiftD(tester);
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(
          shortcuts.config.bindingFor(ShortcutAction.openDiagnostics).primary,
          const ShortcutChord(usbHidUsage: 0x00070007, ctrl: true, shift: true),
        );

        // Normal Esc cancels recording, second Esc closes overlay.
        await tester.ensureVisible(slotButton);
        await tester.tap(slotButton);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(find.byType(ControlCenterOverlay), findsNothing);
      },
    );
  });
}
