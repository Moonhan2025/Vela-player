import 'dart:async';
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
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/workspace/history/history_thumbnail.dart';
import 'package:vela_desktop/src/ui/workspace/history/workspace_history_page.dart';
import 'package:vela_desktop/src/ui/workspace/search/workspace_search_page.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture, showFixtureVideo;

Future<void> _ctrlK(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
  await tester.pump();
}

Future<VelaPlayerController> _mount(
  WidgetTester tester,
  WorkspaceNavLayout layout, {
  bool play = false,
  bool seed = false,
}) async {
  final dir = Directory.systemTemp.createTempSync('vela-workspace-route-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final appearance = AppearanceStore(directory: dir);
  final shortcuts = ShortcutCoordinator(directory: dir);
  final fixture = emptyShellFixture(dir);
  final controller = fixture.controller;
  addTearDown(controller.dispose);
  addTearDown(appearance.dispose);
  addTearDown(shortcuts.dispose);
  await tester.binding.setSurfaceSize(const Size(1280, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.runAsync(() async {
    if (seed) await fixture.seed();
    await appearance.load();
    await appearance.setDefaultStartTab(WorkspaceStartTab.library);
    await appearance.setNavLayout(layout);
    await shortcuts.load();
    if (play) {
      await controller.initialize();
      final video = File(p.join(dir.path, 'Example - 01.mkv'))..writeAsStringSync('fake');
      await controller.openMediaItem(MediaItem(
        id: video.path, providerId: 'local', kind: MediaSourceKind.localFile,
        displayTitle: 'Example', locator: video.path,
      ), showToast: false);
    }
  });
  await tester.pumpWidget(VelaDesktopApp(
    controller: controller,
    startupArgs: const ['skip'],
    appearanceStore: appearance,
    shortcutCoordinator: shortcuts,
    disposeController: false,
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  return controller;
}

void main() {
  test('transient destinations keep all four startup IDs and indices', () {
    expect(WorkspaceTab.values.map((tab) => tab.name),
        ['home', 'discovery', 'library', 'sources']);
    for (final start in WorkspaceStartTab.values) {
      final tab = WorkspaceTab.fromStartTab(start);
      expect(tab.index, start.index);
      expect(tab.toStartTab(), start);
      final prefs = AppearancePreferences.fromJson({'defaultStartTab': start.name});
      expect(prefs.defaultStartTab, start);
      expect(prefs.toJson()['defaultStartTab'], start.name);
    }
    for (final id in ['search', 'history', 'unknown', 4, null]) {
      final prefs = AppearancePreferences.fromJson({'defaultStartTab': id});
      expect(prefs.defaultStartTab, WorkspaceStartTab.home, reason: 'id=$id');
    }
  });

  final search = find.byType(WorkspaceSearchPage);
  final history = find.byType(WorkspaceHistoryPage);
  final field = find.descendant(of: search, matching: find.byType(TextField));
  final center = find.byType(ControlCenterOverlay);
  for (final layout in WorkspaceNavLayout.values) {
    final side = layout == WorkspaceNavLayout.sidebar;
    final trigger = find.byKey(ValueKey(side
        ? 'workspace-sidebar-search' : 'workspace-top-bar-search-trigger'));
    final historyButton = find.byKey(ValueKey(side
        ? 'workspace-sidebar-tab-history' : 'workspace-tab-underline-history'));
    final settings = find.byKey(ValueKey(side
        ? 'workspace-sidebar-settings' : 'workspace-top-bar-settings-button'));

    testWidgets('$layout restores the focused tab and clears transient pages on navigation',
        (tester) async {
      await _mount(tester, layout);
      Finder tab(String id) => find.byKey(ValueKey(side
          ? 'workspace-sidebar-tab-$id' : 'workspace-tab-underline-$id'));
      Future<void> activate(Finder target) async {
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
      }

      await activate(tab('home'));
      expect(find.byType(WorkspaceHomeView), findsOneWidget);
      final home = Focus.of(tester.element(find.descendant(
        of: tab('home'), matching: find.byType(GestureDetector),
      )), createDependency: false);
      home.requestFocus();
      await tester.pump();
      expect(home.hasPrimaryFocus, isTrue);
      await _ctrlK(tester);
      expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(search, findsNothing);
      expect(home.hasPrimaryFocus, isTrue);

      await activate(historyButton);
      expect(history, findsOneWidget);
      await activate(trigger);
      expect(search, findsOneWidget);
      await activate(tab('sources'));
      expect(search, findsNothing);
      expect(history, findsNothing);
      expect(find.byKey(const ValueKey('workspace-sources-segment-bar')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(const ValueKey('workspace-sources-segment-bar')), findsOneWidget);
      await activate(tab('library'));
      expect(find.byType(WorkspaceLibraryView), findsOneWidget);
      expect(history, findsNothing);
      expect(search, findsNothing);
    });

    testWidgets('$layout window close waits for the registered shutdown drain', (tester) async {
      final player = await _mount(tester, layout);
      final release = Completer<void>();
      var calls = 0;
      player.drainHomeCoverJobsBeforeShutdown = () {
        calls++;
        return release.future;
      };
      try {
        await tester.tap(find.byKey(const ValueKey('workspace-window-close')));
        await tester.pump();
        expect(calls, 1);
        var closed = false;
        final closing = player.closeWindow().then((_) => closed = true);
        await tester.pump();
        expect(closed, isFalse);
        release.complete();
        await closing;
        expect(closed, isTrue);
        expect(calls, 1);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    });

    testWidgets('$layout reuses the composing editor and restores history → search → library',
        (tester) async {
      await _mount(tester, layout);
      expect(find.byType(WorkspaceLibraryView), findsOneWidget);
      await tester.tap(trigger);
      await tester.pump();
      await tester.pump();
      expect(field, findsOneWidget);
      final editor = tester.widget<TextField>(field).controller!;
      final focus = tester.widget<TextField>(field).focusNode!;
      expect(focus.hasPrimaryFocus, isTrue);
      await _ctrlK(tester);
      expect(tester.widget<TextField>(field).controller, same(editor));
      await tester.showKeyboard(field);
      const value = TextEditingValue(
        text: 'dan',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      tester.testTextInput.updateEditingValue(value);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _ctrlK(tester);
      expect(tester.widget<TextField>(field).controller, same(editor));
      expect(editor.value, value);
      expect(focus.hasPrimaryFocus, isTrue);
      await tester.enterText(field, '原始查询');
      await tester.pump();
      await tester.tap(historyButton);
      await tester.pump();
      expect(search, findsNothing);
      final state = tester.state(history);
      await tester.tap(historyButton);
      await tester.pump();
      expect(tester.state(history), same(state));
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump();
      expect(history, findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, '原始查询');
      expect(tester.widget<TextField>(field).focusNode!.hasPrimaryFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(search, findsNothing);
      expect(find.byType(WorkspaceLibraryView), findsOneWidget);
    });

    testWidgets('$layout settings consume a target once and Esc unwinds the front layer',
        (tester) async {
      await _mount(tester, layout);
      await _ctrlK(tester);
      await tester.enterText(field, '外观');
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(search, findsNothing);
      final request = tester.widget<ControlCenterOverlay>(center).settingsRequest!;
      expect(request.match.section, ControlCenterSection.appearance);
      for (var frame = 0; frame < 12; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(tester.widget<ControlCenterOverlay>(center).settingsRequest, isNull);
      await _ctrlK(tester);
      expect(find.byType(CommandPaletteOverlay), findsOneWidget);
      expect(search, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(CommandPaletteOverlay), findsNothing);
      expect(center, findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(center, findsNothing);
      expect(tester.widget<TextField>(field).controller!.text, '外观');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.tap(settings);
      await tester.pump();
      final direct = tester.widget<ControlCenterOverlay>(center);
      expect(direct.settingsRequest, isNull);
      expect(direct.initialSection, ControlCenterSection.playback);
    });
  }

  testWidgets('details → explicit play → history → original search', (tester) async {
    final player = await _mount(tester, WorkspaceNavLayout.sidebar, seed: true);
    Future<void> waitFor(bool Function() ready) async {
      for (var tick = 0; tick < 60 && !ready(); tick++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(ready(), isTrue);
    }

    await _ctrlK(tester);
    await tester.enterText(field, '正在追的番剧');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('workspace-sidebar-tab-history')));
    final details = find.descendant(of: history, matching: find.byType(HistoryThumbnail));
    await waitFor(() => details.evaluate().length == 2);
    final ws = tester.widget<HomeLandingSlot>(find.byType(HomeLandingSlot)).workspaceCoordinator!;
    await tester.tap(details.first);
    final play = find.byKey(const ValueKey('workspace-drawer-primary-play'));
    await waitFor(() => play.evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 250));
    expect(player.mediaVisible, isFalse);
    await tester.ensureVisible(play);
    await tester.tap(play);
    await waitFor(() => player.mediaVisible);
    expect(player.currentItem!.locator, endsWith('Watching_01.mkv'));
    await waitFor(() => player.playerBackend.currentState.isPlaying);
    showFixtureVideo(player);
    final profile = VelaDataDir.resolve({'LOCALAPPDATA': p.dirname(player.currentItem!.locator)});
    final opens = File(profile.child('recent_opens.json'));
    final pending = File('${opens.path}.tmp');
    await waitFor(() => opens.existsSync() && !pending.existsSync());
    expect(opens.lengthSync(), greaterThan(0));
    await tester.pump(const Duration(milliseconds: 500));
    // A committed catalog change can be invisible to both incremental signals.
    final library = player.workspaceLibrary;
    final revision = library.catalogRevisionListenable.value;
    final activity = library.activityListenable.value;
    final count = ws.endpointCount;
    await library.currentRepository!.catalogTransaction((tx) => tx.putEndpoint(
      MediaSourceEndpoint(
        endpointId: 'during-playback',
        kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory,
        displayName: '新增目录',
        baseUri: opens.parent.uri,
      ),
    ));
    await tester.pump();
    expect(library.catalogRevisionListenable.value, revision);
    expect(library.activityListenable.value, activity);
    expect(ws.endpointCount, count);
    var closed = false;
    final closing = player.closeCurrentMedia().then((_) => closed = true);
    await waitFor(() => closed);
    await closing;
    await waitFor(() => details.evaluate().isNotEmpty);
    await waitFor(() => ws.endpointCount == count + 1);
    expect(pending.existsSync(), isFalse);
    expect(player.mediaVisible, isFalse);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump();
    expect(history, findsNothing);
    expect(tester.widget<TextField>(field).controller!.text, '正在追的番剧');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(WorkspaceLibraryView), findsOneWidget);
  });

  for (final playing in [false, true]) {
    testWidgets('control center opens history in the current context (playing=$playing)',
        (tester) async {
      final player = await _mount(tester, WorkspaceNavLayout.sidebar, play: playing);
      final generation = player.qaPlaybackGeneration;
      final locator = player.currentItem?.locator;
      Future<void> settleOverlay() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
      }

      await tester.tap(find.byKey(ValueKey(playing ? 'osd-settings' : 'workspace-sidebar-settings')));
      await settleOverlay();
      expect(center, findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('control-center-nav-library')));
      await settleOverlay();
      await tester.tap(find.descendant(of: center, matching: find.text('观看历史')));
      if (playing) {
        // History projects local files before pushing the dialog route.
        for (var frame = 0; frame < 12 && find.byType(Dialog).evaluate().isEmpty; frame++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
      }
      await settleOverlay();
      expect(center, findsNothing);
      final dialog = find.widgetWithText(Dialog, '观看历史');
      expect(dialog, playing ? findsOneWidget : findsNothing);
      expect(history, playing ? findsNothing : findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settleOverlay();
      expect(dialog, findsNothing);
      expect(history, findsNothing);
      expect(player.mediaVisible, playing);
      expect(player.currentItem?.locator, locator);
      expect(player.qaPlaybackGeneration, generation);
      if (!playing) expect(find.byType(WorkspaceLibraryView), findsOneWidget);
    });
  }

  testWidgets('playback shortcut retains the media session and opens only the quick palette',
      (tester) async {
    final player = await _mount(tester, WorkspaceNavLayout.sidebar, play: true);
    expect(player.mediaVisible, isTrue);
    final generation = player.qaPlaybackGeneration;
    final locator = player.currentItem!.locator;
    await _ctrlK(tester);
    expect(find.byType(CommandPaletteOverlay), findsOneWidget);
    expect(search, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(CommandPaletteOverlay), findsNothing);
    expect(player.mediaVisible, isTrue);
    expect(player.currentItem!.locator, locator);
    expect(player.qaPlaybackGeneration, generation);
  });
}
