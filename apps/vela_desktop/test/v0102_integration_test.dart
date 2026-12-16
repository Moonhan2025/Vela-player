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
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

class _V0102Backend extends ControlCenterFakePlayerBackend {
  _V0102Backend();

  final logController = StreamController<BackendLogEntry>.broadcast();
  final stateController = StreamController<PlaybackState>.broadcast();
  final Map<String, String> properties = <String, String>{};
  int pauseCalls = 0;
  PlaybackState _liveState = const PlaybackState();

  @override
  PlaybackState get currentState => _liveState;

  @override
  Stream<PlaybackState> get stateStream => stateController.stream;

  @override
  Stream<BackendLogEntry> get logStream => logController.stream;

  void emitState(PlaybackState next) {
    _liveState = next;
    stateController.add(next);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    emitState(
      PlaybackState(
        currentUri: request.uri,
        status: PlaybackStatus.playing,
        duration: const Duration(minutes: 24),
      ),
    );
  }

  @override
  Future<void> stop() async => emitState(const PlaybackState());

  @override
  Future<void> pause() async {
    pauseCalls++;
    emitState(_liveState.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> sendEngineCommand(List<String> args) async {
    if (args.length >= 2 && args[0] == 'screenshot-to-file') {
      await File(args[1]).writeAsBytes(const <int>[137, 80, 78, 71, 13, 10, 26, 10]);
    }
  }

  @override
  Future<void> dispose() async {
    await logController.close();
    await stateController.close();
    await super.dispose();
  }
}

void main() {
  Directory tempDir() {
    final dir = Directory.systemTemp.createTempSync('vela-v0102-int-');
    addTearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });
    return dir;
  }

  VelaPlayerController buildController(
    _V0102Backend backend, {
    required Directory dir,
    bool persistSettings = true,
  }) {
    final provider = ControlCenterFakeMediaProvider();
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: provider,
      identityResolver: provider,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(
        stateFilePath: p.join(dir.path, 'vela_settings.json'),
        persistToDisk: persistSettings,
      ),
      screenshotDirectory: Directory(p.join(dir.path, 'shots')),
      screenshotFallbackDirectory: Directory(p.join(dir.path, 'shots')),
    );
    addTearDown(controller.dispose);
    return controller;
  }

  for (final trigger in ['Ctrl+K', 'search button']) {
    testWidgets('$trigger does not replay an expired playback toast', (tester) async {
      final dir = tempDir();
      final controller = buildController(_V0102Backend(), dir: dir);
      final appearance = AppearanceStore(directory: dir);
      final shortcuts = ShortcutCoordinator(directory: dir);
      addTearDown(appearance.dispose);
      addTearDown(shortcuts.dispose);
      await tester.runAsync(() async {
        await appearance.load();
        await shortcuts.load();
        await controller.initialize();
      });
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(VelaDesktopApp(
        controller: controller,
        startupArgs: const ['skip'],
        appearanceStore: appearance,
        shortcutCoordinator: shortcuts,
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));

      const title = 'Playback finished';
      controller.pushToast(title);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(title), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(title), findsNothing);

      Future<void> openSearch() async {
        if (trigger == 'Ctrl+K') {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        } else {
          await tester.tap(
            find.byKey(const ValueKey('workspace-top-bar-search-trigger')),
          );
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(CommandPaletteOverlay), findsOneWidget);
      }

      await openSearch();
      expect(find.text(title), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(CommandPaletteOverlay), findsNothing);
      expect(find.text(title), findsNothing);

      // A fresh event with identical text still shows for its original 2.8 s.
      controller.pushToast(title);
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      await openSearch();
      expect(find.text(title), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(title), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'Ctrl+K opens on empty stage, swallows Space, strips paths, and Esc closes only palette',
      (tester) async {
    final dir = tempDir();
    final backend = _V0102Backend();
    final controller = buildController(backend, dir: dir);
    final appearance = AppearanceStore(directory: dir);
    final shortcuts = ShortcutCoordinator(directory: dir);
    addTearDown(appearance.dispose);
    addTearDown(shortcuts.dispose);

    await tester.runAsync(() async {
      await appearance.load();
      await shortcuts.load();
      await controller.initialize();
      await controller.historyStore.upsert(
        RecentWatchEntry(
          locator: p.join(dir.path, 'Show - 01.mkv'),
          displayTitle: 'Frieren EP01',
          episodeKey: 'ep-1',
          lastPosition: const Duration(seconds: 42),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime.utc(2026, 12, 6),
        ),
      );
    });

    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      VelaDesktopApp(
        controller: controller,
        startupArgs: const ['skip'],
        appearanceStore: appearance,
        shortcutCoordinator: shortcuts,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // Empty stage home landing slot must receive ambientTintArgb from the cover coordinator.
    final landing = tester.widget<HomeLandingSlot>(find.byType(HomeLandingSlot));
    expect(landing.ambientTintArgb, isNotNull);

    // Open Ctrl+K on empty stage.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    expect(find.byType(CommandPaletteOverlay), findsOneWidget);
    // Raw directory prefix must never be exposed in palette subtitles.
    expect(find.textContaining(dir.path), findsNothing);
    expect(find.text('Show - 01.mkv'), findsOneWidget);

    // Space inside palette must not trigger play/pause.
    final pausesBefore = backend.pauseCalls;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(backend.pauseCalls, pausesBefore);

    // Selecting a Control Center section closes palette and opens that section.
    await tester.enterText(find.byType(TextField).first, '外观');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.byType(CommandPaletteOverlay), findsNothing);
    expect(find.byKey(const ValueKey('control-center-overlay')), findsOneWidget);

    // Re-open Ctrl+K over Control Center, then press Esc -> closes ONLY palette.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byType(CommandPaletteOverlay), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(CommandPaletteOverlay), findsNothing);
    expect(find.byKey(const ValueKey('control-center-overlay')), findsOneWidget);
  });

  test('auto-next skips NCOP/PV/SP extras while manual index play still opens extras',
      () async {
    final dir = tempDir();
    final ep1 = File(p.join(dir.path, 'Show - 01.mkv'))..writeAsStringSync('a');
    final ncop = File(p.join(dir.path, 'Show - 01b NCOP.mkv'))..writeAsStringSync('b');
    final pv = File(p.join(dir.path, 'Show - 01c PV01.mkv'))..writeAsStringSync('c');
    final ep2 = File(p.join(dir.path, 'Show - 02.mkv'))..writeAsStringSync('d');
    final sp = File(p.join(dir.path, 'Show - 特典01.mkv'))..writeAsStringSync('e');

    final backend = _V0102Backend();
    final controller = buildController(backend, dir: dir);
    await controller.initialize();

    await controller.playbackQueueCoordinator.enqueueLocalPaths(
      [ep1.path, ncop.path, pv.path, ep2.path, sp.path],
      expandFolders: false,
    );
    expect(p.normalize(controller.currentItem!.locator), p.normalize(ep1.path));

    // Auto-next skips NCOP & PV straight to EP02.
    expect(controller.playbackQueueCoordinator.nextAutoPlayIndex(), 3);
    await controller.playNextLocalEpisode(
      silent: true,
      respectSkipNonMainFeature: true,
    );
    expect(p.normalize(controller.currentItem!.locator), p.normalize(ep2.path));

    // Only SP remains -> completed end state must not auto-advance.
    final end = controller.playbackQueueCoordinator.buildCompletedEndState();
    expect(end.canAutoAdvance, isFalse);

    // Manual index selection still plays NCOP normally.
    await controller.playLocalQueueIndex(1);
    expect(p.normalize(controller.currentItem!.locator), p.normalize(ncop.path));
  });

  test('WASAPI device-lost log pauses and triggers safe fallback; F12 emits action toast',
      () async {
    final dir = tempDir();
    final ep1 = File(p.join(dir.path, 'Show - 01.mkv'))..writeAsStringSync('a');
    final backend = _V0102Backend();
    final controller = buildController(backend, dir: dir);
    await controller.initialize();
    await controller.audioCoordinator.setWasapiExclusive(true);

    await controller.openMediaItem(
      MediaItem(
        id: ep1.path,
        providerId: 'local',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Show - 01',
        locator: ep1.path,
      ),
      showToast: false,
    );
    backend.emitState(
      backend.currentState.copyWith(
        status: PlaybackStatus.playing,
        position: const Duration(seconds: 10),
        duration: const Duration(minutes: 24),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    // Inject WASAPI device invalidation log -> pauses & drops exclusive safely.
    backend.logController.add(
      BackendLogEntry(
        timestamp: DateTime.utc(2026, 12, 6),
        level: BackendLogLevel.error,
        prefix: 'ao/wasapi',
        message: 'AUDCLNT_E_DEVICE_INVALIDATED: endpoint unplugged',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(backend.pauseCalls, greaterThanOrEqualTo(1));
    expect(controller.audioCoordinator.exclusiveFallbackActiveNotifier.value, isTrue);

    // F12 screenshot emits success toast with "打开目录" action callback.
    final shotPath = await controller.captureScreenshot();
    expect(shotPath, isNotNull);
    final toast = controller.toastListenable.value;
    expect(toast?.actionLabel, '打开目录');
    expect(toast?.onAction, isNotNull);
  });

  test('profile import hot-reloads appearance, shortcuts, and playback preferences',
      () async {
    final dir = tempDir();
    final backend = _V0102Backend();
    final controller = buildController(backend, dir: dir);
    final appearance = AppearanceStore(directory: dir);
    final shortcuts = ShortcutCoordinator(directory: dir);
    addTearDown(appearance.dispose);
    addTearDown(shortcuts.dispose);

    await appearance.load();
    await shortcuts.load();
    await controller.loadPlaybackUiSettings();

    final service = VelaProfileBackupService(directory: dir);
    final profileFile = File(p.join(dir.path, 'roaming.vela-profile'));
    final profile = VelaProfileBackup.sanitized(
      exportedAtUtcIso: '2026-12-06T00:00:00Z',
      appVersion: '0.10.2',
      appearance: AppearancePreferences.defaults.copyWith(
        accent: VelaAccentPalette.skyCyan,
        homeAmbientTintEnabled: false,
      ),
      playback: PlaybackPreferences.defaults.copyWith(
        screenshotCopyToClipboard: true,
        skipNonMainFeatureOnAutoNext: false,
      ),
      shortcuts: ShortcutConfig.defaults.copyWith(
        mouseWheelAction: MouseWheelAction.seek,
      ),
    );
    await profileFile.writeAsString(profile.encodePrettyJson());

    final result = await service.importFromFile(profileFile);
    expect(result.success, isTrue, reason: result.message);

    await appearance.reload();
    await shortcuts.reload();
    await controller.reloadAfterProfileImport();

    expect(appearance.preferences.accent, VelaAccentPalette.skyCyan);
    expect(appearance.preferences.homeAmbientTintEnabled, isFalse);
    expect(shortcuts.config.mouseWheelAction, MouseWheelAction.seek);
    expect(
      controller.playbackPreferencesNotifier.value.screenshotCopyToClipboard,
      isTrue,
    );
    expect(
      controller.playbackPreferencesNotifier.value.skipNonMainFeatureOnAutoNext,
      isFalse,
    );
  });
}
