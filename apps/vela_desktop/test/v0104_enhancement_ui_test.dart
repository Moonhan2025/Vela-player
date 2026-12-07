import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/disk_space_probe.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/seven_zip_extractor.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/enhancement_center_pane.dart';

void main() {
  testWidgets(
    'ManagedRuntimeCard shows storage location row, custom path, cleanup CTA, disables during paused, and cleans copy',
    (WidgetTester tester) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var changes = 0;
      var resets = 0;
      var cleanups = 0;

      Widget buildPane({
        required ManagedRuntimeSnapshot managed,
        required EnhancementDownloadTaskState download,
      }) =>
          MaterialApp(
            home: Scaffold(
              body: EnhancementCenterPane(
                status: EnhancementStatus(
                  enabled: true,
                  requestedPreset: EnhancementPreset.s2AjiBalanced,
                  effectivePreset: EnhancementPreset.s2AjiBalanced,
                  activation: EnhancementActivation.active,
                  gpuTier: EnhancementGpuTier.officialSm89,
                  runtimeSource: EnhancementRuntimeSource.managed,
                  gpuLabel: 'NVIDIA GeForce RTX 4070 SUPER',
                  runtimeRootDisplay: '<自定义目录>',
                  preflight: const EnhancementPreflightResult(
                    gpuTier: EnhancementGpuTier.officialSm89,
                    items: [],
                  ),
                ),
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnabled: (_) async {},
                onSelectPreset: (_) async {},
                onRefreshPreflight: () async {},
                managedRuntime: managed,
                downloadState: download,
                onChangeManagedRoot: () async => changes++,
                onResetManagedRoot: () async => resets++,
                onUninstallPreviousManagedRoot: () async => cleanups++,
              ),
            ),
          );

      await tester.pumpWidget(
        buildPane(
          managed: const ManagedRuntimeSnapshot(
            kind: ManagedRuntimeStateKind.notInstalled,
            isCustomLocation: false,
          ),
          download: EnhancementDownloadTaskState.idle,
        ),
      );
      await tester.pump();
      expect(find.text('保存位置'), findsOneWidget);
      expect(find.text('默认位置'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('managed-change-location')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('managed-reset-location')), findsNothing);
      expect(find.byKey(const ValueKey<String>('managed-cleanup-previous-location')), findsNothing);

      // Copy cleanup checks.
      expect(find.text('官方内置组件'), findsWidgets);
      expect(find.text('本地自备目录'), findsWidgets);
      expect(
        find.text('选择已解压的本地 AnimeJaNai 目录，Vela 仅读取校验，不会修改原目录文件。'),
        findsOneWidget,
      );
      expect(
        find.text('组件官方来源（下载时直接从上游官方获取，不经第三方中转）：'),
        findsOneWidget,
      );
      expect(find.textContaining('受管运行时'), findsNothing);
      expect(find.textContaining('BYOR'), findsNothing);
      expect(find.textContaining('rehost'), findsNothing);
      expect(find.textContaining('M5b'), findsNothing);
      expect(find.textContaining('backend_auto_fallback=no'), findsNothing);
      expect(find.text('AJI Native CUDA + TensorRT Runtime'), findsNothing);
      expect(find.textContaining('GPL-2.0'), findsWidgets);
      expect(find.textContaining('unresolved'), findsWidgets);

      for (final size in const [Size(900, 600), Size(600, 600)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          buildPane(
            managed: const ManagedRuntimeSnapshot(
              kind: ManagedRuntimeStateKind.notInstalled,
              isCustomLocation: true,
              previousLocationHasInstalled: true,
              managedRootDisplay: r'D:\VelaCache\vela_enhancement_runtime',
            ),
            download: EnhancementDownloadTaskState.idle,
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
      }

      expect(find.text(r'D:\VelaCache\vela_enhancement_runtime'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey<String>('managed-change-location')));
      await tester.tap(find.byKey(const ValueKey<String>('managed-change-location')));
      await tester.ensureVisible(find.byKey(const ValueKey<String>('managed-reset-location')));
      await tester.tap(find.byKey(const ValueKey<String>('managed-reset-location')));
      await tester.ensureVisible(find.byKey(const ValueKey<String>('managed-cleanup-previous-location')));
      await tester.tap(find.byKey(const ValueKey<String>('managed-cleanup-previous-location')));
      await tester.pump();
      expect(changes, 1);
      expect(resets, 1);
      expect(cleanups, 1);

      await tester.pumpWidget(
        buildPane(
          managed: const ManagedRuntimeSnapshot(
            kind: ManagedRuntimeStateKind.notInstalled,
            isCustomLocation: true,
            previousLocationHasInstalled: true,
            managedRootDisplay: r'D:\VelaCache\vela_enhancement_runtime',
          ),
          download: const EnhancementDownloadTaskState(
            phase: EnhancementDownloadPhase.paused,
          ),
        ),
      );
      await tester.pump();
      final changeBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey<String>('managed-change-location')),
      );
      final resetBtn = tester.widget<TextButton>(
        find.byKey(const ValueKey<String>('managed-reset-location')),
      );
      final cleanupBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey<String>('managed-cleanup-previous-location')),
      );
      expect(changeBtn.onPressed, isNull);
      expect(resetBtn.onPressed, isNull);
      expect(cleanupBtn.onPressed, isNull);
    },
  );

  testWidgets(
    'ControlCenterOverlay wires managed root change action to controller fallback',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final tempDir = Directory.systemTemp.createTempSync('vela_ui_root_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final defaultRoot = p.join(tempDir.path, 'default', 'enhancement_runtime');
      final customParent = Directory(p.join(tempDir.path, 'CustomTarget'))..createSync();
      late final ManagedRuntimeStore managedStore;
      late final VelaEnhancementService service;
      late final EnhancementInstallerService installer;
      late final VelaPlayerController controller;
      await tester.runAsync(() async {
        managedStore = ManagedRuntimeStore(rootDir: defaultRoot);
        final engine = _FakeQualityEngine();
        service = VelaEnhancementService(
          qualityEngine: engine,
          store: VelaEnhancementStore(persistToDisk: false),
          managedStore: managedStore,
          persistToDisk: false,
        );
        installer = EnhancementInstallerService(
          store: managedStore,
          defaultRootDir: defaultRoot,
          executableDir: p.join(tempDir.path, 'App'),
          directoryPicker: () async => customParent.path,
          writableProbe: (_) async => true,
          extractor: _NoopExtractor(),
          diskSpaceProbe: _FixedDiskProbe(),
          readActiveSource: () => service.preferences.runtimeSource,
          readByorBound: () => service.preferences.hasByorRoot,
          readProxyOverride: () => service.preferences.proxyOverride,
          readManagedRuntimeRoot: () => service.preferences.managedRuntimeRoot,
          onManagedRuntimeRootChanged: (nextRoot) =>
              service.setManagedRuntimeRoot(nextRoot),
          onRootChangedRefresh: () => service.refreshAfterManagedRootChanged(),
        );
        final media = _FakeMedia();
        controller = VelaPlayerController(
          runtimeConfig: const VelaRuntimeConfig(
            ajiRuntimeRoot: '',
            animejanaiConfPath: '',
            defaultHwdec: 'nvdec',
            defaultMediaDir: '',
            danmuApiEndpoint: '',
            danmuApiLauncherPath: '',
          ),
          playerBackend: _FakeBackend(),
          qualityEngine: engine,
          danmakuPipeline: _FakeDanmaku(),
          mediaProvider: media,
          identityResolver: media,
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: AppSettingsStore(persistToDisk: false),
          enhancementService: service,
          enhancementInstaller: installer,
        );
        await controller.initialize();
      });
      addTearDown(() {
        controller.dispose();
        installer.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: controller.enhancementStatus,
              initialSection: ControlCenterSection.enhancement,
              onClose: () {},
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
              managedRuntimeState: controller.managedRuntimeState,
              enhancementDownloadState: controller.enhancementDownloadState,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));

      final changeBtn = find.byKey(const ValueKey<String>('managed-change-location'));
      await tester.ensureVisible(changeBtn);
      await tester.tap(changeBtn);
      await tester.pump();
      for (var i = 0; i < 20 && !controller.managedRuntimeState.value.isCustomLocation; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }

      expect(controller.managedRuntimeState.value.isCustomLocation, isTrue);
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(
          managedStore.rootDir,
          p.join(customParent.path, ManagedRuntimePathPolicy.isolatedSubdirName),
        ),
        isTrue,
      );
    },
  );
}

class _FixedDiskProbe implements DiskSpaceProbe {
  @override
  Future<int?> queryAvailableBytes(String directoryPath) async =>
      10 * 1024 * 1024 * 1024;
}

class _NoopExtractor implements ArchiveExtractor {
  @override
  Future<ArchiveExtractorProbe> probe() async =>
      const ArchiveExtractorProbe(available: true, sourceLabel: 'fake');

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async => const [];

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required DownloadCancelToken cancelToken,
    required void Function(double fraction) onProgress,
  }) async {}
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();

  @override
  int get activeSlot => 0;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  List<QualitySlotSpec> get availableSlots => const [];

  @override
  bool get isFilterAttached => false;

  @override
  bool get isFilterFailed => false;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async => const [];

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async =>
      null;

  @override
  Future<void> dispose() async => _slotController.close();
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _windowController = StreamController<WindowStateSnapshot>.broadcast();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _windowController.stream;

  @override
  Future<int?> acquireNativeHandle() async => 1;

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
  Future<void> dispose() async => _windowController.close();
}

class _FakeBackend implements PlayerBackend {
  final _host = _FakeSurfaceHost();
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logsController = StreamController<BackendLogEntry>.broadcast();

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => const PlaybackState();

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logsController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> stop() async {}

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
  Future<String?> getEngineProperty(String name) async => null;

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _telemetryController.close();
    await _logsController.close();
    await _host.dispose();
  }
}

class _FakeDanmaku implements DanmakuPipeline {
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
  }) async =>
      DanmakuLoadResult(
        episodeKey: episodeKey,
        sources: const [],
        totalMergedCount: 0,
        densityBuckets: const [],
      );

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) =>
      const [];

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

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
  Future<void> dispose() async => _sourcesController.close();
}

class _FakeMedia implements MediaSourceProvider, MediaIdentityResolver {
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
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
