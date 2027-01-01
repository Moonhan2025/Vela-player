// ignore: deprecated_member_use
import 'package:flutter/material.dart';
// ignore: deprecated_member_use
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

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
  testWidgets('library cover privacy switch updates the live preference', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(_app(controller));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byKey(const ValueKey('empty-open-control-center')));
    await tester.pump(const Duration(milliseconds: 200));
    final library = find.byKey(const ValueKey('control-center-nav-library'));
    await tester.ensureVisible(library);
    await tester.tap(library);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('library-alternate-posters'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.runtimePreferencesListenable.value.alternatePosters, isFalse);
  });

  testWidgets('empty workbench entry opens the playback section', (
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
    expect(_pane('playback'), findsOneWidget);
    expect(find.text('自动连播下一集'), findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('control-center-nav-header-drag'))).width,
      180.0,
    );
    expect(
      tester.getSize(find.byType(ControlCenterGroupedCard).first).width,
      680.0,
    );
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

  testWidgets(
    'redundant playback top-right capsule is removed and quality popover opens enhancement',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      // Playback stage no longer mounts the redundant top-right capsule.
      expect(
        find.byKey(const ValueKey<String>('player-enhancement-capsule-hit')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('enhancement-status-capsule-disabled')),
        findsNothing,
      );

      // Bottom OSD quality pill -> 画质增强中控 opens ControlCenter enhancement pane.
      await tester.tap(find.text('原画'));
      await tester.pump(const Duration(milliseconds: 220));
      await tester.tap(
        find.byKey(const ValueKey<String>('quality-open-enhancement-center')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(_pane('enhancement'), findsOneWidget);
      expect(find.text('画质'), findsNothing);
    },
  );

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
    'OSD quality pill fades with the OSD and ignores taps while hidden',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      final pill = find.text('原画');
      expect(pill, findsOneWidget);
      final pillCenter = tester.getCenter(pill);

      // The fake backend reports a playing state, so the 3 s OSD auto-hide
      // timer runs and the OSD fades out and stops accepting taps.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 220));

      await tester.tapAt(pillCenter);
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('画质'), findsNothing);

      // Any OSD interaction brings the bar back: the quality pill is clickable again.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(pill);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text('画质'), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey<String>('quality-open-enhancement-center')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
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
      final input = find.descendant(
        of: find.byType(PlaybackOsdOverlay),
        matching: find.byType(TextField),
      );
      expect(input, findsOneWidget);
      await tester.showKeyboard(input);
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

  testWidgets(
    'M5b wiring surfaces managed states, invokes callbacks, and keeps live progress across close/reopen',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final installer = _FakeEnhancementInstallerService();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        enhancementInstaller: installer,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(
        find.byKey(const ValueKey<String>('empty-open-control-center')),
      );
      await tester.pump(const Duration(milliseconds: 160));

      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('managed-runtime-card')),
        findsOneWidget,
      );
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('managed-install-button')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('managed-install-button')),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(installer.startInstallCalls, 1);

      installer.emitDownloading(receivedBytes: 500, totalBytes: 1000);
      await tester.pump(const Duration(milliseconds: 100));
      expect(
        find.byKey(const ValueKey<String>('managed-download-progress-card')),
        findsOneWidget,
      );
      expect(find.textContaining('500 B / 1000 B'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        closeTo(0.5, 0.001),
      );

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('managed-download-pause')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('managed-download-pause')),
      );
      await tester.pump();
      expect(installer.pauseCalls, 1);

      // Close control center while download continues in background.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsNothing);

      installer.emitDownloading(receivedBytes: 750, totalBytes: 1000);
      await tester.pump();
      expect(controller.enhancementDownloadState.value.receivedBytes, 750);

      // Re-open control center and verify live progress is immediately shown.
      await tester.tap(
        find.byKey(const ValueKey<String>('empty-open-control-center')),
      );
      await tester.pump(const Duration(milliseconds: 160));
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pump();
      expect(find.textContaining('750 B / 1000 B'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        closeTo(0.75, 0.001),
      );

      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('managed-download-cancel')),
      );
      await tester.tap(
        find.byKey(const ValueKey<String>('managed-download-cancel')),
      );
      await tester.pump();
      expect(installer.cancelCalls, 1);
    },
  );

  testWidgets(
    'mutating enhancementDownloadState 20 times causes zero stage/video host rebuilds',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final installer = _FakeEnhancementInstallerService();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        enhancementInstaller: installer,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);
      await tester.pump(const Duration(milliseconds: 200));

      var stageRebuilds = 0;
      final prevCallback = debugOnRebuildDirtyWidget;
      addTearDown(() => debugOnRebuildDirtyWidget = prevCallback);
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) {
        if (e.widget is CustomTitleBar ||
            e.widget is EmptyStageHome ||
            e.widget.runtimeType.toString() == 'VelaShellPage') {
          stageRebuilds++;
        }
      };

      for (var i = 1; i <= 20; i++) {
        installer.emitDownloading(receivedBytes: i * 50, totalBytes: 1000);
        await tester.pump();
      }
      expect(stageRebuilds, 0);
    },
  );

  testWidgets(
    'two-layer Esc guard: 1st Esc unfocuses proxy input, 2nd Esc closes center without penetrating i/T, 3rd Esc closes i/T',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final installer = _FakeEnhancementInstallerService();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        enhancementInstaller: installer,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(_app(controller));
      await tester.pump(const Duration(milliseconds: 100));
      await _openMedia(tester, controller);

      MediaStatsOverlayMode statsMode() => tester
          .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
          .mode;

      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await tester.pump();
      expect(statsMode(), MediaStatsOverlayMode.temporary);

      await tester.tap(find.text('原画'));
      await tester.pump(const Duration(milliseconds: 220));
      await tester.tap(
        find.byKey(const ValueKey<String>('quality-open-enhancement-center')),
      );
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);

      final proxyInput = find.byKey(const ValueKey<String>('managed-proxy-input'));
      await tester.ensureVisible(proxyInput);
      await tester.tap(proxyInput);
      await tester.pump();
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<EditableTextState>(),
        isNotNull,
      );

      // 1st Escape: unfocuses proxy input only; control center & i/T stay open.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsOneWidget);
      expect(
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorStateOfType<EditableTextState>(),
        isNull,
      );
      expect(statsMode(), MediaStatsOverlayMode.temporary);

      // 2nd Escape: closes control center; i/T survives without penetration.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(ControlCenterOverlay), findsNothing);
      expect(statsMode(), MediaStatsOverlayMode.temporary);

      // 3rd Escape: closes i/T stats panel.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(statsMode(), MediaStatsOverlayMode.hidden);
    },
  );

  testWidgets(
    'closeWindow cancels active installer download and dispose disposes installer cleanly',
    (WidgetTester tester) async {
      final installer = _FakeEnhancementInstallerService();
      final backend = _CountingCloseBackend();
      final controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: backend,
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        enhancementInstaller: installer,
      );

      installer.emitDownloading(receivedBytes: 250, totalBytes: 1000);
      await controller.closeWindow();

      expect(installer.cancelCalls, 1);
      expect(backend.countingHost.closeWindowCalls, 1);

      controller.dispose();
      expect(installer.disposeCalls, 1);
      // Idempotent second dispose does not throw.
      installer.dispose();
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

class _CountingCloseSurfaceHost extends ControlCenterFakeSurfaceHost {
  int closeWindowCalls = 0;

  @override
  Future<void> closeWindow() async {
    closeWindowCalls++;
  }
}

class _CountingCloseBackend extends ControlCenterFakePlayerBackend {
  final _CountingCloseSurfaceHost countingHost = _CountingCloseSurfaceHost();

  @override
  NativeVideoSurfaceHost get surfaceHost => countingHost;
}

class _FakeEnhancementInstallerService extends EnhancementInstallerService {
  _FakeEnhancementInstallerService()
      : super(
          store: ManagedRuntimeStore(
            persistToDisk: false,
            rootDir: 'test_managed_runtime',
          ),
        ) {
    runtimeState.value = const ManagedRuntimeSnapshot(
      kind: ManagedRuntimeStateKind.notInstalled,
      activeSource: EnhancementRuntimeSource.none,
      installedBundleVersion: '',
      targetBundleVersion: '2026.02',
      installedComponentIds: <String>[],
      hasBase: false,
      hasRife: false,
      hasPendingCleanup: false,
      managedRootDisplay: '<managed>',
      byorBound: false,
      proxyOverride: '',
      extractorAvailable: true,
      extractorLabel: 'bundled 7zr.exe',
    );
  }

  int startInstallCalls = 0;
  int pauseCalls = 0;
  int cancelCalls = 0;
  int disposeCalls = 0;

  @override
  Future<void> initialize() async {}

  @override
  Future<ManagedRuntimeSnapshot> refreshState({String? lastMessage}) async =>
      runtimeState.value;

  @override
  Future<void> startInstall({required bool includeRife}) async {
    startInstallCalls++;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
  }

  @override
  Future<void> cancel() async {
    cancelCalls++;
  }

  @override
  void dispose() {
    disposeCalls++;
    super.dispose();
  }

  void emitDownloading({
    required int receivedBytes,
    required int totalBytes,
  }) {
    downloadState.value = EnhancementDownloadTaskState(
      phase: EnhancementDownloadPhase.downloading,
      profile: EnhancementInstallProfile.fullWithRife,
      components: <EnhancementComponentProgress>[
        EnhancementComponentProgress(
          componentId: 'base',
          fileName: 'base.7z',
          phase: EnhancementDownloadPhase.downloading,
          receivedBytes: receivedBytes,
          totalBytes: totalBytes,
        ),
      ],
      activeComponentId: 'base',
      receivedBytes: receivedBytes,
      totalBytes: totalBytes,
      speedBytesPerSec: 1024 * 1024,
      extractFraction: 0.0,
      requiredDiskBytes: 2048,
      availableDiskBytes: 10240,
      errorCode: EnhancementDownloadErrorCode.none,
      errorMessage: null,
      proxyDisplay: '直连',
    );
  }
}
