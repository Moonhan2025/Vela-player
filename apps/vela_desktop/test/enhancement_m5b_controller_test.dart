import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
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

const VelaRuntimeConfig _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const List<GpuAdapterInfo> _gpuAdapters = <GpuAdapterInfo>[
  GpuAdapterInfo(
    description: 'NVIDIA GeForce RTX 4070 SUPER',
    vendorId: 0x10DE,
    deviceId: 0,
    driverVersion: '31.0.15.5222',
    driverDate: '2025-01-01',
    active: true,
  ),
];

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_m5b_ctrl_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<Directory> createByorTree() async {
    final root = Directory(p.join(tempDir.path, 'byor'))
      ..createSync(recursive: true);
    final animejanai = Directory(p.join(root.path, 'animejanai'))
      ..createSync(recursive: true);
    final inference = Directory(p.join(animejanai.path, 'inference'))
      ..createSync(recursive: true);
    File(p.join(animejanai.path, 'animejanai.conf')).writeAsStringSync(
      EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf(),
    );
    File(p.join(inference.path, 'aji.dll')).writeAsBytesSync(<int>[1]);
    final runtime = Directory(p.join(animejanai.path, 'runtime', 'trt'))
      ..createSync(recursive: true);
    File(p.join(runtime.path, 'nvinfer_11.dll')).writeAsBytesSync(<int>[0]);
    final onnx = Directory(p.join(animejanai.path, 'onnx'))
      ..createSync(recursive: true);
    File(p.join(onnx.path, 'model.onnx')).writeAsBytesSync(<int>[0]);
    final rife = Directory(p.join(animejanai.path, 'rife'))
      ..createSync(recursive: true);
    File(p.join(rife.path, 'rife_v4.26.onnx')).writeAsBytesSync(<int>[0]);
    return root;
  }

  Future<({EnhancementManifest manifest, HttpServer server})>
  startManifestServer() async {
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
      components: <EnhancementComponent>[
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
            targetSubdir:
                'animejanai/runtime/packs/trt-runtime/11.4.0.106-cuda13.4',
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

  ({
    VelaPlayerController controller,
    VelaEnhancementService service,
    EnhancementInstallerService installer,
    _RecordingQualityEngine engine,
    ManagedRuntimeStore managedStore,
  })
  buildWiredController({
    required Directory dataDir,
    required EnhancementManifest manifest,
    String? byorPath,
    _FakePlayerBackend? backend,
  }) {
    final managedStore = ManagedRuntimeStore(
      rootDir: p.join(dataDir.path, 'enhancement_runtime'),
    );
    final engine = _RecordingQualityEngine(
      slots: <QualitySlotSpec>[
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
      directoryPicker: byorPath == null ? null : () async => byorPath,
    )..updateGpuAdapters(_gpuAdapters);

    final downloader = EnhancementDownloader(cacheDir: managedStore.cacheDir);
    final extractor = _FakeArchiveExtractor(
      filesByArchive: <String, Map<String, List<int>>>{
        p.basename(
          downloader.finalArchivePath(
            manifest.componentById(EnhancementComponentIds.overlay)!,
          ),
        ): <String, List<int>>{
          'animejanai/inference/aji.dll': <int>[1],
          'animejanai/onnx/upscale.onnx': <int>[2],
        },
        p.basename(
          downloader.finalArchivePath(
            manifest.componentById(EnhancementComponentIds.trtRuntime)!,
          ),
        ): <String, List<int>>{
          'nvinfer_11.dll': <int>[3],
        },
        p.basename(
          downloader.finalArchivePath(
            manifest.componentById(EnhancementComponentIds.rife)!,
          ),
        ): <String, List<int>>{
          'animejanai/rife/rife_v4.26.onnx': <int>[4],
        },
      },
    );

    final installer = EnhancementInstallerService(
      store: managedStore,
      manifest: manifest,
      extractor: extractor,
      diskSpaceProbe: _FakeDiskSpaceProbe(10 * 1024 * 1024 * 1024),
      readActiveSource: () => service.preferences.runtimeSource,
      readByorBound: () => service.preferences.hasByorRoot,
      readProxyOverride: () => service.preferences.proxyOverride,
      onInstallActivated: () async {
        await service.refreshAfterManagedInstall();
      },
      onBeforeUninstall: () async {
        await service.prepareForManagedUninstall();
      },
    );

    final media = _FakeMediaSourceProvider();
    final controller = VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: backend ?? _FakePlayerBackend(),
      qualityEngine: engine,
      danmakuPipeline: _FakeDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      enhancementService: service,
      enhancementInstaller: installer,
    );
    return (
      controller: controller,
      service: service,
      installer: installer,
      engine: engine,
      managedStore: managedStore,
    );
  }

  test(
      'enhancementDownloadState and managedRuntimeState updates trigger ZERO notifyListeners() calls',
      () async {
    final byor = await createByorTree();
    final dataDir = Directory(p.join(tempDir.path, 'data_zero_notify'))
      ..createSync(recursive: true);
    final srv = await startManifestServer();
    final ctx = buildWiredController(
      dataDir: dataDir,
      manifest: srv.manifest,
      byorPath: byor.path,
    );
    addTearDown(() {
      ctx.controller.dispose();
      ctx.installer.dispose();
    });

    await ctx.controller.initialize();
    await ctx.controller.importEnhancementRuntime();

    var notifications = 0;
    ctx.controller.addListener(() => notifications++);

    final downloadEvents = <EnhancementDownloadPhase>[];
    ctx.controller.enhancementDownloadState.addListener(
      () => downloadEvents.add(ctx.controller.enhancementDownloadState.value.phase),
    );
    final runtimeEvents = <ManagedRuntimeStateKind>[];
    ctx.controller.managedRuntimeState.addListener(
      () => runtimeEvents.add(ctx.controller.managedRuntimeState.value.kind),
    );

    await ctx.controller.startManagedRuntimeInstall(includeRife: false);
    await ctx.controller.installManagedRifeAddon();
    await ctx.controller.switchEnhancementRuntimeSource(
      EnhancementRuntimeSource.byor,
    );
    await ctx.controller.switchEnhancementRuntimeSource(
      EnhancementRuntimeSource.managed,
    );
    await ctx.controller.setEnhancementProxyOverride(
      'http://user:pass@10.0.0.2:7890',
    );
    await ctx.controller.clearEnhancementDownloadCache();
    await ctx.controller.uninstallManagedRuntime();

    expect(downloadEvents, contains(EnhancementDownloadPhase.downloading));
    expect(downloadEvents, contains(EnhancementDownloadPhase.completed));
    expect(runtimeEvents, contains(ManagedRuntimeStateKind.installedBaseOnly));
    expect(runtimeEvents, contains(ManagedRuntimeStateKind.installedFull));
    expect(runtimeEvents, contains(ManagedRuntimeStateKind.notInstalled));
    // CRITICAL R1 assertion: ValueNotifier updates NEVER trigger notifyListeners().
    expect(notifications, 0);
  });

  for (final mode in ['missing TRT', 'unsupported GPU', 'trial GPU', 'ready']) {
    test('bound S2 global preflight and manual commands ($mode)', () async {
      final byor = await createByorTree();
      final data = await Directory(p.join(tempDir.path, 'settings')).create();
      final server = await startManifestServer();
      if (mode == 'missing TRT') {
        await File(p.join(byor.path, 'animejanai', 'runtime', 'trt', 'nvinfer_11.dll')).delete();
      }
      await VelaEnhancementStore(filePath: p.join(data.path, 'vela_enhancement.json')).save(
        EnhancementPreferences.defaults.copyWith(
          byorRoot: byor.path, runtimeSource: EnhancementRuntimeSource.byor,
          enabled: true, preset: EnhancementPreset.s2AjiBalanced,
        ),
      );
      final ctx = buildWiredController(
        dataDir: data, manifest: server.manifest, byorPath: byor.path,
        backend: _FakePlayerBackend()..properties.addAll({
          'width': '1920', 'height': '1080', 'container-fps': '24',
        }),
      );
      addTearDown(() {
        ctx.controller.dispose();
        ctx.installer.dispose();
      });
      if (mode.endsWith('GPU')) {
        final trial = mode == 'trial GPU';
        ctx.service.updateGpuAdapters([GpuAdapterInfo(
          description: trial ? 'NVIDIA GeForce RTX 3060' : 'Intel UHD Graphics',
          vendorId: trial ? 0x10DE : 0x8086, deviceId: 0,
          driverVersion: '31.0.15.5222', driverDate: '2025-01-01', active: true,
        )]);
      }
      await ctx.controller.initialize();
      final status = await ctx.service.handleMediaOpened(width: 1920, height: 1080, fps: 24);
      final blocked = mode == 'missing TRT' || mode == 'unsupported GPU';
      expect(status.runtimeSource, EnhancementRuntimeSource.byor);
      expect(ctx.service.physicalIndexForPreset(EnhancementPreset.s2AjiBalanced), 2);
      expect(status.preflight.blockingItems.map((item) => item.id), [
        if (mode == 'missing TRT') EnhancementCheckId.nvinferMissing,
        if (mode == 'unsupported GPU') EnhancementCheckId.gpuUnsupported,
      ]);
      if (mode == 'trial GPU') {
        expect(status.preflight.warnings.map((item) => item.id), contains(EnhancementCheckId.gpuTryRun));
      }
      expect(ctx.engine.activeSlot, blocked ? 0 : 2);
      if (blocked) {
        expect([...ctx.engine.switchCalls, ...ctx.engine.rebuildCalls], everyElement(0));
      }
      await ctx.controller.switchQualitySlot(0);
      expect(ctx.engine.activeSlot, 0);
      ctx.engine.switchCalls.clear();
      // Observe the current command boundary, not a successful GPU activation.
      await ctx.controller.switchQualitySlot(2);
      await ctx.controller.switchQualitySlot(0);
      expect(ctx.engine.switchCalls, [2, 0]);
    });
  }

  test('verified rejections affect workshop models, custom slots and explicit chains', () async {
    final dataDir = Directory(p.join(tempDir.path, 'managed_rejection'))
      ..createSync(recursive: true);
    final srv = await startManifestServer();
    final ctx = buildWiredController(dataDir: dataDir, manifest: srv.manifest);
    addTearDown(() {
      ctx.controller.dispose();
      ctx.installer.dispose();
    });
    await ctx.controller.initialize();
    await ctx.controller.startManagedRuntimeInstall(includeRife: true);
    final release = ctx.managedStore.activeReleasePath!;
    final models = p.join(release, 'animejanai', 'onnx');
    final model = EnhancementDownloadPolicy.defaultUpscaleModelName;
    const old = EnhancementDownloadPolicy.previousUpscaleModelName;
    for (final name in [model, old]) {
      await File(p.join(models, '$name.onnx')).writeAsBytes([1]);
    }
    await ctx.service.refreshAfterManagedInstall();
    await ctx.service.setEnabled(true);
    const slot = EnhancementConfigurableSlot.upscale;
    const id = 'managed:s2:chain_1';
    await ctx.service.setSlotBinding(slot, id);
    final clone = (await ctx.service.cloneToCustomSlot(
      fromBuiltInPreset: EnhancementPreset.s2AjiBalanced,
    ))!;
    final record = ctx.managedStore.index.activeRelease!;
    final official = EnhancementManifest.official;
    Future<void> verifyComponents(Iterable<String> components) =>
        ctx.managedStore.save(ManagedRuntimeIndex(
      schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
      activeInstallId: record.installId,
      releases: [
        ManagedRuntimeReleaseRecord(
          installId: record.installId,
          installedAtIso: record.installedAtIso,
          bundleVersion: official.upstreamVersion,
          componentIds: record.componentIds,
          componentSha256s: {
            ...record.componentSha256s,
            for (final key in components) key: official.componentById(key)!.sha256!,
          },
        ),
      ],
      pendingCleanupIds: const [],
    ));
    // An invalid optional component must not disable a healthy pure upscale chain.
    await verifyComponents([EnhancementComponentIds.rife]);
    await ctx.service.refreshAfterManagedInstall();
    final damaged = await ctx.installer.refreshState();
    expect(damaged.kind, ManagedRuntimeStateKind.corrupted);
    expect(damaged.hasBase, isTrue);
    expect(damaged.hasRife, isFalse);
    await ctx.controller.switchQualitySlot(2);
    expect(ctx.engine.activeSlot, 2);
    for (final index in [1, 3]) {
      await ctx.controller.switchQualitySlot(index);
      expect(ctx.engine.activeSlot, 2);
      await ctx.controller.enhancementCoordinator.switchQualitySlot(index, shortcut: false);
      expect(ctx.engine.activeSlot, 2);
    }
    await ctx.controller.switchQualitySlot(0);
    await verifyComponents(record.componentIds);
    await ctx.service.refreshAfterManagedInstall();
    final choices = ctx.service.discoverAvailableUpscaleModels();
    expect(choices, isNot(contains(model)));
    expect(choices, isNot(contains(old)));
    expect(choices, contains('upscale'));
    await ctx.service.setPreset(EnhancementPreset.s2AjiBalanced);
    expect(ctx.service.preferences.slotBindings.optionIdFor(slot), id);
    expect(ctx.service.status.preflight.ready, isFalse);
    expect(ctx.engine.activeSlot, 0);
    for (final shortcut in [true, false]) {
      await ctx.controller.enhancementCoordinator.switchQualitySlot(2, shortcut: shortcut);
      expect(ctx.engine.activeSlot, 0, reason: 'rejected bound model shortcut=$shortcut');
    }
    await ctx.service.setSlotBinding(slot, null);
    for (final index in [1, 2]) {
      await ctx.controller.switchQualitySlot(index);
      expect(ctx.engine.activeSlot, 0, reason: 'rejected standard models S$index');
    }
    await ctx.controller.switchQualitySlot(3);
    // This fixture reidentifies all three fake archives as official, so its
    // synthetic RIFE model is rejected just like the two upscale models.
    expect(ctx.engine.activeSlot, 0);
    await ctx.controller.switchQualitySlot(0);
    expect(ctx.engine.activeSlot, 0);
    await ctx.service.selectCustomSlot(clone.id);
    expect(ctx.service.status.preflight.ready, isFalse);
    expect(ctx.engine.activeSlot, 0);
    final physical = ctx.service.physicalIndexForCustomSlot(clone.id)!;
    final result = await ctx.controller.enhancementCoordinator.switchEngineSlot(physical);
    expect(result?.succeeded, isFalse);
    expect(ctx.engine.activeSlot, 0);
  });

  test('managed P/P plays and clones P/B but an explicit S2 binding keeps P', () async {
    final dataDir = Directory(p.join(tempDir.path, 'managed_clone'))
      ..createSync(recursive: true);
    final srv = await startManifestServer();
    final ctx = buildWiredController(dataDir: dataDir, manifest: srv.manifest);
    addTearDown(() {
      ctx.controller.dispose();
      ctx.installer.dispose();
    });
    await ctx.controller.initialize();
    await ctx.controller.startManagedRuntimeInstall(includeRife: true);
    final release = p.join(ctx.managedStore.activeReleasePath!, 'animejanai');
    const performance = EnhancementDownloadPolicy.performanceModelName;
    const balanced = EnhancementDownloadPolicy.balancedModelName;
    for (final model in [performance, balanced]) {
      await File(p.join(release, 'onnx', '$model.onnx')).writeAsBytes([1]);
    }
    final file = File(p.join(release, 'animejanai.conf'));
    final current = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
    final prior = current.replaceAll('V3.1 Balanced', 'V3.1 Performance')
        .replaceAll(balanced, performance);
    await file.writeAsString(prior);
    await ctx.service.refreshAfterManagedInstall();
    await ctx.controller.setEnhancementEnabled(true);
    await ctx.controller.setEnhancementPreset(EnhancementPreset.s2AjiBalanced);
    final overlay = File(p.join(dataDir.path, 'vela_enhancement.conf'));
    expect(await overlay.readAsString(), stringContainsInOrder([
      '[slot_1]', performance, '[slot_2]', balanced, '[slot_3]',
    ]));
    for (final (preset, model) in [
      (EnhancementPreset.s1UpscaleRife, performance),
      (EnhancementPreset.s2AjiBalanced, balanced),
    ]) {
      final clone = await ctx.service.cloneToCustomSlot(fromBuiltInPreset: preset);
      expect(clone!.chains.single.modelNames, [model]);
    }
    const slot = EnhancementConfigurableSlot.upscale;
    await ctx.service.setSlotBinding(slot, 'managed:s2:chain_1');
    final rebound = await ctx.service.cloneToCustomSlot(
      fromBuiltInPreset: EnhancementPreset.s2AjiBalanced,
    );
    expect(rebound!.chains.single.modelNames, [performance]);
    expect(ctx.service.preferences.customSlots[1].chains.single.modelNames, [balanced]);
    expect(await file.readAsString(), prior);
  });

  test(
      'managed install, RIFE add-on, source switch, and uninstall rebuild @aji cleanly and redact diagnostics',
      () async {
    final byor = await createByorTree();
    final dataDir = Directory(p.join(tempDir.path, 'data_active'))
      ..createSync(recursive: true);
    final srv = await startManifestServer();
    final ctx = buildWiredController(
      dataDir: dataDir,
      manifest: srv.manifest,
      byorPath: byor.path,
    );
    addTearDown(() {
      ctx.controller.dispose();
      ctx.installer.dispose();
    });

    await ctx.controller.initialize();
    await ctx.controller.importEnhancementRuntime();
    await ctx.controller.setEnhancementEnabled(true);
    await ctx.controller.setEnhancementPreset(EnhancementPreset.s2AjiBalanced);
    expect(
      ctx.controller.enhancementStatus.value.runtimeSource,
      EnhancementRuntimeSource.byor,
    );
    expect(ctx.engine.activeSlot, 2);

    await ctx.controller.startManagedRuntimeInstall(includeRife: false);
    expect(
      ctx.controller.managedRuntimeState.value.kind,
      ManagedRuntimeStateKind.installedBaseOnly,
    );
    expect(
      ctx.controller.enhancementStatus.value.runtimeSource,
      EnhancementRuntimeSource.managed,
    );
    expect(
      ctx.controller.enhancementStatus.value.runtimeRootDisplay,
      '${VelaDataDir.current().displayPath}\\enhancement_runtime',
    );
    // Installing managed runtime switched from BYOR to managed -> rebuilt @aji.
    expect(ctx.engine.rebuildCalls.length, greaterThanOrEqualTo(2));

    await ctx.controller.installManagedRifeAddon();
    expect(
      ctx.controller.managedRuntimeState.value.kind,
      ManagedRuntimeStateKind.installedFull,
    );

    await ctx.controller.switchEnhancementRuntimeSource(
      EnhancementRuntimeSource.byor,
    );
    expect(
      ctx.controller.enhancementStatus.value.runtimeSource,
      EnhancementRuntimeSource.byor,
    );
    expect(
      ctx.controller.managedRuntimeState.value.activeSource,
      EnhancementRuntimeSource.byor,
    );

    await ctx.controller.switchEnhancementRuntimeSource(
      EnhancementRuntimeSource.managed,
    );
    expect(
      ctx.controller.enhancementStatus.value.runtimeSource,
      EnhancementRuntimeSource.managed,
    );

    await ctx.controller.setEnhancementProxyOverride(
      'http://user:pass@10.0.0.2:7890',
    );
    final report = ctx.controller.formatDiagnosticsReport(120);
    expect(report, contains('enhancementSource: managed'));
    expect(report, contains('enhancementProxyMode:'));
    expect(report, isNot(contains('10.0.0.2')));
    expect(report, isNot(contains('pass')));
    expect(
      report.toLowerCase(),
      isNot(contains(ctx.managedStore.rootDir.toLowerCase())),
    );

    await ctx.controller.uninstallManagedRuntime();
    expect(
      ctx.controller.managedRuntimeState.value.kind,
      ManagedRuntimeStateKind.notInstalled,
    );
    expect(
      ctx.controller.enhancementStatus.value.runtimeSource,
      EnhancementRuntimeSource.none,
    );
    expect(ctx.engine.activeSlot, 0);
  });
}

class _FakeDiskSpaceProbe implements DiskSpaceProbe {
  _FakeDiskSpaceProbe(this.availableBytes);
  final int? availableBytes;

  @override
  Future<int?> queryAvailableBytes(String directoryPath) async =>
      availableBytes;
}

class _FakeArchiveExtractor implements ArchiveExtractor {
  _FakeArchiveExtractor({required this.filesByArchive});
  final Map<String, Map<String, List<int>>> filesByArchive;

  @override
  Future<ArchiveExtractorProbe> probe() async => const ArchiveExtractorProbe(
    available: true,
    executablePath: 'tools/7zr.exe',
    sourceLabel: '内置 7zr.exe',
  );

  @override
  Future<List<ArchiveEntryInfo>> listEntries(String archivePath) async =>
      const <ArchiveEntryInfo>[];

  @override
  Future<void> extract({
    required String archivePath,
    required String destinationDir,
    required void Function(double fraction) onProgress,
    required DownloadCancelToken cancelToken,
  }) async {
    onProgress(0.5);
    final files =
        filesByArchive[p.basename(archivePath)] ?? const <String, List<int>>{};
    for (final entry in files.entries) {
      final out = File(p.join(destinationDir, entry.key));
      await out.parent.create(recursive: true);
      await out.writeAsBytes(entry.value);
    }
    onProgress(1.0);
  }
}

class _RecordingQualityEngine implements QualityProfileEngine {
  _RecordingQualityEngine({required this.slots});

  final List<QualitySlotSpec> slots;
  final List<int> switchCalls = <int>[];
  final List<int> rebuildCalls = <int>[];
  final StreamController<int> _slotController =
      StreamController<int>.broadcast();
  int _activeSlot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => slots;

  @override
  int get activeSlot => _activeSlot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      slots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    switchCalls.add(slotIndex);
    if (_activeSlot != slotIndex) {
      _activeSlot = slotIndex;
      _slotController.add(slotIndex);
    }
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 1,
    );
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) async {
    rebuildCalls.add(slotIndex);
    if (_activeSlot != slotIndex) {
      _activeSlot = slotIndex;
      _slotController.add(slotIndex);
    }
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 1,
      rebuiltFilterChain: true,
    );
  }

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

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final StreamController<WindowStateSnapshot> _controller =
      StreamController<WindowStateSnapshot>.broadcast();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => const WindowStateSnapshot();

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 1234;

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

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend() : surfaceHost = _FakeSurfaceHost();

  final properties = <String, String>{};

  @override
  final NativeVideoSurfaceHost surfaceHost;
  final StreamController<PlaybackState> _stateController =
      StreamController<PlaybackState>.broadcast();
  final StreamController<PlaybackTelemetry> _telemetryController =
      StreamController<PlaybackTelemetry>.broadcast();
  final StreamController<BackendLogEntry> _logController =
      StreamController<BackendLogEntry>.broadcast();

  @override
  PlaybackState get currentState => const PlaybackState();

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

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
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => properties[name];

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final StreamController<List<DanmakuSourceInfo>> _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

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

class _FakeMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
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
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
