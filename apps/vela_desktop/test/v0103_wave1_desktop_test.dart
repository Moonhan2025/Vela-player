import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/shell/shell_shortcut_dispatcher.dart';
import 'package:vela_desktop/src/ui/shell/shell_stage_badges.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart'
    show ControlCenterFakeDanmakuPipeline, createControlCenterTestController;

void main() {
  group('AppSettingsStore & VelaPlayerController runtimePreferences', () {
    test('notifies listeners on setLowMemoryMode, setLowMemoryReduceMotion, and reload', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w1_settings_');
      addTearDown(() => dir.delete(recursive: true));
      final path = p.join(dir.path, 'vela_settings.json');
      final store = AppSettingsStore(stateFilePath: path);
      addTearDown(store.dispose);

      final events = <AppRuntimePreferences>[];
      store.runtimePreferencesListenable.addListener(() {
        events.add(store.runtimePreferencesListenable.value);
      });

      await store.load();
      expect(store.lowMemoryReduceMotion, isTrue);
      expect(store.effectiveReduceMotion, isFalse);

      await store.setLowMemoryMode(true);
      expect(store.effectiveReduceMotion, isTrue);
      expect(events.last.effectiveReduceMotion, isTrue);

      await store.setLowMemoryReduceMotion(false);
      expect(store.lowMemoryMode, isTrue);
      expect(store.lowMemoryReduceMotion, isFalse);
      expect(store.effectiveReduceMotion, isFalse);

      // Turning lowMemoryMode off keeps lowMemoryReduceMotion=false, then
      // re-enabling resets lowMemoryReduceMotion back to true.
      await store.setLowMemoryMode(false);
      expect(store.lowMemoryReduceMotion, isFalse);
      expect(store.effectiveReduceMotion, isFalse);
      await store.setLowMemoryMode(true);
      expect(store.lowMemoryReduceMotion, isTrue);
      expect(store.effectiveReduceMotion, isTrue);
    });

    test('VelaPlayerController exposes runtimePreferencesListenable and syncs danmaku', () async {
      final danmaku = ControlCenterFakeDanmakuPipeline();
      final controller = createControlCenterTestController(
        danmakuPipeline: danmaku,
      );
      addTearDown(controller.dispose);

      expect(controller.runtimePreferencesListenable.value.effectiveReduceMotion, isFalse);
      await controller.setLowMemoryMode(true);
      expect(controller.runtimePreferencesListenable.value.lowMemoryMode, isTrue);
      expect(controller.runtimePreferencesListenable.value.effectiveReduceMotion, isTrue);

      await controller.setLowMemoryReduceMotion(false);
      expect(controller.runtimePreferencesListenable.value.lowMemoryMode, isTrue);
      expect(controller.runtimePreferencesListenable.value.lowMemoryReduceMotion, isFalse);
      expect(controller.runtimePreferencesListenable.value.effectiveReduceMotion, isFalse);
    });
  });

  group('ControlCenterCard / Toggle / SwitchRow Wave 1 primitives', () {
    testWidgets('ControlCenterToggle uses 14px/12px styles in both motion modes', (tester) async {
      for (final reduceMotion in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences(reduceMotion: reduceMotion),
              ),
              child: Scaffold(
                body: ControlCenterToggle(
                  value: true,
                  onChanged: (_) {},
                  title: const Text('测试开关标题'),
                  subtitle: const Text('测试开关副标题'),
                ),
              ),
            ),
          ),
        );
        final titleStyle = DefaultTextStyle.of(
          tester.element(find.text('测试开关标题')),
        ).style;
        final subtitleStyle = DefaultTextStyle.of(
          tester.element(find.text('测试开关副标题')),
        ).style;
        expect(titleStyle.fontSize, 14);
        expect(titleStyle.fontWeight, FontWeight.w500);
        expect(subtitleStyle.fontSize, VelaTypographyTokens.label);
      }
    });

    testWidgets('ControlCenterSwitchRow clips card, supports inline mode, and keeps height across motion modes', (tester) async {
      Widget buildRow({required bool reduceMotion, required bool card}) {
        return MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              AppearancePreferences(reduceMotion: reduceMotion),
            ),
            child: Scaffold(
              body: ControlCenterSwitchRow(
                label: '统一开关行',
                description: '副标题描述',
                value: true,
                onChanged: (_) {},
                card: card,
                color: const Color(0xFF1A1D26),
                borderColor: const Color(0x33FFFFFF),
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildRow(reduceMotion: false, card: true));
      final cardWidget = tester.widget<ControlCenterCard>(find.byType(ControlCenterCard));
      expect(cardWidget.clipBehavior, Clip.antiAlias);
      expect(cardWidget.padding, EdgeInsets.zero);
      expect(cardWidget.color, const Color(0xFF1A1D26));
      expect(cardWidget.borderColor, const Color(0x33FFFFFF));
      final animatedHeight = tester.getSize(find.byType(ControlCenterCard)).height;

      await tester.pumpWidget(buildRow(reduceMotion: true, card: true));
      final staticHeight = tester.getSize(find.byType(ControlCenterCard)).height;
      expect((staticHeight - animatedHeight).abs(), lessThanOrEqualTo(1.0));

      await tester.pumpWidget(buildRow(reduceMotion: false, card: false));
      expect(find.byType(ControlCenterCard), findsNothing);
      expect(find.byType(ControlCenterToggle), findsOneWidget);
    });
  });

  group('VelaShellPage runtimePreferences & extracted shell helpers', () {
    testWidgets('VelaShellPage migrates old reduceMotion=true to false when lowMemoryMode=false', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dir = Directory.systemTemp.createTempSync('vela_w1_shell_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final appearanceStore = AppearanceStore(
        file: File(p.join(dir.path, 'appearance.json')),
      );
      final shortcuts = ShortcutCoordinator(directory: dir);
      await tester.runAsync(() async {
        await shortcuts.load();
        await appearanceStore.load();
        await appearanceStore.setReduceMotion(true);
      });
      addTearDown(shortcuts.dispose);
      addTearDown(appearanceStore.dispose);

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaShellPage(
            controller: controller,
            appearanceStore: appearanceStore,
            shortcutCoordinator: shortcuts,
            startupArgs: const ['skip'],
          ),
        ),
      );
      await tester.pump();

      final initialScopes = tester
          .widgetList<VelaAppearanceScope>(find.byType(VelaAppearanceScope))
          .toList();
      expect(initialScopes, isNotEmpty);
      expect(initialScopes.every((s) => !s.tokens.reduceMotion), isTrue);

      await tester.runAsync(() => controller.setLowMemoryMode(true));
      await tester.pump();
      final lowMemScopes = tester
          .widgetList<VelaAppearanceScope>(find.byType(VelaAppearanceScope))
          .toList();
      expect(lowMemScopes, isNotEmpty);
      expect(lowMemScopes.every((s) => s.tokens.reduceMotion), isTrue);

      await tester.runAsync(() => controller.setLowMemoryReduceMotion(false));
      await tester.pump();
      final restoredScopes = tester
          .widgetList<VelaAppearanceScope>(find.byType(VelaAppearanceScope))
          .toList();
      expect(restoredScopes, isNotEmpty);
      expect(restoredScopes.every((s) => !s.tokens.reduceMotion), isTrue);
    });

    testWidgets('ShellPausedBadge & ShellSpeedBoostBadge render cleanly', (tester) async {
      var tapped = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ShellPausedBadge(onTap: () => tapped = true),
                const ShellSpeedBoostBadge(2.5),
                const ShellSpeedBoostBadge.original(),
              ],
            ),
          ),
        ),
      );
      expect(find.text('2.5x 快进中'), findsOneWidget);
      expect(find.text('原画对比中 (S0)'), findsOneWidget);
      await tester.tap(find.byType(ShellPausedBadge));
      expect(tapped, isTrue);
    });

    test('buildShellCommandPaletteEntries & handleShellCommandPaletteSelected route sections', () {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final entries = buildShellCommandPaletteEntries(controller);
      expect(
        entries.where((e) => e.kind == CommandPaletteEntryKind.controlCenterSection),
        isNotEmpty,
      );
      ControlCenterSection? opened;
      final sectionEntry = entries.firstWhere(
        (e) => e.kind == CommandPaletteEntryKind.controlCenterSection,
      );
      handleShellCommandPaletteSelected(
        controller: controller,
        entry: sectionEntry,
        onOpenControlCenter: (section) => opened = section,
      );
      expect(opened, isNotNull);
    });

    test('ShellShortcutDispatcher Esc ladder closes command palette first', () async {
      final dir = await Directory.systemTemp.createTemp('vela_w1_shortcuts_');
      addTearDown(() => dir.delete(recursive: true));
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final shortcuts = ShortcutCoordinator(directory: dir);
      addTearDown(shortcuts.dispose);
      final statsMode = ValueNotifier(MediaStatsOverlayMode.temporary);
      addTearDown(statsMode.dispose);
      var paletteClosed = false;
      var centerClosed = false;

      final dispatcher = ShellShortcutDispatcher(
        readController: () => controller,
        readShortcuts: () => shortcuts,
        isTextInputFocused: () => false,
        isDanmakuFocused: () => false,
        isCommandPaletteOpen: () => true,
        isControlCenterOpen: () => true,
        isQueueDrawerOpen: () => false,
        isSearchDialogOpen: () => false,
        isOsdPopoverOpen: () => false,
        statsOverlayMode: statsMode,
        statsOverlayKey: GlobalKey<MediaStatsOverlayState>(),
        onCloseCommandPalette: () => paletteClosed = true,
        onToggleCommandPalette: () {},
        onCloseControlCenter: () => centerClosed = true,
        onToggleDiagnosticsCenter: () {},
        onCloseOsdPopover: () {},
        onCloseEpisodeQueue: () {},
        onDismissTextInput: () {},
        onHideTextInputInControlCenter: () {},
        onBumpOsdVisibility: () {},
        onSpeedBoostChanged: () {},
      );
      addTearDown(dispatcher.dispose);

      final res = dispatcher.handleKeyEvent(
        FocusNode(),
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.escape,
          logicalKey: LogicalKeyboardKey.escape,
          timeStamp: Duration.zero,
        ),
      );
      expect(res, KeyEventResult.handled);
      expect(paletteClosed, isTrue);
      expect(centerClosed, isFalse);
      expect(statsMode.value, MediaStatsOverlayMode.temporary);
    });
  });
}
