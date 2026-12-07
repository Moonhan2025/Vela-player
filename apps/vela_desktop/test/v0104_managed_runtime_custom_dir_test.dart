import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/disk_space_probe.dart';
import 'package:vela_desktop/src/quality/enhancement_downloader.dart';
import 'package:vela_desktop/src/quality/enhancement_installer_service.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/seven_zip_extractor.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_v0104_custom_dir_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Custom managed runtime directory guardrails', () {
    test('Guardrail 1 & 2: isolated subdir, anti-nesting, install-dir block, and sibling preservation', () async {
      final defaultRoot = p.join(tempDir.path, 'default_data', 'enhancement_runtime');
      final execDir = Directory(p.join(tempDir.path, 'ProgramFiles', 'Vela'))
        ..createSync(recursive: true);
      final execSub = Directory(p.join(execDir.path, 'data'))
        ..createSync(recursive: true);
      final userParent = Directory(p.join(tempDir.path, 'UserGames'))
        ..createSync(recursive: true);
      final siblingFile = File(p.join(userParent.path, 'MyAnime.mkv'))
        ..writeAsStringSync('keep-me');

      final store = ManagedRuntimeStore(rootDir: defaultRoot);
      final installer = EnhancementInstallerService(
        store: store,
        defaultRootDir: defaultRoot,
        executableDir: execDir.path,
        extractor: _FakeExtractor({}),
        diskSpaceProbe: _RecordingDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      );
      addTearDown(installer.dispose);
      await installer.initialize();

      // Rejects install directory and its subdirectory.
      final rejectExec = await installer.changeManagedRoot(execDir.path);
      expect(rejectExec.changed, isFalse);
      expect(rejectExec.rejection, ManagedRuntimePathRejection.insideInstallDir);

      final rejectSub = await installer.changeManagedRoot(execSub.path);
      expect(rejectSub.changed, isFalse);
      expect(rejectSub.rejection, ManagedRuntimePathRejection.insideInstallDir);

      // Isolates into `<selected>\vela_enhancement_runtime`.
      final ok = await installer.changeManagedRoot(userParent.path);
      expect(ok.changed, isTrue);
      final expectedIsolated = p.join(userParent.path, ManagedRuntimePathPolicy.isolatedSubdirName);
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(store.rootDir, expectedIsolated),
        isTrue,
      );
      expect(installer.runtimeState.value.isCustomLocation, isTrue);

      // Selecting the isolated subdir directly does not double-nest.
      final sameAgain = await installer.changeManagedRoot(expectedIsolated);
      expect(sameAgain.changed, isFalse);
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(store.rootDir, expectedIsolated),
        isTrue,
      );

      // Cleaning up managed contents never touches sibling files in parent.
      await File(p.join(expectedIsolated, 'cache', 'test.part')).create(recursive: true);
      await store.cleanManagedContentsAt(expectedIsolated);
      expect(siblingFile.existsSync(), isTrue);
      expect(Directory(expectedIsolated).existsSync(), isFalse);
    });

    test('Guardrail 3: rejects unwritable dir and probes target drive free space', () async {
      final srv = await _startManifestServer();
      final defaultRoot = p.join(tempDir.path, 'default', 'enhancement_runtime');
      final customParent = Directory(p.join(tempDir.path, 'DriveE'))
        ..createSync(recursive: true);
      final execDir = Directory(p.join(tempDir.path, 'App'))..createSync(recursive: true);
      final diskProbe = _RecordingDiskSpaceProbe(100); // Too small!

      final store = ManagedRuntimeStore(rootDir: defaultRoot);
      final downloader = EnhancementDownloader(cacheDir: store.cacheDir);
      final installer = EnhancementInstallerService(
        store: store,
        manifest: srv.manifest,
        downloader: downloader,
        defaultRootDir: defaultRoot,
        executableDir: execDir.path,
        extractor: _FakeExtractor(_archiveMapFor(downloader, srv.manifest)),
        diskSpaceProbe: diskProbe,
        writableProbe: (dir) async => !dir.contains('ReadOnly'),
      );
      addTearDown(installer.dispose);
      await installer.initialize();

      final roDir = Directory(p.join(tempDir.path, 'ReadOnly'))..createSync();
      final roRes = await installer.changeManagedRoot(roDir.path);
      expect(roRes.changed, isFalse);
      expect(roRes.rejection, ManagedRuntimePathRejection.notWritable);

      final switchRes = await installer.changeManagedRoot(customParent.path);
      expect(switchRes.changed, isTrue);

      await installer.startInstall(includeRife: false);
      expect(installer.downloadState.value.phase, EnhancementDownloadPhase.failed);
      expect(
        installer.downloadState.value.errorCode,
        EnhancementDownloadErrorCode.insufficientDiskSpace,
      );
      expect(diskProbe.queriedPaths.last, store.rootDir);
    });

    test(
      'red-green: after changeManagedRoot, downloader.cacheDir moves to new root and never writes to old root',
      () async {
        final srv = await _startManifestServer();
        final defaultRoot = p.join(tempDir.path, 'C_Data', 'enhancement_runtime');
        final dParent = Directory(p.join(tempDir.path, 'D_Data'))..createSync();
        final execDir = Directory(p.join(tempDir.path, 'App'))..createSync();

        final store = ManagedRuntimeStore(rootDir: defaultRoot);
        final downloader = EnhancementDownloader(cacheDir: store.cacheDir);
        final installer = EnhancementInstallerService(
          store: store,
          manifest: srv.manifest,
          downloader: downloader,
          defaultRootDir: defaultRoot,
          executableDir: execDir.path,
          extractor: _FakeExtractor(_archiveMapFor(downloader, srv.manifest)),
          diskSpaceProbe: _RecordingDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        );
        addTearDown(installer.dispose);
        await installer.initialize();

        final switched = await installer.changeManagedRoot(dParent.path);
        expect(switched.changed, isTrue);
        expect(downloader.cacheDir, store.cacheDir);

        await installer.startInstall(includeRife: false);
        expect(installer.downloadState.value.phase, EnhancementDownloadPhase.completed);
        expect(installer.runtimeState.value.isInstalled, isTrue);
        expect(
          ManagedRuntimePathPolicy.isSameDirectory(
            p.dirname(p.dirname(store.activeReleasePath!)),
            p.join(dParent.path, ManagedRuntimePathPolicy.isolatedSubdirName),
          ),
          isTrue,
        );
        // Old default root on C must remain untouched/absent.
        expect(Directory(defaultRoot).existsSync(), isFalse);
      },
    );

    test(
      'red-green: paused download (canResume) blocks changeManagedRoot and resetManagedRootToDefault',
      () async {
        final defaultRoot = p.join(tempDir.path, 'C_Data', 'enhancement_runtime');
        final dParent = Directory(p.join(tempDir.path, 'D_Data'))..createSync();
        final execDir = Directory(p.join(tempDir.path, 'App'))..createSync();

        final store = ManagedRuntimeStore(rootDir: defaultRoot);
        final installer = EnhancementInstallerService(
          store: store,
          defaultRootDir: defaultRoot,
          executableDir: execDir.path,
          extractor: _FakeExtractor({}),
          diskSpaceProbe: _RecordingDiskSpaceProbe(10 * 1024 * 1024 * 1024),
        );
        addTearDown(installer.dispose);
        await installer.initialize();

        installer.downloadState.value = const EnhancementDownloadTaskState(
          phase: EnhancementDownloadPhase.paused,
          profile: EnhancementInstallProfile.baseOnly,
        );
        expect(installer.downloadState.value.canResume, isTrue);

        final changeBlocked = await installer.changeManagedRoot(dParent.path);
        expect(changeBlocked.changed, isFalse);
        expect(changeBlocked.message, contains('进行中'));
        expect(ManagedRuntimePathPolicy.isSameDirectory(store.rootDir, defaultRoot), isTrue);

        final resetBlocked = await installer.resetManagedRootToDefault();
        expect(resetBlocked.changed, isFalse);
        expect(resetBlocked.message, contains('进行中'));
      },
    );

    test('Guardrail 4: full state machine (active -> empty custom dir fail-open S0 -> cleanup old -> reuse existing -> reload)', () async {
      final srv = await _startManifestServer();
      final dataDir = Directory(p.join(tempDir.path, 'VelaData'))..createSync();
      final defaultRoot = p.join(dataDir.path, 'enhancement_runtime');
      final customParentA = Directory(p.join(tempDir.path, 'DriveD'))..createSync();
      final customParentB = Directory(p.join(tempDir.path, 'DriveE'))..createSync();
      final execDir = Directory(p.join(tempDir.path, 'App'))..createSync();

      // Seed an active managed install at defaultRoot.
      final ctx1 = _buildControllerCtx(
        dataDir: dataDir,
        defaultRoot: defaultRoot,
        execDir: execDir.path,
        manifest: srv.manifest,
      );
      addTearDown(() {
        ctx1.controller.dispose();
        ctx1.installer.dispose();
      });
      await ctx1.controller.initialize();
      await ctx1.controller.startManagedRuntimeInstall(includeRife: false);
      await ctx1.controller.setEnhancementEnabled(true);
      await ctx1.controller.setEnhancementPreset(EnhancementPreset.s2AjiBalanced);
      expect(ctx1.controller.enhancementStatus.value.runtimeSource, EnhancementRuntimeSource.managed);
      expect(ctx1.controller.activeSlot, 2);
      final oldReleaseDir = Directory(ctx1.managedStore.activeReleasePath!);
      expect(oldReleaseDir.existsSync(), isTrue);

      // Switch to empty DriveD -> fail-open S0, previousLocationHasInstalled = true.
      ctx1.pickedDir = customParentA.path;
      final resA = await ctx1.controller.pickAndChangeManagedRuntimeRoot();
      expect(resA?.changed, isTrue);
      expect(resA?.reusedExistingInstall, isFalse);
      expect(ctx1.controller.activeSlot, 0);
      expect(ctx1.controller.managedRuntimeState.value.isCustomLocation, isTrue);
      expect(ctx1.controller.managedRuntimeState.value.previousLocationHasInstalled, isTrue);
      expect(ctx1.controller.enhancementStatus.value.runtimeSource, EnhancementRuntimeSource.none);

      // Clean up old directory -> releases in defaultRoot deleted, notice clears.
      final cleanRes = await ctx1.controller.uninstallPreviousManagedRuntime();
      expect(cleanRes?.changed, isTrue);
      expect(oldReleaseDir.existsSync(), isFalse);
      expect(ctx1.controller.managedRuntimeState.value.previousLocationHasInstalled, isFalse);

      // Install inside DriveD.
      await ctx1.controller.startManagedRuntimeInstall(includeRife: false);
      expect(ctx1.controller.managedRuntimeState.value.isInstalled, isTrue);
      expect(ctx1.controller.enhancementStatus.value.runtimeSource, EnhancementRuntimeSource.managed);
      expect(ctx1.service.runtimeRootDisplay, '<自定义目录>');

      // Switch to empty DriveE, then switch BACK to DriveD -> recognizes & activates without re-download!
      ctx1.pickedDir = customParentB.path;
      await ctx1.controller.pickAndChangeManagedRuntimeRoot();
      expect(ctx1.controller.managedRuntimeState.value.isInstalled, isFalse);

      ctx1.pickedDir = customParentA.path;
      final resReuse = await ctx1.controller.pickAndChangeManagedRuntimeRoot();
      expect(resReuse?.changed, isTrue);
      expect(resReuse?.reusedExistingInstall, isTrue);
      expect(ctx1.controller.managedRuntimeState.value.isInstalled, isTrue);
      expect(ctx1.controller.enhancementStatus.value.runtimeSource, EnhancementRuntimeSource.managed);

      // Simulate restart: new controller loads persisted managedRuntimeRoot from vela_enhancement.json.
      final ctx2 = _buildControllerCtx(
        dataDir: dataDir,
        defaultRoot: defaultRoot,
        execDir: execDir.path,
        manifest: srv.manifest,
      );
      addTearDown(() {
        ctx2.controller.dispose();
        ctx2.installer.dispose();
      });
      await ctx2.controller.initialize();
      expect(
        ManagedRuntimePathPolicy.isSameDirectory(
          ctx2.managedStore.rootDir,
          p.join(customParentA.path, ManagedRuntimePathPolicy.isolatedSubdirName),
        ),
        isTrue,
      );
      expect(ctx2.downloader.cacheDir, ctx2.managedStore.cacheDir);
      expect(ctx2.controller.managedRuntimeState.value.isInstalled, isTrue);
      expect(ctx2.controller.managedRuntimeState.value.isCustomLocation, isTrue);
      expect(ctx2.service.runtimeRootDisplay, '<自定义目录>');

      // Reset to default clears custom location.
      final resetRes = await ctx2.controller.resetManagedRuntimeRootToDefault();
      expect(resetRes?.changed, isTrue);
      expect(ctx2.controller.managedRuntimeState.value.isCustomLocation, isFalse);
      expect(ctx2.service.preferences.managedRuntimeRoot, isEmpty);
    });

    test('Guardrail 5: .vela-profile excludes/preserves managedRuntimeRoot & diagnostics redacts spaced custom paths', () async {
      final dataDir = Directory(p.join(tempDir.path, 'VelaProfileData'))..createSync();
      const customRoot = r'D:\My Games With Spaces\vela_enhancement_runtime';
      await File(p.join(dataDir.path, 'vela_enhancement.json')).writeAsString(
        jsonEncode({
          'schemaVersion': EnhancementPreferences.schemaVersion,
          'enabled': true,
          'preset': 's2AjiBalanced',
          'byorRoot': '',
          'managedRuntimeRoot': customRoot,
          'runtimeSource': 'managed',
        }),
      );

      final backupService = VelaProfileBackupService(directory: dataDir);
      final exportFile = File(p.join(tempDir.path, 'test.vela-profile'));
      final exportRes = await backupService.exportToFile(exportFile);
      expect(exportRes.success, isTrue);
      final exportedRaw = await exportFile.readAsString();
      expect(exportedRaw, isNot(contains('managedRuntimeRoot')));
      expect(exportedRaw, isNot(contains('My Games With Spaces')));
      expect(exportedRaw, isNot(contains(r'D:\')));

      // Import into same machine preserves local managedRuntimeRoot.
      final importRes = await backupService.importFromFile(exportFile);
      expect(importRes.success, isTrue);
      final reloaded = jsonDecode(
        await File(p.join(dataDir.path, 'vela_enhancement.json')).readAsString(),
      ) as Map<String, Object?>;
      expect(reloaded['managedRuntimeRoot'], customRoot);

      // Diagnostics redaction (even compose() directly without redact(), and buildFor()).
      final composed = StartupDiagnosticsSummary.compose(
        snapshot: const StartupEnvironmentSnapshot(status: StartupStatus.ready),
        managedRuntimeDisplay: customRoot,
      );
      expect(composed, contains('托管增强运行时: <自定义目录>'));
      expect(composed, isNot(contains('My Games With Spaces')));
      expect(composed, isNot(matches(RegExp(r'[A-Za-z]:\\'))));

      final built = await StartupDiagnosticsSummary.buildFor(
        const StartupEnvironmentSnapshot(status: StartupStatus.ready),
        managedRuntimeDisplay: customRoot,
      );
      expect(built, contains('托管增强运行时: <自定义目录>'));
      expect(built, isNot(contains('My Games With Spaces')));
    });
  });
}

class _ControllerCtx {
  _ControllerCtx({
    required this.controller,
    required this.service,
    required this.installer,
    required this.managedStore,
    required this.downloader,
  });

  final VelaPlayerController controller;
  final VelaEnhancementService service;
  final EnhancementInstallerService installer;
  final ManagedRuntimeStore managedStore;
  final EnhancementDownloader downloader;
  String? pickedDir;
}

_ControllerCtx _buildControllerCtx({
  required Directory dataDir,
  required String defaultRoot,
  required String execDir,
  required EnhancementManifest manifest,
}) {
  late _ControllerCtx holder;
  final managedStore = ManagedRuntimeStore(rootDir: defaultRoot);
  final engine = _RecordingQualityEngine(
    slots: [
      AnimeJaNaiQualityEngine.passthroughSlot,
      ...AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(
        EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf(),
      ),
    ],
  );
  final service = VelaEnhancementService(
    qualityEngine: engine,
    store: VelaEnhancementStore(
      filePath: p.join(dataDir.path, 'vela_enhancement.json'),
    ),
    managedStore: managedStore,
    overlayPath: p.join(dataDir.path, 'vela_enhancement.conf'),
    statsLogPath: p.join(dataDir.path, 'vela_aji_stats.log'),
  )..updateGpuAdapters(const [
      GpuAdapterInfo(
        description: 'NVIDIA GeForce RTX 4070 SUPER',
        vendorId: 0x10DE,
        deviceId: 0,
        driverVersion: '31.0.15.5222',
        driverDate: '2025-01-01',
        active: true,
      ),
    ]);

  final downloader = EnhancementDownloader(cacheDir: managedStore.cacheDir);
  late final VelaPlayerController controller;
  final installer = EnhancementInstallerService(
    store: managedStore,
    manifest: manifest,
    downloader: downloader,
    defaultRootDir: defaultRoot,
    executableDir: execDir,
    directoryPicker: () async => holder.pickedDir,
    extractor: _FakeExtractor(_archiveMapFor(downloader, manifest)),
    diskSpaceProbe: _RecordingDiskSpaceProbe(10 * 1024 * 1024 * 1024),
    readActiveSource: () => service.preferences.runtimeSource,
    readByorBound: () => service.preferences.hasByorRoot,
    readProxyOverride: () => service.preferences.proxyOverride,
    readManagedRuntimeRoot: () => service.preferences.managedRuntimeRoot,
    onManagedRuntimeRootChanged: (nextRoot) =>
        service.setManagedRuntimeRoot(nextRoot),
    onRootChangedRefresh: () => service.refreshAfterManagedRootChanged(),
    onInstallActivated: () =>
        controller.enhancementCoordinator.refreshAfterManagedInstall(),
    onBeforeUninstall: () =>
        controller.enhancementCoordinator.prepareForManagedUninstall(),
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

  holder = _ControllerCtx(
    controller: controller,
    service: service,
    installer: installer,
    managedStore: managedStore,
    downloader: downloader,
  );
  return holder;
}

Map<String, Map<String, List<int>>> _archiveMapFor(
  EnhancementDownloader downloader,
  EnhancementManifest manifest,
) =>
    {
      p.basename(downloader.finalArchivePath(manifest.componentById(EnhancementComponentIds.overlay)!)): {
        'animejanai/inference/aji.dll': [1],
        'animejanai/onnx/upscale.onnx': [2],
      },
      p.basename(downloader.finalArchivePath(manifest.componentById(EnhancementComponentIds.trtRuntime)!)): {
        'nvinfer_11.dll': [3],
      },
      p.basename(downloader.finalArchivePath(manifest.componentById(EnhancementComponentIds.rife)!)): {
        'animejanai/rife/rife_v4.26.onnx': [4],
      },
    };

Future<({EnhancementManifest manifest, HttpServer server})> _startManifestServer() async {
  final overlayBytes = utf8.encode('overlay-bytes');
  final trtBytes = utf8.encode('trt-bytes');
  final rifeBytes = utf8.encode('rife-bytes');
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(server.close);
  final baseUrl = 'http://${server.address.address}:${server.port}';
  final map = <String, List<int>>{
    '/overlay.7z': overlayBytes,
    '/trt.7z': trtBytes,
    '/rife.7z': rifeBytes,
  };
  server.listen((req) async {
    final bytes = map[req.uri.path];
    if (bytes == null) {
      req.response.statusCode = HttpStatus.notFound;
    } else {
      req.response.statusCode = HttpStatus.ok;
      req.response.add(bytes);
    }
    await req.response.close();
  });
  final manifest = EnhancementManifest(
    components: [
      EnhancementComponent(
        id: EnhancementComponentIds.overlay,
        fileName: 'overlay.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '3.12.5',
        sizeBytes: overlayBytes.length,
        sha256: sha256.convert(overlayBytes).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'GPL-2.0',
        metadataUrl: 'https://example.test/overlay',
        contentsNote: 'overlay',
        downloadUrl: '$baseUrl/overlay.7z',
        requiredForBase: true,
      ),
      EnhancementComponent(
        id: EnhancementComponentIds.trtRuntime,
        fileName: 'trt.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '11.4.0.106-cuda13.4',
        sizeBytes: trtBytes.length,
        sha256: sha256.convert(trtBytes).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl: 'https://example.test/trt',
        contentsNote: 'trt',
        downloadUrl: '$baseUrl/trt.7z',
        requiredForBase: true,
        archiveLayout: const EnhancementArchiveLayout(
          targetSubdir: 'animejanai/runtime/packs/trt-runtime/11.4.0.106-cuda13.4',
          verified: true,
        ),
      ),
      EnhancementComponent(
        id: EnhancementComponentIds.rife,
        fileName: 'rife.7z',
        bundleVersion: EnhancementManifest.upstreamVersion,
        componentVersion: '4.26',
        sizeBytes: rifeBytes.length,
        sha256: sha256.convert(rifeBytes).toString(),
        digestStatus: EnhancementDigestStatus.verified,
        license: 'unresolved',
        metadataUrl: 'https://example.test/rife',
        contentsNote: 'rife',
        downloadUrl: '$baseUrl/rife.7z',
        requiredForBase: false,
      ),
    ],
  );
  return (manifest: manifest, server: server);
}

class _RecordingDiskSpaceProbe implements DiskSpaceProbe {
  _RecordingDiskSpaceProbe(this.bytes);

  final int bytes;
  final List<String> queriedPaths = [];

  @override
  Future<int?> queryAvailableBytes(String directoryPath) async {
    queriedPaths.add(directoryPath);
    return bytes;
  }
}

class _FakeExtractor implements ArchiveExtractor {
  _FakeExtractor(this.filesByArchive);

  final Map<String, Map<String, List<int>>> filesByArchive;

  @override
  Future<ArchiveExtractorProbe> probe() async =>
      const ArchiveExtractorProbe(available: true, sourceLabel: 'fake-7zr');

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async {
    final map = filesByArchive[p.basename(archivePath)] ?? const {};
    return [
      for (final key in map.keys) ArchiveEntryInfo(path: key, isDirectory: false),
    ];
  }

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required DownloadCancelToken cancelToken,
    required void Function(double fraction) onProgress,
  }) async {
    final map = filesByArchive[p.basename(archivePath)] ?? const {};
    for (final entry in map.entries) {
      final out = File(p.joinAll([destinationDir, ...entry.key.split('/')]));
      await out.create(recursive: true);
      await out.writeAsBytes(entry.value);
    }
    onProgress(1.0);
  }
}

class _RecordingQualityEngine implements QualityProfileEngine {
  _RecordingQualityEngine({required List<QualitySlotSpec> slots})
      : availableSlots = slots;

  @override
  final List<QualitySlotSpec> availableSlots;
  final _slotController = StreamController<int>.broadcast();
  int _active = 0;

  @override
  int get activeSlot => _active;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _active = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 1,
    );
  }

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
  Future<void> dispose() async {
    await _slotController.close();
  }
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
  Future<void> dispose() async {
    await _windowController.close();
  }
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
        sources: const <DanmakuSourceInfo>[],
        totalMergedCount: 0,
        densityBuckets: const <DanmakuDensityBucket>[],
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
  Future<void> dispose() async {
    await _sourcesController.close();
  }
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
