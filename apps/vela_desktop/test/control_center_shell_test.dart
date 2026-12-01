// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';

import 'control_center_ui_test.dart';

const MediaItem _item = MediaItem(
  id: 'm5a-shell-ep',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'M5a Shell Episode.mkv',
  locator: 'C:/videos/M5a Shell Episode.mkv',
);

Widget _app(VelaPlayerController controller) =>
    VelaDesktopApp(controller: controller);

Future<void> _openMedia(
  WidgetTester tester,
  VelaPlayerController controller,
) async {
  await controller.openMediaItem(_item, showToast: false);
  await tester.pump(const Duration(milliseconds: 120));
}

Future<void> _pressCtrlShiftD(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump(const Duration(milliseconds: 120));
}

Future<void> _pressCtrlD(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump(const Duration(milliseconds: 120));
}

Finder _pane(String name) =>
    find.byKey(ValueKey<String>('control-center-$name-pane'));

/// The old right-hand widgets are deleted from the code base; this predicate
/// keeps guarding the shell tree without importing removed types.
Finder _removedDrawerType(String typeName) => find.byWidgetPredicate(
  (Widget widget) => widget.runtimeType.toString() == typeName,
  description: 'legacy $typeName',
);

void main() {
  testWidgets('empty workbench entry opens the enhancement section', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(EmptyStageHome), findsOneWidget);
    // Single settings entry: the legacy drawers are gone from the tree.
    expect(_removedDrawerType('SettingsDrawer'), findsNothing);
    expect(_removedDrawerType('DiagnosticsDrawer'), findsNothing);

    await tester.tap(
      find.byKey(const ValueKey<String>('empty-open-control-center')),
    );
    await tester.pump(const Duration(milliseconds: 120));

    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    expect(_pane('enhancement'), findsOneWidget);
    expect(find.text('NVIDIA AI 增强（AJI 原生加速）'), findsOneWidget);
    expect(_removedDrawerType('SettingsDrawer'), findsNothing);
    expect(_removedDrawerType('DiagnosticsDrawer'), findsNothing);
  });

  testWidgets('OSD settings button opens the playback section', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));
    await _openMedia(tester, controller);

    expect(
      find.byKey(const ValueKey<String>('osd-settings')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
    await tester.pump(const Duration(milliseconds: 160));

    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    expect(_pane('playback'), findsOneWidget);
    expect(find.text('自动连播下一集'), findsOneWidget);
  });

  testWidgets('Ctrl+Shift+D opens diagnostics and toggles it closed', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));

    await _pressCtrlShiftD(tester);
    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    expect(_pane('diagnostics'), findsOneWidget);
    expect(find.text('实时遥测'), findsOneWidget);

    await _pressCtrlShiftD(tester);
    expect(find.byType(ControlCenterOverlay), findsNothing);
    expect(_pane('diagnostics'), findsNothing);
  });

  testWidgets('player capsule is visible with media and opens enhancement', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);

    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));
    await _openMedia(tester, controller);

    // No service injected: the initial status is the disabled capsule.
    final capsule = find.byKey(
      const ValueKey<String>('enhancement-status-capsule-disabled'),
    );
    expect(capsule, findsOneWidget);

    await tester.tap(capsule);
    await tester.pump(const Duration(milliseconds: 160));

    expect(find.byType(ControlCenterOverlay), findsOneWidget);
    expect(_pane('enhancement'), findsOneWidget);
  });

  testWidgets(
    'open center blocks playback shortcuts; Esc ladder keeps playing',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      MediaStatsOverlayMode statsMode() => tester
          .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
          .mode;

      // i/T panel opened before the center.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.temporary);

      final playingBefore = controller.playbackState.isPlaying;
      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);

      // Space / K / I / T / 1-4 / Ctrl+D must not reach the player while the
      // center owns the keyboard.
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
      await tester.pump();
      expect(controller.playbackState.isPlaying, playingBefore);
      expect(statsMode(), MediaStatsOverlayMode.temporary);

      await _pressCtrlD(tester);
      expect(find.byType(DanmakuSearchDialog), findsNothing);

      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(controller.activeSlot, 0);

      // Esc closes the center, not the player; i/T survives the ladder.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsNothing);
      expect(statsMode(), MediaStatsOverlayMode.temporary);
      expect(controller.playbackState.isPlaying, playingBefore);

      // Shell focus is restored: i now closes the temporary stats panel.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.hidden);
    },
  );

  testWidgets('Esc closes the center and restores shell focus for Space', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final backend = _CountingPlaybackBackend();
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));
    await _openMedia(tester, controller);

    await _pressCtrlShiftD(tester);
    expect(_pane('diagnostics'), findsOneWidget);

    // Swallowed while the overlay is open.
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(backend.togglePlayPauseCalls, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 160));
    expect(find.byType(ControlCenterOverlay), findsNothing);

    // The shell Focus is primary again: Space reaches the player.
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(backend.togglePlayPauseCalls, 1);
  });
testWidgets(
    'player capsule fades with the OSD and ignores taps while hidden',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      final capsule = find.byKey(
        const ValueKey<String>('enhancement-status-capsule-disabled'),
      );
      expect(capsule, findsOneWidget);
      final capsuleOpacity = find.byKey(
        const ValueKey<String>('player-enhancement-capsule-fade'),
      );
      final capsuleIgnorePointer = find.byKey(
        const ValueKey<String>('player-enhancement-capsule-hit'),
      );
      expect(
        tester.widget<AnimatedOpacity>(capsuleOpacity).opacity,
        1.0,
      );
      expect(
        tester.widget<IgnorePointer>(capsuleIgnorePointer).ignoring,
        isFalse,
      );

      final capsuleCenter = tester.getCenter(capsule);

      // The fake backend reports a playing state, so the 3 s OSD auto-hide
      // timer runs and the capsule must follow it instead of covering the
      // picture forever.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 200));
      expect(
        tester.widget<AnimatedOpacity>(capsuleOpacity).opacity,
        0.0,
      );
      expect(
        tester.widget<IgnorePointer>(capsuleIgnorePointer).ignoring,
        isTrue,
      );

      // A tap on the old capsule spot must fall through to the stage and must not
      // open the control centre.
      await tester.tapAt(capsuleCenter);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(ControlCenterOverlay), findsNothing);

      // Any OSD interaction brings the bar back: the capsule becomes visible
      // and clickable again.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        tester.widget<AnimatedOpacity>(capsuleOpacity).opacity,
        1.0,
      );
      expect(
        tester.widget<IgnorePointer>(capsuleIgnorePointer).ignoring,
        isFalse,
      );
      await tester.tap(capsule);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(_pane('enhancement'), findsOneWidget);
    },
  );

  testWidgets(
    'shell fallback ignores Ctrl+Shift+D key repeats while the center is open',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      await _pressCtrlShiftD(tester);
      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(_pane('diagnostics'), findsOneWidget);

      // Route the key events through the shell focus chain (the OSD input is
      // a sibling of the overlay). The overlay's own T3-owned KeyDown-only
      // handler is covered by the control centre widget tests; this pins the
      // shell fallback so a held shortcut can never close the centre twice.
      await tester.showKeyboard(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyD);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);

      // A genuine key-down still closes it.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsNothing);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    },
  );
}

class _CountingPlaybackBackend extends ControlCenterFakePlayerBackend {
  int togglePlayPauseCalls = 0;

  @override
  Future<void> togglePlayPause() async {
    togglePlayPauseCalls++;
  }
}