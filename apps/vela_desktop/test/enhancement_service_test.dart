import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_runtime_inspector.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/managed_runtime_store.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import 'control_center_ui_test.dart' show ControlCenterFakePlayerBackend;

const String _sampleConf = '''
[global]
config_version=3
backend=TensorRT
backend_auto_fallback=yes
native=on
logging=yes
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16
chain_1_rife=yes
chain_1_rife_model=426
[slot_3]
profile_name=V3.1Sharp1 Balanced
chain_1_upscale=yes
chain_1_model_1_name=2x_AnimeJaNai_HD_V3.1Sharp1_Balanced_SPANF3_b8f64_unshuffle_fp16
[slot_5]
profile_name=RIFE 4.26 only
chain_1_rife=yes
chain_1_rife_model=426
''';

const String _confWithoutBalanced = '''
[global]
config_version=3
backend=TensorRT
backend_auto_fallback=yes
native=on
[slot_1]
profile_name=HD Upscale + RIFE 2x
chain_1_upscale=yes
chain_1_rife=yes
''';

const GpuAdapterInfo _rtx4070 = GpuAdapterInfo(
  description: 'NVIDIA GeForce RTX 4070 SUPER',
  vendorId: 0x10DE,
  deviceId: 0,
  driverVersion: '31.0.15.5222',
  driverDate: '2025-01-01',
  active: true,
);

class _RecordingQualityEngine implements QualityProfileEngine {
  _RecordingQualityEngine({required this.slots});

  final List<QualitySlotSpec> slots;
  final List<int> switchCalls = <int>[];
  final List<int> rebuildCalls = <int>[];
  final List<QualityRuntimeConfig> loadedConfigs = <QualityRuntimeConfig>[];
  final StreamController<int> _slotController =
      StreamController<int>.broadcast();
  int _activeSlot = 0;
  bool _filterAttached = true;

  /// When set, switching to this slot fails (fail-open test).
  int? failOnSlot;

  /// Seeds the active slot without recording a switch call (simulates a
  /// legacy `vela_runtime.json` resume or an OSD hand-picked slot).
  void seedActiveSlot(int slot) {
    _activeSlot = slot;
  }

  /// Seeds the mounted-filter state without touching the call logs.
  void seedFilterAttached(bool attached) {
    _filterAttached = attached;
  }

  @override
  List<QualitySlotSpec> get availableSlots => slots;

  @override
  int get activeSlot => _activeSlot;

  @override
  bool get isFilterAttached => _filterAttached;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async {
    loadedConfigs.add(config);
    return slots;
  }

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) =>
      _runSlot(slotIndex, rebuilt: false);

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      _runSlot(slotIndex, rebuilt: true);

  Future<QualitySwitchResult> _runSlot(
    int slotIndex, {
    required bool rebuilt,
  }) async {
    if (rebuilt) {
      rebuildCalls.add(slotIndex);
    } else {
      switchCalls.add(slotIndex);
    }
    if (failOnSlot != null && slotIndex == failOnSlot) {
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: 1,
        rebuiltFilterChain: rebuilt,
        errorMessage: 'boom: simulated slot failure',
      );
    }
    _activeSlot = slotIndex;
    _filterAttached = true;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 1,
      rebuiltFilterChain: rebuilt,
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

void main() {
  final createdDirs = <Directory>[];

  tearDown(() async {
    for (final dir in createdDirs) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    }
    createdDirs.clear();
  });

  Future<Directory> createByorTree({
    bool nvinfer = true,
    String conf = _sampleConf,
    Directory? location,
  }) async {
    final root = location ?? await Directory.systemTemp.createTemp('vela_service_byor_');
    createdDirs.add(root);
    final animejanai = Directory(p.join(root.path, 'animejanai'))
      ..createSync(recursive: true);
    final inference = Directory(p.join(animejanai.path, 'inference'))
      ..createSync(recursive: true);
    File(p.join(animejanai.path, 'animejanai.conf')).writeAsStringSync(conf);
    File(p.join(inference.path, 'aji.dll')).writeAsBytesSync(<int>[1, 2, 3]);
    if (nvinfer) {
      final runtime = Directory(p.join(animejanai.path, 'runtime', 'trt'))
        ..createSync(recursive: true);
      File(p.join(runtime.path, 'nvinfer_11.dll'))
          .writeAsBytesSync(<int>[0]);
    }
    final onnx = Directory(p.join(animejanai.path, 'onnx'))
      ..createSync(recursive: true);
    File(p.join(onnx.path, 'model.onnx')).writeAsBytesSync(<int>[0]);
    final rife = Directory(p.join(animejanai.path, 'rife'))
      ..createSync(recursive: true);
    File(p.join(rife.path, 'rife_v4.26.onnx')).writeAsBytesSync(<int>[0]);
    return root;
  }

  ({
    VelaEnhancementService service,
    _RecordingQualityEngine engine,
    Directory dataDir,
    String overlayPath,
    String storePath,
  })
  buildService({
    required Directory byorRoot,
    ManagedRuntimeStore? managedStore,
    bool persistToDisk = true,
    Future<void> Function()? refreshBarrier,
  }) {
    final dataDir = Directory(p.join(byorRoot.parent.path, 'vela_data_'))
      ..createSync(recursive: true);
    createdDirs.add(dataDir);
    final engine = _RecordingQualityEngine(
      slots: <QualitySlotSpec>[
        AnimeJaNaiQualityEngine.passthroughSlot,
        ...AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(_sampleConf),
      ],
    );
    final storePath = p.join(dataDir.path, 'vela_enhancement.json');
    final overlayPath = p.join(dataDir.path, 'vela_enhancement.conf');
    final service = VelaEnhancementService(
      qualityEngine: engine,
      managedStore: managedStore,
      store: VelaEnhancementStore(
        filePath: storePath,
        persistToDisk: persistToDisk,
      ),
      overlayPath: overlayPath,
      persistToDisk: persistToDisk,
      refreshBarrier: refreshBarrier,
    )..updateGpuAdapters(<GpuAdapterInfo>[_rtx4070]);
    return (
      service: service,
      engine: engine,
      dataDir: dataDir,
      overlayPath: overlayPath,
      storePath: storePath,
    );
  }

  group('VelaEnhancementService · preflight and activation', () {
    test('RIFE boolean flags match the engine and cannot hide a missing dependency', () async {
      final root = await createByorTree(conf: '''
[slot_1]
chain_1_upscale=yes
chain_1_model_1_name=model
chain_1_rife=TrUe
[slot_3]
chain_1_upscale=TRUE
chain_1_model_1_name=model
chain_1_rife=1
[slot_5]
chain_1_rife=true
chain_1_rife_model=426
''');
      final valid = await inspectEnhancementRuntime(root.path);
      expect(valid.chainOptions.map((c) => c.slotCategory), [
        EnhancementConfigurableSlot.dualEngine,
        EnhancementConfigurableSlot.upscale,
        EnhancementConfigurableSlot.interpolate,
      ]);
      final damaged = await inspectEnhancementRuntime(
        root.path,
        origin: EnhancementChainOrigin.managed,
        rifeSha256: EnhancementManifest.official.componentById(EnhancementComponentIds.rife)!.sha256,
      );
      expect(damaged.unavailableRifeSlots, {1, 5});
      expect(damaged.chainOptions.map((c) => c.sourceSlot), [3]);
    });

    for (final viaPreset in [false, true]) {
      test('RIFE alternate model missing despite valid 426, preset=$viaPreset', () async {
        final root = await createByorTree(conf: '''
[slot_3]
chain_1_upscale=yes
chain_1_model_1_name=model
[slot_5]
chain_1_rife=yes
chain_1_rife_model=426
chain_7_rife=yes
chain_7_rife_model=425
''');
        final ctx = buildService(byorRoot: root);
        final service = ctx.service;
        await service.load();
        await service.importRuntime(root.path);
        await service.setEnabled(true);
        if (viaPreset) {
          await service.setPreset(EnhancementPreset.s3RifeOnly);
          expect(ctx.engine.activeSlot, 0);
          expect(service.status.preflight.ready, isFalse);
        } else {
          expect(service.isUnavailablePhysicalSlot(5), isTrue);
          expect(service.isUnavailablePhysicalSlot(3), isFalse);
        }
        // An explicit valid binding replaces both original chains with one.
        await service.setSlotBinding(EnhancementConfigurableSlot.interpolate, 'byor:s5:chain_1');
        await service.setPreset(EnhancementPreset.s3RifeOnly);
        expect(service.isUnavailablePhysicalSlot(5), isFalse);
        expect(service.status.preflight.ready, isTrue);
        expect(ctx.engine.activeSlot, 5);
      });
    }

    test('RIFE valid BYOR 425 slot works without the optional 426 file', () async {
      final root = await createByorTree(conf: _sampleConf.replaceAll('=426', '=425'));
      final models = p.join(root.path, 'animejanai', 'rife');
      await File(p.join(models, 'rife_v4.26.onnx')).rename(p.join(models, 'rife_v4.25.onnx'));
      final ctx = buildService(byorRoot: root);
      await ctx.service.load();
      await ctx.service.importRuntime(root.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s3RifeOnly);
      expect(ctx.service.isUnavailablePhysicalSlot(5), isFalse);
      expect(ctx.service.status.preflight.ready, isTrue);
      expect(ctx.engine.activeSlot, 5);
    });

    test('RIFE 426 rejects empty files without pinning BYOR to the official model', () async {
      final tree = await createByorTree();
      final rife = File(p.join(tree.path, 'animejanai', 'rife', 'rife_v4.26.onnx'));
      expect((await inspectEnhancementRuntime(tree.path)).rife426ModelPresent, isTrue);
      await rife.writeAsBytes([]);
      expect((await inspectEnhancementRuntime(tree.path)).rife426ModelPresent, isFalse);
    });

    test('RIFE 426 damaged official component blocks only dependent chains and slots', () async {
      final data = await Directory.systemTemp.createTemp('vela_rife_component_');
      createdDirs.add(data);
      final managed = ManagedRuntimeStore(rootDir: data.path, persistToDisk: false);
      const id = 'with-rife';
      const rife = EnhancementComponentIds.rife;
      final manifest = EnhancementManifest.official;
      await managed.save(ManagedRuntimeIndex(
        schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
        activeInstallId: id,
        releases: [
          ManagedRuntimeReleaseRecord(
            installId: id,
            installedAtIso: DateTime.utc(2026).toIso8601String(),
            bundleVersion: manifest.upstreamVersion,
            componentIds: const [
              EnhancementComponentIds.overlay, EnhancementComponentIds.trtRuntime, rife,
            ],
            componentSha256s: {rife: manifest.componentById(rife)!.sha256!},
          ),
        ],
        pendingCleanupIds: const [],
      ));
      final root = await createByorTree(location: Directory(managed.activeReleasePath!));
      await File(p.join(root.path, 'animejanai', 'rife', 'rife_v4.7.onnx')).writeAsBytes([1]);
      await File(p.join(root.path, 'animejanai', 'rife', 'rife_v4.26.trt')).writeAsBytes([1]);
      final inventory = (await managed.inspectActiveRelease())!;
      expect(inventory.rife426ModelPresent, isFalse);
      expect(inventory.chainOptions.where((c) => c.usesRife), isEmpty);
      final ctx = buildService(byorRoot: data, managedStore: managed);
      final service = ctx.service;
      await service.refreshAfterManagedInstall();
      await service.setEnabled(true);
      expect(service.discoverAvailableRifeModels(), ['47']);
      for (final index in [1, 5]) {
        expect(service.isUnavailablePhysicalSlot(index), isTrue);
      }
      for (final index in [0, 3]) {
        expect(service.isUnavailablePhysicalSlot(index), isFalse);
      }
      for (final preset in [EnhancementPreset.s1UpscaleRife, EnhancementPreset.s3RifeOnly]) {
        await service.setPreset(preset);
        expect(service.status.preflight.ready, isFalse);
      }
      await service.setPreset(EnhancementPreset.s2AjiBalanced);
      expect(service.status.preflight.ready, isTrue);
      for (final model in ['426', '47']) {
        final slot = CustomEnhancementSlot(
          id: 'rife-$model',
          name: 'RIFE $model',
          chains: [CustomEnhancementChain(rife: true, rifeModel: model)],
        );
        await service.saveCustomSlot(slot);
        await service.prepareRuntimeConfig();
        expect(service.isUnavailablePhysicalSlot(service.physicalIndexForCustomSlot(slot.id)!),
            model == '426');
        await service.selectCustomSlot(slot.id);
        expect(service.status.preflight.ready, model != '426');
      }
    });

    test('defaults are disabled S0 with no runtime bound', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();

      expect(ctx.service.preferences.enabled, isFalse);
      expect(
        ctx.service.preferences.preset,
        EnhancementPreset.s0Passthrough,
      );
      expect(ctx.service.status.activation, EnhancementActivation.disabled);
      expect(ctx.service.status.runtimeRootDisplay, isEmpty);
    });

    test('import survives a process restart', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);

      final reloaded = VelaEnhancementStore(filePath: ctx.storePath);
      await reloaded.load();
      expect(reloaded.preferences.enabled, isTrue);
      expect(reloaded.preferences.preset, EnhancementPreset.s1UpscaleRife);
      expect(
        reloaded.preferences.byorRoot,
        byor.path.replaceAll('\\', '/'),
      );
    });

    test('valid runtime + S1 activates the resolved flagship slot', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);

      final enabled = await ctx.service.setEnabled(true);
      expect(enabled.activation, EnhancementActivation.ready);

      final active = await ctx.service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(active.activation, EnhancementActivation.active);
      expect(active.effectivePreset, EnhancementPreset.s1UpscaleRife);
      expect(active.resolvedSlot, 1);
      expect(active.runtimeRootDisplay, '<BYOR>');
      expect(ctx.engine.activeSlot, 1);
      expect(ctx.engine.loadedConfigs, isNotEmpty);

      final config = ctx.service.activeRuntimeConfig!;
      expect(
        config.animejanaiConfPath,
        normalizeRuntimePath(ctx.overlayPath),
      );
      expect(config.ajiDllPath, endsWith('/animejanai/inference/aji.dll'));
      expect(config.modelDir, endsWith('/animejanai/onnx'));
      expect(config.rifeModelDir, endsWith('/animejanai/rife'));
      // Stats log is Vela-owned: aji.dll appends to `stats=` on every
      // inference, so it must never dirty the (read-only) BYOR tree.
      expect(config.statsLogPath, endsWith('/vela_aji_stats.log'));
      expect(config.statsLogPath, isNot(contains('/animejanai/')));

      // Overlay enforces native-first while the BYOR conf stays byte-identical.
      final overlay = File(ctx.overlayPath).readAsStringSync();
      expect(overlay, contains('backend=TensorRT'));
      expect(overlay, contains('native=on'));
      expect(overlay, contains('backend_auto_fallback=no'));
      expect(overlay, contains('reuse_held_frames=no'));
      expect(
        File(p.join(byor.path, 'animejanai', 'animejanai.conf'))
            .readAsStringSync(),
        _sampleConf,
      );
    });

    test('legacy mixed overlay collision blocks unsafe mount and reports it', () async {
      final root = await createByorTree();
      final ctx = buildService(byorRoot: root);
      final source = File(p.join(root.path, 'animejanai', 'animejanai.conf'));
      final backend = ControlCenterFakePlayerBackend();
      final engine = AnimeJaNaiQualityEngine(backend: backend);
      addTearDown(backend.dispose);
      addTearDown(engine.dispose);
      final service = VelaEnhancementService(
        qualityEngine: engine,
        store: VelaEnhancementStore(persistToDisk: false),
        overlayPath: source.path,
        statsLogPath: p.join(ctx.dataDir.path, 'stats.log'),
      );
      final config = await service.prepareRuntimeConfig(
        fallbackConfig: QualityRuntimeConfig(
          ajiDllPath: 'aji.dll',
          animejanaiConfPath: normalizeRuntimePath(source.path),
          modelDir: 'onnx',
          rifeModelDir: 'rife',
          statsLogPath: 'original.log',
        ),
      );
      expect(config, isNull);
      expect(service.status.lastError, contains('增强配置'));
      expect(service.status.detail, contains('增强配置'));
      expect(service.status.enabled, isFalse);
      await service.refreshPreflight();
      expect(service.status.lastError, contains('增强配置'));
      expect(service.status.detail, contains('增强配置'));
      expect(service.status.detail, isNot(contains(root.path)));
      expect(await source.readAsString(), _sampleConf);
    });

    test('legacy copy failure is visible for S0 and clears on successful retry', () async {
      final root = await createByorTree();
      final ctx = buildService(byorRoot: root);
      final source = File(p.join(root.path, 'animejanai', 'animejanai.conf'));
      final backend = ControlCenterFakePlayerBackend();
      final engine = AnimeJaNaiQualityEngine(backend: backend);
      addTearDown(backend.dispose);
      addTearDown(engine.dispose);
      final blocker = await File(p.join(ctx.dataDir.path, 'blocked')).create(recursive: true);
      final store = VelaEnhancementStore(filePath: ctx.storePath);
      await store.save(EnhancementPreferences.defaults.copyWith(enabled: true));
      final service = VelaEnhancementService(
        qualityEngine: engine,
        store: store,
        overlayPath: p.join(blocker.path, 'runtime.conf'),
        statsLogPath: p.join(ctx.dataDir.path, 'stats.log'),
      );
      final config = await service.prepareRuntimeConfig(
        fallbackConfig: QualityRuntimeConfig(
          ajiDllPath: 'aji.dll',
          animejanaiConfPath: normalizeRuntimePath(source.path),
          modelDir: 'onnx',
          rifeModelDir: 'rife',
          statsLogPath: 'original.log',
        ),
      );
      expect(config, isNull);
      expect(service.status.detail, contains('增强配置'));
      await service.refreshPreflight();
      expect(service.status.activation, EnhancementActivation.blocked);
      expect(service.status.enabled, isTrue);
      expect(service.status.detail, contains('增强配置'));
      expect(service.status.detail, isNot(contains(blocker.path)));
      await blocker.delete();
      await service.refreshPreflight();
      expect(service.status.activation, EnhancementActivation.ready);
      expect(service.status.lastError, isNull);
      expect(engine.runtimeConfig, isNotNull);
      await service.setEnabled(false);
      expect(service.status.activation, EnhancementActivation.disabled);
      expect(service.status.detail, isNot(contains('增强配置')));
      expect(await source.readAsString(), _sampleConf);
    });

    for (final backend in ['DirectML', 'other', 'TeNsOrRt', '']) {
      test('legacy startup preserves backend policy ($backend)', () async {
        final original = _sampleConf
            .replaceFirst('backend=TensorRT', 'BACKEND=$backend')
            .replaceFirst('native=on', 'native=off\nreuse_held_frames=yes');
        final root = await createByorTree(conf: original);
        final ctx = buildService(byorRoot: root);
        final source = File(p.join(root.path, 'animejanai', 'animejanai.conf'));
        final fallback = QualityRuntimeConfig(
          ajiDllPath: 'aji.dll',
          animejanaiConfPath: source.path,
          modelDir: 'onnx',
          rifeModelDir: 'rife',
          statsLogPath: 'original.log',
        );
        final config = await ctx.service.prepareRuntimeConfig(fallbackConfig: fallback);
        final overlay = File(ctx.overlayPath);
        if (backend.isEmpty || backend.toLowerCase() == 'tensorrt') {
          expect(config!.animejanaiConfPath, normalizeRuntimePath(overlay.path));
          expect(await overlay.readAsString(),
              original.replaceFirst('reuse_held_frames=yes', 'reuse_held_frames=no'));
        } else {
          expect(config, same(fallback));
          expect(await overlay.exists(), isFalse);
        }
        expect(await source.readAsString(), original);
      });
    }

    test('legacy startup accounts for saved workshop RIFE before first mount', () async {
      const original = '[global]\nreuse_held_frames=yes\n[slot_1]\nchain_1_upscale=yes\n';
      final root = await createByorTree(conf: original);
      final ctx = buildService(byorRoot: root);
      await VelaEnhancementStore(filePath: ctx.storePath).save(
        EnhancementPreferences.defaults.copyWith(customSlots: const [
          CustomEnhancementSlot(
            id: 'test-rife',
            name: 'RIFE',
            chains: [CustomEnhancementChain(rife: true)],
          ),
        ]),
      );
      final source = File(p.join(root.path, 'animejanai', 'animejanai.conf'));
      final config = await ctx.service.prepareRuntimeConfig(
        fallbackConfig: QualityRuntimeConfig(
          ajiDllPath: 'aji.dll',
          animejanaiConfPath: source.path,
          modelDir: 'onnx',
          rifeModelDir: 'rife',
          statsLogPath: 'original.log',
        ),
      );
      expect(config!.animejanaiConfPath, normalizeRuntimePath(ctx.overlayPath));
      final output = await File(ctx.overlayPath).readAsString();
      expect(output, contains('reuse_held_frames=no'));
      expect(output, contains('chain_1_rife=yes'));
      expect(output, isNot(contains('backend=')));
      expect(await source.readAsString(), original);
    });

    for (final mixed in [true, false]) {
      test('legacy startup keeps its source immutable, mixed=$mixed', () async {
        final original = (mixed ? _sampleConf : _confWithoutBalanced)
            .replaceFirst('[global]', '[global]\nreuse_held_frames=yes');
        final root = await createByorTree(conf: original);
        final runtime = p.join(root.path, 'animejanai');
        final source = File(p.join(runtime, 'animejanai.conf'));
        final fallback = QualityRuntimeConfig(
          ajiDllPath: p.join(runtime, 'inference', 'aji.dll'),
          animejanaiConfPath: source.path,
          modelDir: p.join(runtime, 'onnx'),
          rifeModelDir: p.join(runtime, 'rife'),
          statsLogPath: p.join(runtime, 'original.log'),
        );
        final data = await Directory.systemTemp.createTemp('vela_legacy_data_');
        createdDirs.add(data);
        final overlay = File(p.join(data.path, 'overlay.conf'));
        final backend = ControlCenterFakePlayerBackend();
        final engine = AnimeJaNaiQualityEngine(backend: backend);
        addTearDown(backend.dispose);
        addTearDown(engine.dispose);
        final service = VelaEnhancementService(
          qualityEngine: engine,
          store: VelaEnhancementStore(persistToDisk: false),
          overlayPath: overlay.path,
          statsLogPath: p.join(data.path, 'stats.log'),
        );
        final coordinator = EnhancementCoordinator(
          qualityEngine: engine,
          playerBackend: backend,
          enhancementService: service,
          readMediaSession: () => (generation: 1, item: null, visible: false),
          applyHwdecPolicy: () async {},
          restoreHwdecPolicy: () async {},
          prepareManualSwitch: () async {},
          persistWatchProgress: () async {},
          enforceSpeedLock: ({bool announce = false}) {},
          setStatusMessage: (_) {},
          publishToast: (_, {String? subtitle, VelaToastKind? kind, Duration? duration}) {},
        )..attach();
        addTearDown(coordinator.dispose);
        await coordinator.initialize(fallback, [_rtx4070]);
        if (mixed) {
          expect(engine.runtimeConfig!.animejanaiConfPath, normalizeRuntimePath(overlay.path));
          expect(engine.runtimeConfig!.modelDir, fallback.modelDir);
          expect(engine.runtimeConfig!.rifeModelDir, fallback.rifeModelDir);
          expect(await overlay.readAsString(), contains('reuse_held_frames=no'));
          await service.updateGlobalEngineOverrides(
            const GlobalEngineOverrides(reuseHeldFrames: true),
          );
          expect(await overlay.readAsString(), contains('reuse_held_frames=yes'));
          await service.updateGlobalEngineOverrides(GlobalEngineOverrides.defaults);
          expect(await overlay.readAsString(), contains('reuse_held_frames=no'));
          expect(await overlay.readAsString(), contains('backend_auto_fallback=yes'));
        } else {
          expect(engine.runtimeConfig, same(fallback));
          expect(await overlay.exists(), isFalse);
        }
        expect(await source.readAsString(), original);
        expect(fallback.animejanaiConfPath, source.path);
      });
    }

    test('prepareRuntimeConfig returns null until a runtime is bound', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      expect(await ctx.service.prepareRuntimeConfig(), isNull);

      await ctx.service.importRuntime(byor.path);
      final config = await ctx.service.prepareRuntimeConfig();
      expect(config, isNotNull);
      expect(
        config!.animejanaiConfPath,
        normalizeRuntimePath(ctx.overlayPath),
      );
    });

    test('missing nvinfer_11.dll fails open to S0 with a structured item',
        () async {
      final byor = await createByorTree(nvinfer: false);
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      final status = await ctx.service.setEnabled(true);

      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(
        status.preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.nvinferMissing),
      );
      expect(ctx.engine.switchCalls.last, 0);
      expect(ctx.engine.activeSlot, 0);
    });

    test('a failed slot switch fails open to S0 and keeps lastError', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      ctx.engine.failOnSlot = 1;
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);

      final status = await ctx.service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.lastError, contains('boom'));
      expect(ctx.engine.rebuildCalls, contains(1));
      expect(ctx.engine.switchCalls.last, 0);
      expect(ctx.engine.activeSlot, 0);
    });

    test('missing S2 balanced slot blocks with presetSlotMissing', () async {
      final byor = await createByorTree(conf: _confWithoutBalanced);
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);

      final status = await ctx.service.setPreset(
        EnhancementPreset.s2AjiBalanced,
      );
      expect(status.activation, EnhancementActivation.blocked);
      expect(
        status.preflight.blockingItems.map((item) => item.id),
        contains(EnhancementCheckId.presetSlotMissing),
      );
      expect(ctx.engine.activeSlot, 0);
    });

    test('removeRuntime clears the binding and restores S0', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(ctx.engine.activeSlot, 1);

      final removed = await ctx.service.removeRuntime();
      expect(ctx.service.preferences.byorRoot, isEmpty);
      expect(
        ctx.service.preferences.preset,
        EnhancementPreset.s0Passthrough,
      );
      expect(removed.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(removed.activation, EnhancementActivation.ready);
      expect(ctx.engine.activeSlot, 0);
      expect(File(ctx.overlayPath).existsSync(), isFalse);
      expect(
        File(p.join(byor.path, 'animejanai', 'animejanai.conf')).existsSync(),
        isTrue,
      );
    });

    test('disabling enhancement converges to S0', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(ctx.engine.activeSlot, 1);

      final disabled = await ctx.service.setEnabled(false);
      expect(disabled.activation, EnhancementActivation.disabled);
      expect(disabled.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(ctx.engine.activeSlot, 0);
    });

    test('persistToDisk=false keeps everything in memory', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor, persistToDisk: false);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      final status = await ctx.service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );

      expect(status.activation, EnhancementActivation.active);
      expect(ctx.service.preferences.byorRoot, isNotEmpty);
      expect(File(ctx.overlayPath).existsSync(), isFalse);
      expect(File(ctx.storePath).existsSync(), isFalse);
    });
  });

  group('VelaEnhancementService · source envelope', () {
    test('4K / 60 fps bypasses to S0 with the exact passthrough message',
        () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);

      final bypassed = await ctx.service.handleMediaOpened(
        width: 3840,
        height: 2160,
        fps: 60,
      );
      expect(bypassed.activation, EnhancementActivation.bypassed);
      expect(bypassed.bypassReason, EnhancementBypassReason.sourceOutOfRange);
      expect(bypassed.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(bypassed.resolvedSlot, 0);
      expect(bypassed.detail, EnhancementStatus.sourceOutOfRangeMessage);
      expect(bypassed.headline, EnhancementStatus.sourceOutOfRangeMessage);
      expect(ctx.engine.activeSlot, 0);
    });

    test('541p–1080p at 31.0 fps stays active, 31.1 fps bypasses', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);

      final boundary = await ctx.service.handleMediaOpened(
        width: 960,
        height: 540,
        fps: 31,
      );
      expect(boundary.activation, EnhancementActivation.active);
      expect(ctx.engine.activeSlot, 1);

      final overFps = await ctx.service.handleMediaOpened(
        width: 960,
        height: 540,
        fps: 31.1,
      );
      expect(overFps.activation, EnhancementActivation.bypassed);
      expect(ctx.engine.activeSlot, 0);
    });

    test('out-of-range episode re-activates on the next in-range source',
        () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);

      await ctx.service.handleMediaOpened(
        width: 3840,
        height: 2160,
        fps: 60,
      );
      final back = await ctx.service.handleMediaOpened(
        width: 1920,
        height: 1080,
        fps: 23.976,
      );
      expect(back.activation, EnhancementActivation.active);
      expect(ctx.engine.activeSlot, 1);
    });

    test('unknown metadata never bypasses early', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);

      final unknown = await ctx.service.handleMediaOpened(
        width: 0,
        height: 0,
        fps: 0,
      );
      expect(unknown.activation, isNot(EnhancementActivation.bypassed));
      expect(unknown.activation, EnhancementActivation.active);
      expect(ctx.engine.activeSlot, 1);
    });

    test('handleMediaClosed clears the bypass envelope', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      await ctx.service.handleMediaOpened(
        width: 3840,
        height: 2160,
        fps: 60,
      );

      final closed = await ctx.service.handleMediaClosed();
      expect(closed.isBypassed, isFalse);
      expect(closed.activation, EnhancementActivation.active);
      // The engine stays parked on S0 until the next open re-activates S1.
      expect(ctx.engine.activeSlot, 0);
    });
  });

  group('VelaEnhancementService · log fail-open and redaction', () {
    test('No Chains Activated logs fail open to S0 exactly once', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      await ctx.service.handleMediaOpened(
        width: 1920,
        height: 1080,
        fps: 23.976,
      );
      final callsBefore = ctx.engine.switchCalls.length;

      final entry = BackendLogEntry(
        level: BackendLogLevel.warn,
        prefix: 'aji',
        message: '[aji] No Chains Activated (slot 1)',
        timestamp: DateTime.now(),
      );
      final status = await ctx.service.handleBackendLog(entry);
      expect(status.activation, EnhancementActivation.blocked);
      expect(status.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(status.lastError, contains('No Chains Activated'));
      expect(ctx.engine.activeSlot, 0);
      expect(ctx.engine.switchCalls.length, callsBefore + 1);

      await ctx.service.handleBackendLog(entry);
      expect(ctx.engine.switchCalls.length, callsBefore + 1);
    });

    test('unrelated logs never change the enhancement state', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      await ctx.service.handleMediaOpened(
        width: 1920,
        height: 1080,
        fps: 23.976,
      );
      final before = ctx.service.status;

      final status = await ctx.service.handleBackendLog(
        BackendLogEntry(
          level: BackendLogLevel.info,
          prefix: 'vf',
          message: 'Disabling filter aji because it has failed',
          timestamp: DateTime.now(),
        ),
      );
      expect(status.activation, before.activation);
    });

    test('sanitizeForDiagnostics hides the BYOR root in both separators',
        () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);

      final raw = ctx.service.preferences.byorRoot;
      final forward = ctx.service.sanitizeForDiagnostics(
        'vf=@aji:lib=$raw/animejanai/inference/aji.dll',
      );
      final backslash = ctx.service.sanitizeForDiagnostics(
        r'path=' + raw.replaceAll('/', r'\') + r'\animejanai\onnx',
      );

      expect(forward, contains('<BYOR>'));
      expect(forward.toLowerCase(), isNot(contains(raw.toLowerCase())));
      expect(backslash, contains('<BYOR>'));
      expect(
        backslash.toLowerCase(),
        isNot(contains(raw.replaceAll('/', r'\').toLowerCase())),
      );
    });

    test('full activation keeps the BYOR tree byte-identical', () async {
      final byor = await createByorTree();
      Map<String, List<int>> snapshot() {
        final map = <String, List<int>>{};
        for (final entity in byor.listSync(recursive: true)) {
          if (entity is File) {
            map[entity.path] = entity.readAsBytesSync();
          }
        }
        return map;
      }

      final before = snapshot();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(ctx.service.status.activation, EnhancementActivation.active);
      final after = snapshot();

      expect(after.keys.toSet(), before.keys.toSet());
      for (final entry in before.entries) {
        expect(after[entry.key], entry.value);
      }
    });
  });

  group('VelaEnhancementService · fencing and passive refresh', () {
    test('stale refresh after removeRuntime cannot rewrite overlay or switch',
        () async {
      final byor = await createByorTree();
      final barrier = Completer<void>();
      final ctx = buildService(
        byorRoot: byor,
        refreshBarrier: () => barrier.future,
      );
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(File(ctx.overlayPath).existsSync(), isTrue);
      expect(ctx.engine.activeSlot, 1);

      // Hold a refresh in flight before it can inspect/write anything.
      final refreshFuture = ctx.service.refreshPreflight();
      await Future<void>.delayed(Duration.zero);
      final removed = await ctx.service.removeRuntime();
      expect(removed.effectivePreset, EnhancementPreset.s0Passthrough);
      expect(ctx.service.preferences.byorRoot, isEmpty);
      expect(File(ctx.overlayPath).existsSync(), isFalse);
      expect(ctx.engine.activeSlot, 0);
      final callsAfterRemove = List<int>.of(ctx.engine.switchCalls);

      barrier.complete();
      final report = await refreshFuture;

      // The stale refresh must neither recreate the overlay nor switch back.
      expect(File(ctx.overlayPath).existsSync(), isFalse);
      expect(ctx.engine.switchCalls, callsAfterRemove);
      expect(ctx.engine.activeSlot, 0);
      expect(ctx.service.status.isActive, isFalse);
      expect(report.ready, isTrue);
    });

    test('passive refresh never resets a legacy slot while disabled', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      // Simulate a legacy `vela_runtime.json` resume / OSD-picked slot.
      ctx.engine.seedActiveSlot(1);
      await ctx.service.load();

      final opened = await ctx.service.handleMediaOpened(
        width: 1920,
        height: 1080,
        fps: 23.976,
      );
      expect(opened.activation, EnhancementActivation.disabled);
      expect(ctx.engine.activeSlot, 1);
      expect(ctx.engine.switchCalls, isEmpty);

      final report = await ctx.service.refreshPreflight();
      expect(report.ready, isTrue);
      expect(ctx.engine.activeSlot, 1);
      expect(ctx.engine.switchCalls, isEmpty);
    });

    test('overlay path is normalized to forward slashes', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      final windowsStyleOverlay = p.join(
        ctx.dataDir.path,
        'native',
        'vela_enhancement.conf',
      );
      expect(
        windowsStyleOverlay.contains('\\'),
        isTrue,
        reason: 'Windows p.join must produce a backslash path for this test',
      );
      final engine = _RecordingQualityEngine(
        slots: <QualitySlotSpec>[
          AnimeJaNaiQualityEngine.passthroughSlot,
          ...AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(_sampleConf),
        ],
      );
      final service = VelaEnhancementService(
        qualityEngine: engine,
        store: VelaEnhancementStore(
          filePath: p.join(ctx.dataDir.path, 'explicit-overlay.json'),
        ),
        overlayPath: windowsStyleOverlay,
      )..updateGpuAdapters(<GpuAdapterInfo>[_rtx4070]);

      await service.load();
      await service.importRuntime(byor.path);
      await service.setEnabled(true);
      final status = await service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );

      expect(status.activation, EnhancementActivation.active);
      final confPath = service.activeRuntimeConfig!.animejanaiConfPath;
      expect(confPath.contains('\\'), isFalse);
      expect(confPath, normalizeRuntimePath(windowsStyleOverlay));
      expect(File(windowsStyleOverlay).existsSync(), isTrue);
    });

    test('late No Chains Activated after bypass or close is ignored', () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      final entry = BackendLogEntry(
        level: BackendLogLevel.warn,
        prefix: 'aji',
        message: '[aji] No Chains Activated (slot 1)',
        timestamp: DateTime.now(),
      );

      final bypassed = await ctx.service.handleMediaOpened(
        width: 3840,
        height: 2160,
        fps: 60,
      );
      expect(bypassed.isBypassed, isTrue);
      final callsAfterBypass = List<int>.of(ctx.engine.switchCalls);
      final afterBypass = await ctx.service.handleBackendLog(entry);
      expect(afterBypass.isBypassed, isTrue);
      expect(afterBypass.activation, EnhancementActivation.bypassed);
      expect(ctx.engine.switchCalls, callsAfterBypass);

      await ctx.service.handleMediaClosed();
      final callsAfterClose = List<int>.of(ctx.engine.switchCalls);
      final afterClose = await ctx.service.handleBackendLog(entry);
      expect(afterClose.activation, isNot(EnhancementActivation.blocked));
      expect(afterClose.lastError, isNull);
      expect(ctx.engine.switchCalls, callsAfterClose);
    });
  });

  group('VelaEnhancementService · runtime signature rebuild', () {
    test('legacy mounted filter rebuilds once, then slot switches reuse it',
        () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      // Startup mounted the legacy `vela_runtime.json` chain: attached, but
      // this service never prepared nor mounted its own config.
      expect(ctx.engine.isFilterAttached, isTrue);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      await ctx.service.setEnabled(true);

      final first = await ctx.service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(first.activation, EnhancementActivation.active);
      expect(ctx.engine.rebuildCalls, <int>[1]);
      expect(ctx.engine.switchCalls.last, 0); // explicit enable → S0
      expect(ctx.engine.activeSlot, 1);

      final second = await ctx.service.setPreset(
        EnhancementPreset.s2AjiBalanced,
      );
      expect(second.activation, EnhancementActivation.active);
      // Same runtime signature: a plain slot command is enough.
      expect(ctx.engine.rebuildCalls, <int>[1]);
      expect(ctx.engine.switchCalls.last, 3);
      expect(ctx.engine.activeSlot, 3);
    });

    test('second BYOR and re-import after remove both rebuild the chain',
        () async {
      final byorA = await createByorTree();
      final byorB = await createByorTree();
      final ctx = buildService(byorRoot: byorA);
      await ctx.service.load();
      await ctx.service.importRuntime(byorA.path);
      await ctx.service.setEnabled(true);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(ctx.engine.rebuildCalls, <int>[1]);

      // Switching to a different BYOR root changes every config path.
      await ctx.service.importRuntime(byorB.path);
      expect(ctx.engine.rebuildCalls, <int>[1, 1]);
      expect(ctx.engine.activeSlot, 1);

      // Remove clears the mounted/prepared signatures; a later re-import must
      // rebuild instead of trusting the stale chain.
      await ctx.service.removeRuntime();
      expect(ctx.engine.activeSlot, 0);
      await ctx.service.importRuntime(byorA.path);
      await ctx.service.setPreset(EnhancementPreset.s1UpscaleRife);
      expect(ctx.engine.rebuildCalls, <int>[1, 1, 1]);
      expect(ctx.engine.activeSlot, 1);
    });

    test('prepared startup config activates with a plain slot switch',
        () async {
      final byor = await createByorTree();
      final ctx = buildService(byorRoot: byor);
      await ctx.service.load();
      await ctx.service.importRuntime(byor.path);
      final prepared = await ctx.service.prepareRuntimeConfig();
      expect(prepared, isNotNull);
      expect(ctx.engine.isFilterAttached, isTrue);

      await ctx.service.setEnabled(true);
      final status = await ctx.service.setPreset(
        EnhancementPreset.s1UpscaleRife,
      );
      expect(status.activation, EnhancementActivation.active);
      // The engine already holds this exact prepared config: no rebuild.
      expect(ctx.engine.rebuildCalls, isEmpty);
      expect(ctx.engine.switchCalls.last, 1);
      expect(ctx.engine.activeSlot, 1);
    });
  });
}
