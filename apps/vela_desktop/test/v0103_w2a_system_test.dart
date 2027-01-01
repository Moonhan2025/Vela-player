import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/windows_proxy_resolver.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/shell/shell_cursor_controller.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/update/windows_update_handoff.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _mediaItem = MediaItem(
  id: 'w2a-ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Wave2A Cursor EP01.mkv',
  locator: 'C:/videos/Wave2A Cursor EP01.mkv',
);

void main() {
  group('ShellCursorController unit & predicate', () {
    test('shouldHidePlaybackCursor only returns true when all 6 guards allow', () {
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
        ),
        isTrue,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: false,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
        ),
        isFalse,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: true,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
        ),
        isFalse,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: true,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
        ),
        isFalse,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: true,
          textInputFocused: false,
          pointerInsideStage: true,
        ),
        isFalse,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: true,
          pointerInsideStage: true,
        ),
        isFalse,
      );
      expect(
        shouldHidePlaybackCursor(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: false,
        ),
        isFalse,
      );
    });

    testWidgets('ShellCursorController fires activateSystemCursor & mouseTracker refresh on transitions', (
      tester,
    ) async {
      final cursorCalls = <(int, String)>[];
      var refreshCalls = 0;
      final cursorController = ShellCursorController(
        activateSystemCursor: (device, kind) async {
          cursorCalls.add((device, kind));
        },
        refreshMouseTracker: () => refreshCalls++,
      );

      // Same initial state (false) does not trigger redundant platform calls.
      expect(
        cursorController.sync(
          mediaVisible: true,
          osdVisible: true,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
          deviceId: 7,
        ),
        isFalse,
      );
      expect(cursorCalls, isEmpty);

      // Transition false -> true hides cursor immediately.
      expect(
        cursorController.sync(
          mediaVisible: true,
          osdVisible: false,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: true,
          deviceId: 7,
        ),
        isTrue,
      );
      await tester.pump();
      expect(cursorCalls, [(7, 'none')]);
      expect(refreshCalls, 1);
      expect(cursorController.stageCursor, SystemMouseCursors.none);

      // Redundant true sync does not spam platform channel unless forceRefresh.
      cursorController.sync(
        mediaVisible: true,
        osdVisible: false,
        autoHideLocked: false,
        hasBlockingOverlay: false,
        textInputFocused: false,
        pointerInsideStage: true,
      );
      await tester.pump();
      expect(cursorCalls, [(7, 'none')]);

      // Transition true -> false restores basic cursor.
      expect(
        cursorController.sync(
          mediaVisible: false,
          osdVisible: true,
          autoHideLocked: false,
          hasBlockingOverlay: false,
          textInputFocused: false,
          pointerInsideStage: false,
        ),
        isFalse,
      );
      await tester.pump();
      expect(cursorCalls, [(7, 'none'), (7, 'basic')]);
      expect(refreshCalls, 2);
      expect(cursorController.stageCursor, MouseCursor.defer);

      // Disposing while hidden restores basic cursor.
      cursorController.sync(
        mediaVisible: true,
        osdVisible: false,
        autoHideLocked: false,
        hasBlockingOverlay: false,
        textInputFocused: false,
        pointerInsideStage: true,
        deviceId: 7,
      );
      cursorController.dispose();
      expect(cursorCalls.last, (7, 'basic'));
    });
  });

  group('VelaShellPage stationary playback cursor regression', () {
    Future<({
      VelaPlayerController controller,
      _FakePlayerBackend backend,
      ShellCursorController cursorController,
      List<(int, String)> cursorCalls,
    })> mountShell(WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final dir = Directory.systemTemp.createTempSync('vela_w2a_shell_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final shortcuts = ShortcutCoordinator(directory: dir);
      await tester.runAsync(shortcuts.load);
      addTearDown(shortcuts.dispose);

      final backend = _FakePlayerBackend();
      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: backend,
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: _FakeDanmakuPipeline(),
        mediaProvider: _FakeMediaSourceProvider(),
        identityResolver: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      final cursorCalls = <(int, String)>[];
      final cursorController = ShellCursorController(
        activateSystemCursor: (device, kind) async {
          cursorCalls.add((device, kind));
        },
      );
      addTearDown(cursorController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: VelaShellPage(
            controller: controller,
            startupArgs: const <String>['skip'],
            imeGuard: const NoopImeGuard(),
            cursorController: cursorController,
            shortcutCoordinator: shortcuts,
          ),
        ),
      );
      await tester.pump();

      await controller.openMediaItem(_mediaItem, showToast: false);
      await tester.pump(const Duration(milliseconds: 100));

      return (
        controller: controller,
        backend: backend,
        cursorController: cursorController,
        cursorCalls: cursorCalls,
      );
    }

    MouseRegion stageMouseRegion(WidgetTester tester) => tester.widget<MouseRegion>(
      find.byKey(const ValueKey<String>('playback-stage-mouse-region')),
    );

    testWidgets('stationary hide -> move restore -> exit window restore -> return home restore', (
      tester,
    ) async {
      final env = await mountShell(tester);
      final pointer = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(400, 300));
      addTearDown(pointer.removePointer);
      await pointer.moveTo(const Offset(420, 300));
      await tester.pump();

      expect(stageMouseRegion(tester).cursor, MouseCursor.defer);
      expect(env.cursorController.shouldHide, isFalse);

      // Remain stationary for 3s -> OSD hides and stage cursor switches to none.
      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);
      expect(stageMouseRegion(tester).cursor, SystemMouseCursors.none);
      expect(env.cursorCalls.last.$2, 'none');

      // Moving pointer restores cursor immediately.
      await pointer.moveTo(const Offset(440, 300));
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);
      expect(stageMouseRegion(tester).cursor, MouseCursor.defer);
      expect(env.cursorCalls.last.$2, 'basic');

      // Wait 3s again to hide, then remove pointer (leave window) -> must restore.
      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);
      await pointer.removePointer();
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);
      expect(stageMouseRegion(tester).cursor, MouseCursor.defer);
      expect(env.cursorCalls.last.$2, 'basic');

      // Re-enter stage, wait to hide, then close media (return home) -> must restore.
      final pointer2 = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await pointer2.addPointer(location: const Offset(400, 300));
      addTearDown(pointer2.removePointer);
      await pointer2.moveTo(const Offset(410, 300));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);

      await env.controller.closeCurrentMedia();
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);
      expect(env.cursorCalls.last.$2, 'basic');
    });

    testWidgets('popover, control center, command palette, and text focus never hide cursor', (
      tester,
    ) async {
      final env = await mountShell(tester);
      final pointer = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(400, 300));
      addTearDown(pointer.removePointer);
      await pointer.moveTo(const Offset(420, 300));
      await tester.pump();

      // 1. OSD popover open (danmaku settings).
      await tester.tap(find.byIcon(Icons.tune_rounded));
      await tester.pump(const Duration(milliseconds: 200));
      await pointer.moveTo(const Offset(420, 250));
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);
      expect(stageMouseRegion(tester).cursor, MouseCursor.defer);

      // Dismiss popover by Escape.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 2. Text input focused (danmaku capsule).
      await tester.tap(find.byType(TextField).first);
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 3. Control Center open (Ctrl+Shift+D).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 4. Command Palette open (Ctrl+K).
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 5. Episode Queue Drawer open.
      await tester.tap(find.byIcon(Icons.playlist_play_rounded));
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      // 6. Hide cursor after 3s, then complete playback -> PlaybackEndOverlay
      // must immediately restore the cursor without pointer motion.
      await pointer.moveTo(const Offset(420, 260));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);

      env.backend.emitCompleted();
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);
      expect(stageMouseRegion(tester).cursor, MouseCursor.defer);
    });

    testWidgets('hovering OSD button locks auto-hide, leaving it and staying still hides cursor', (
      tester,
    ) async {
      final env = await mountShell(tester);
      final pointer = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(400, 300));
      addTearDown(pointer.removePointer);

      // Move onto OSD button (autoHideLocked = true).
      final tuneCenter = tester.getCenter(find.byIcon(Icons.tune_rounded));
      await pointer.moveTo(tuneCenter);
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(env.cursorController.shouldHide, isFalse);

      // Leave OSD button back to video stage, then stay stationary 3s.
      await pointer.moveTo(const Offset(400, 260));
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);

      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);
      expect(stageMouseRegion(tester).cursor, SystemMouseCursors.none);
    });

    testWidgets('pointer stationary on top OSD region hides cursor once OSD auto-hides', (
      tester,
    ) async {
      final env = await mountShell(tester);
      final pointer = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await pointer.addPointer(location: const Offset(300, 24));
      addTearDown(pointer.removePointer);
      await pointer.moveTo(const Offset(320, 24));
      await tester.pump();
      expect(env.cursorController.shouldHide, isFalse);

      // After 3s, CustomTitleBar IgnorePointer turns ignoring: true -> stage
      // MouseRegion receives onEnter at stationary pointer and hides cursor.
      await tester.pump(const Duration(seconds: 3, milliseconds: 50));
      await tester.pump();
      expect(env.cursorController.shouldHide, isTrue);
      expect(stageMouseRegion(tester).cursor, SystemMouseCursors.none);
    });
  });

  group('CustomTitleBar screenshot action', () {
    testWidgets('visible in playing windowed & fullscreen modes, hidden on home, triggers captureScreenshot', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final shotDir = Directory.systemTemp.createTempSync('vela_w2a_shots_');
      addTearDown(() => shotDir.deleteSync(recursive: true));
      final backend = _FakePlayerBackend();
      final surfaceHost = _FakeSurfaceHost();
      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: _FakePlayerBackendWithHost(backend, surfaceHost),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: _FakeDanmakuPipeline(),
        mediaProvider: _FakeMediaSourceProvider(),
        identityResolver: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        screenshotDirectory: shotDir,
        screenshotFallbackDirectory: shotDir,
      );
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());
      final checker = _NoOpReleaseUpdateChecker();
      addTearDown(checker.close);

      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: CustomTitleBar(controller: controller, updateChecker: checker),
          ),
        ),
      );
      await tester.pump();

      final shotFinder = find.byKey(
        const ValueKey<String>('titlebar-screenshot-action'),
      );
      expect(shotFinder, findsNothing);

      await controller.openMediaItem(_mediaItem, showToast: false);
      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: CustomTitleBar(controller: controller, updateChecker: checker),
          ),
        ),
      );
      await tester.pump();
      expect(shotFinder, findsOneWidget);
      expect(find.byIcon(Icons.photo_camera_outlined), findsOneWidget);

      await tester.tap(shotFinder);
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (backend.commands.isEmpty && DateTime.now().isBefore(deadline)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(
        backend.commands.any((cmd) => cmd.isNotEmpty && cmd.first == 'screenshot-to-file'),
        isTrue,
      );

      // Fullscreen while playing keeps screenshot button available.
      surfaceHost.emitFullscreen(true);
      await tester.pump();
      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: CustomTitleBar(controller: controller, updateChecker: checker),
          ),
        ),
      );
      await tester.pump();
      expect(shotFinder, findsOneWidget);
      expect(find.byIcon(Icons.close), findsNothing);
    });
  });

  group('TransferRateWindow wiring in VelaSelfUpdateController', () {
    test('populates bytesPerSecond during downloading and clears on verifying/failed/idle', () async {
      final sandbox = await Directory.current.createTemp('test-w2a-rate-');
      addTearDown(() async {
        if (await sandbox.exists()) await sandbox.delete(recursive: true);
      });
      final appDir = await Directory(p.join(sandbox.path, 'app')).create();
      await File(p.join(appDir.path, 'uninstall.exe')).writeAsString('fixture');
      final exe = await File(p.join(appDir.path, 'vela_desktop.exe')).writeAsString('fixture');

      final payload = utf8.encode('wave2a-rate-payload');
      final digest = sha256.convert(payload).toString();
      final release = VelaReleaseInfo(
        tagName: 'v0.10.3',
        version: SemanticVersion.tryParse('v0.10.3')!,
        htmlUrl: 'https://github.com/Moonhan2025/Vela-player/releases/tag/v0.10.3',
        installer: VelaReleaseAsset(
          'Vela-Setup.exe',
          Uri.parse('https://fixture.invalid/pkg.exe'),
          payload.length,
        ),
        checksums: VelaReleaseAsset(
          'SHA256SUMS.txt',
          Uri.parse('https://fixture.invalid/SHA256SUMS.txt'),
          64,
        ),
        isPrerelease: false,
      );

      final snapshots = <UpdateProgressSnapshot>[];
      final downloader = _ScriptedRateDownloader(digest: digest, payload: payload);
      final checker = _StaticReleaseChecker(release);
      final controller = VelaSelfUpdateController(
        settings: AppSettingsStore(persistToDisk: false),
        checker: checker,
        windows: WindowsUpdateHandoff(
          dataRoot: p.join(sandbox.path, 'VelaData'),
          executablePath: exe.path,
          readInstallLocations: () async => [appDir.path],
        ),
        proxyResolver: WindowsProxyResolver(environment: {}, isWindowsOverride: false),
        downloader: (cacheDir) => downloader..outputDir = cacheDir,
      );
      addTearDown(() {
        controller.dispose();
        checker.close();
      });
      controller.progress.addListener(() => snapshots.add(controller.progress.value));

      await controller.check();
      await controller.download();

      expect(
        snapshots.any((s) => s.phase == UpdatePhase.downloading && s.bytesPerSecond == 4096000),
        isTrue,
      );
      for (final s in snapshots.where((s) => s.phase != UpdatePhase.downloading)) {
        expect(
          s.bytesPerSecond,
          isNull,
          reason: 'phase ${s.phase} must clear bytesPerSecond to null',
        );
      }

      // Leaving downloading via failure/cancel must also clear bytesPerSecond.
      downloader.failMidDownload = true;
      await controller.download();
      expect(controller.progress.value.phase, UpdatePhase.failed);
      expect(controller.progress.value.bytesPerSecond, isNull);
    });
  });
}

class _StaticReleaseChecker extends ReleaseUpdateChecker {
  _StaticReleaseChecker(this._release);
  final VelaReleaseInfo? _release;

  @override
  Future<VelaReleaseInfo?> checkChannel(UpdateChannel channel) async => _release;
}

class _NoOpReleaseUpdateChecker extends ReleaseUpdateChecker {
  @override
  Future<VelaReleaseInfo?> checkForUpdate() async => null;
}

class _ScriptedRateDownloader extends EnhancementDownloader {
  _ScriptedRateDownloader({required this.digest, required this.payload})
    : super(cacheDir: '');

  final String digest;
  final List<int> payload;
  late String outputDir;
  bool failMidDownload = false;

  @override
  Future<String> readSmallText(
    Uri uri, {
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    int maxBytes = 256 * 1024,
  }) async => '$digest  Vela-Setup.exe';

  @override
  Future<String> downloadFile({
    List<Uri> candidateUris = const [],
    void Function(DownloadHitSource)? onSourceResolved,
    required Uri uri,
    required String fileName,
    required int sizeBytes,
    required String sha256Hex,
    required ResolvedProxy proxy,
    required DownloadCancelToken cancelToken,
    required ComponentDownloadProgressCallback onProgress,
    void Function()? onVerifying,
  }) async {
    onProgress(
      receivedBytes: payload.length ~/ 2,
      totalBytes: sizeBytes,
      speedBytesPerSec: 4096000,
      resumed: false,
    );
    if (failMidDownload) {
      throw const EnhancementInstallerException(
        EnhancementDownloadErrorCode.networkError,
        'simulated mid-download failure',
      );
    }
    onVerifying?.call();
    // Simulate fast-path post-verify progress emit with speed=0; controller must keep null.
    onProgress(
      receivedBytes: sizeBytes,
      totalBytes: sizeBytes,
      speedBytesPerSec: 0,
      resumed: true,
    );
    return (await File(p.join(outputDir, fileName)).writeAsBytes(payload)).path;
  }
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  void emitFullscreen(bool fullscreen) {
    _state = _state.copyWith(isFullscreen: fullscreen);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 1001;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {}

  @override
  Future<bool> toggleFullscreen() async => false;

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackendWithHost implements PlayerBackend {
  _FakePlayerBackendWithHost(this._inner, this.surfaceHost);
  final _FakePlayerBackend _inner;

  @override
  final NativeVideoSurfaceHost surfaceHost;

  @override
  PlaybackState get currentState => _inner.currentState;
  @override
  Stream<PlaybackState> get stateStream => _inner.stateStream;
  @override
  Stream<PlaybackTelemetry> get telemetryStream => _inner.telemetryStream;
  @override
  Stream<BackendLogEntry> get logStream => _inner.logStream;
  @override
  Future<void> initialize(PlayerBackendConfig config) => _inner.initialize(config);
  @override
  Future<void> open(MediaOpenRequest request) => _inner.open(request);
  @override
  Future<void> play() => _inner.play();
  @override
  Future<void> pause() => _inner.pause();
  @override
  Future<void> togglePlayPause() => _inner.togglePlayPause();
  @override
  Future<void> seek(Duration position, {bool exact = false}) => _inner.seek(position, exact: exact);
  @override
  Future<void> setVolume(double volume) => _inner.setVolume(volume);
  @override
  Future<void> setMuted(bool muted) => _inner.setMuted(muted);
  @override
  Future<void> setRate(double rate) => _inner.setRate(rate);
  @override
  Future<void> selectTrack(TrackType type, String trackId) => _inner.selectTrack(type, trackId);
  @override
  Future<void> setEngineProperty(String name, String value) => _inner.setEngineProperty(name, value);
  @override
  Future<String?> getEngineProperty(String name) => _inner.getEngineProperty(name);
  @override
  Future<void> sendEngineCommand(List<String> command) => _inner.sendEngineCommand(command);
  @override
  Future<void> stop() => _inner.stop();
  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _inner.dispose();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  @override
  final NativeVideoSurfaceHost surfaceHost = _FakeSurfaceHost();
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final List<List<String>> commands = <List<String>>[];

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;
  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;
  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;
  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;
  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      position: const Duration(milliseconds: 40),
      duration: const Duration(minutes: 24),
    );
    _stateController.add(_state);
  }

  void emitCompleted() {
    _state = _state.copyWith(
      status: PlaybackStatus.completed,
      position: const Duration(minutes: 24),
      duration: const Duration(minutes: 24),
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {}
  @override
  Future<void> pause() async {}
  @override
  Future<void> togglePlayPause() async {}
  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> setRate(double rate) async {}
  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}
  @override
  Future<void> setEngineProperty(String name, String value) async {}
  @override
  Future<String?> getEngineProperty(String name) async => '';

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
    if (command.length >= 2 && command.first == 'screenshot-to-file') {
      final file = File(command[1]);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(const <int>[0x89, 0x50, 0x4E, 0x47]);
    }
  }

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
  ];

  @override
  int get activeSlot => 0;
  @override
  bool get isFilterAttached => true;
  @override
  bool get isFilterFailed => false;
  @override
  Stream<int> get activeSlotStream => _slotController.stream;
  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;
  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);
  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) => switchSlot(slotIndex);
  @override
  void markFilterFailed() {}
  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;
  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController = StreamController<List<DanmakuSourceInfo>>.broadcast();
  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _sourcesController.stream;
  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async => DanmakuLoadResult(
    episodeKey: episodeKey,
    sources: const <DanmakuSourceInfo>[],
    totalMergedCount: 0,
    densityBuckets: const <DanmakuDensityBucket>[],
  );
  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) => const <DanmakuComment>[];
  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}
  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}
  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}
  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async =>
      DanmakuSendResult(
        comment: DanmakuComment(
          id: 'self',
          sourceId: 'user_local',
          timestamp: request.timestamp,
          text: request.text,
          mode: request.mode,
          colorArgb: request.colorArgb,
          isSelf: true,
        ),
        persistedLocally: true,
        syncedUpstream: false,
      );
  @override
  Future<void> clear() async {}
  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _FakeMediaSourceProvider implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;
  @override
  bool get supportsSearch => false;
  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);
  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);
  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);
  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async => null;
  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
