import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_conf_overlay.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';

import 'control_center_ui_test.dart';

const _pure = CustomEnhancementSlot(
  id: 'pure',
  name: 'Pure',
  postProcess: MpvPostProcessConfig(sharpen: 1.0),
);
const _ai = CustomEnhancementSlot(
  id: 'ai',
  name: 'AI',
  chains: [
    CustomEnhancementChain(upscale: true, modelNames: ['WorkshopModel']),
  ],
  postProcess: MpvPostProcessConfig(sharpen: 1.5),
  speedPolicy: CustomSlotSpeedPolicy.allowSpeed,
);

const _noRuntime = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'no',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('global changes rebuild a mounted filter at the same slot on load', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-global-');
    addTearDown(() => root.delete(recursive: true));
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    addTearDown(backend.dispose);
    addTearDown(engine.dispose);
    final runtime = await Directory(p.join(root.path, 'runtime')).create();
    final dll = await File(p.join(runtime.path, 'aji.dll')).create();
    final conf = File(p.join(runtime.path, 'animejanai.conf'));
    const profile = '[slot_1]\nprofile_name=RIFE\nchain_1_rife=yes\n';
    await conf.writeAsString('[global]\nreuse_held_frames=yes\n$profile');
    final config = QualityRuntimeConfig(
      ajiDllPath: dll.path,
      animejanaiConfPath: conf.path,
      modelDir: '',
      rifeModelDir: '',
      statsLogPath: '',
    );
    await engine.loadProfile(config);
    await engine.attachInitialFilter(initialSlot: 1);
    backend.vfWrites.clear();

    await conf.writeAsString('[global]\nreuse_held_frames=no\n$profile');
    await engine.loadProfile(config);

    expect(engine.activeSlot, 1);
    expect(backend.vfWrites, ['', contains('@aji:animejanai')]);

    backend.vfWrites.clear();
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: VelaEnhancementStore(persistToDisk: false),
      overlayPath: p.join(root.path, 'userdata', 'overlay.conf'),
      statsLogPath: p.join(root.path, 'userdata', 'stats.log'),
    );
    await service.updateGlobalEngineOverrides(const GlobalEngineOverrides(logging: true));
    expect(backend.vfWrites, ['', contains('overlay.conf')]);
    expect(await conf.readAsString(), '[global]\nreuse_held_frames=no\n$profile');
  });

  test('shortcut slot 4 selects a pure slot without runtime, decoder lock or speed lock', () async {
    final (controller, backend) = await _pureController();
    await controller.switchQualitySlot(4);
    await controller.setRate(2.0);

    expect(controller.activeSlotSpec.customSlotId, _pure.id);
    expect(controller.enhancementCoordinator.requiresHwdecLock, isFalse);
    expect(controller.speedLocked, isFalse);
    expect(backend.properties['sharpen'], '1.0');
    expect(backend.rates.last, 2.0);
    expect(backend.vfWrites, isEmpty);
  });

  test('AI selection without a runtime stays blocked at passthrough', () async {
    final (controller, backend) = await _pureController();
    await controller.saveCustomSlot(_ai);
    await controller.selectCustomSlot(_ai.id);

    expect(controller.activeSlot, 0);
    expect(controller.activeCustomSlotIdNotifier.value, isNull);
    expect(controller.enhancementStatus.value.activation, EnhancementActivation.blocked);
    expect(backend.vfWrites, isEmpty);
  });

  test('legacy runtime builds and activates custom AI slots without global overrides', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-legacy-');
    addTearDown(() => root.delete(recursive: true));
    final runtime = await Directory(p.join(root.path, 'runtime')).create();
    final conf = File(p.join(runtime.path, 'animejanai.conf'));
    await conf.writeAsString('[slot_1]\nprofile_name=RIFE\nchain_1_rife=yes\n');
    final configFile = File(p.join(root.path, VelaRuntimeConfig.fileName));
    await configFile.writeAsString(jsonEncode({
      'ajiRuntimeRoot': runtime.path,
      'animejanaiConfPath': conf.path,
      'defaultHwdec': 'no',
    }));
    final config = VelaRuntimeConfig.load(
      resolvedExecutable: p.join(root.path, 'vela.exe'),
      workingDirectory: root.path,
    );
    await File(config.ajiDllPath).create(recursive: true);
    final sourceBytes = await conf.readAsBytes();
    final configBytes = await configFile.readAsBytes();
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final store = VelaEnhancementStore(persistToDisk: false);
    await store.save(EnhancementPreferences.defaults.copyWith(
      runtimeSource: EnhancementRuntimeSource.byor,
    ));
    final overlay = File(p.join(root.path, 'userdata', 'overlay.conf'));
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: store,
      overlayPath: overlay.path,
      statsLogPath: p.join(overlay.parent.path, 'stats.log'),
    );
    final controller = await _initializePlayer(
      backend, engine, service, runtimeConfig: config,
    );
    await controller.saveCustomSlot(_ai);

    expect(await overlay.exists(), isTrue, reason: 'Saving an AI slot builds the legacy overlay');
    final content = await overlay.readAsString();
    expect(content, contains('# vela-custom-slot=ai'));
    expect(content, contains('chain_1_model_1_name=WorkshopModel'));
    expect(service.physicalIndexForCustomSlot(_ai.id), 2);
    await controller.openMediaItem(
      const MediaItem(id: 'ep', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode', locator: 'episode.mkv'),
      showToast: false,
    );
    await controller.selectCustomSlot(_ai.id);
    expect(engine.activeSlot, 2);
    expect(controller.activeSlotSpec.customSlotId, _ai.id);
    expect(backend.properties['sharpen'], '1.5');
    expect(controller.enhancementStatus.value.preflight.ready, isTrue);

    await controller.switchQualitySlot(0);
    expect(engine.activeSlot, 0);
    backend.vfWrites.clear();
    backend.commands.clear();
    await controller.switchQualitySlot(4);
    expect(engine.activeSlot, 2);
    expect(controller.activeCustomSlotIdNotifier.value, _ai.id);
    expect(backend.commands, contains(equals(['vf-command', 'aji', 'slot', '2'])));
    expect(backend.vfWrites, isEmpty);

    await controller.deleteCustomSlot(_ai.id);
    expect(engine.activeSlot, 0);
    expect(service.physicalIndexForCustomSlot(_ai.id), isNull);
    expect(await overlay.readAsString(), isNot(contains('# vela-custom-slot=ai')));
    expect(await conf.readAsBytes(), sourceBytes);
    expect(await configFile.readAsBytes(), configBytes);
  });

  test('workshop effects survive a missing DLL when accepting a lighter slot', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-drop-');
    addTearDown(() => root.delete(recursive: true));
    final runtime = await Directory(p.join(root.path, 'runtime')).create();
    final conf = File(p.join(runtime.path, 'animejanai.conf'));
    await conf.writeAsString('[slot_1]\nprofile_name=RIFE\nchain_1_rife=yes\n');
    await File(p.join(root.path, VelaRuntimeConfig.fileName)).writeAsString(jsonEncode({
      'ajiRuntimeRoot': runtime.path,
      'animejanaiConfPath': conf.path,
      'defaultHwdec': 'no',
    }));
    final config = VelaRuntimeConfig.load(
      resolvedExecutable: p.join(root.path, 'vela.exe'),
      workingDirectory: root.path,
    );
    final dll = await File(config.ajiDllPath).create(recursive: true);
    final backend = _SampledWorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: VelaEnhancementStore(persistToDisk: false),
      overlayPath: p.join(root.path, 'user', 'overlay.conf'),
      statsLogPath: p.join(root.path, 'user', 'stats.log'),
    );
    final controller = await _initializePlayer(backend, engine, service, runtimeConfig: config);
    await controller.saveCustomSlot(_ai.copyWith(chains: const [
      CustomEnhancementChain(upscale: true, modelNames: ['WorkshopModel'], rife: true),
    ]));
    await controller.openMediaItem(
      const MediaItem(id: 'ep', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode', locator: 'episode.mkv'),
      showToast: false,
    );
    await controller.selectCustomSlot(_ai.id);
    expect(backend.properties['sharpen'], '1.5');
    final slot = engine.activeSlot;
    for (var i = 0; i <= 4; i++) {
      backend.states.add(backend.currentState.copyWith(position: Duration(milliseconds: i * 500)));
      await pumpEventQueue();
      backend.samples.add(PlaybackTelemetry(frameDropCount: i * 12));
      await pumpEventQueue();
    }
    final choose = controller.activeToast!.actions.singleWhere((a) => a.label == '仅补帧');
    await dll.delete();
    await engine.loadProfile(engine.runtimeConfig!);
    choose.onPressed();
    await controller.enhancementCoordinator.pendingManualSwitch;
    expect(engine.activeSlot, slot);
    expect(backend.properties['sharpen'], '1.5');
    expect(controller.activeCustomSlotIdNotifier.value, _ai.id);
    expect(controller.activeToast!.title, contains('无法切换画质'));
  });

  test('a persisted experimental slot still requires explicit selection after restart', () async {
    final (controller, backend) = await _pureController(experimentalSelected: true);
    expect(controller.activeSlot, 0);
    expect(backend.properties['sharpen'], '0.35');
    await controller.selectCustomSlot('pure');
    expect(controller.activeCustomSlotIdNotifier.value, 'pure');
  });

  test('a slow AI metadata probe cannot overtake a newer pure slot selection', () async {
    final (controller, backend) = await _pureController();
    await controller.saveCustomSlot(_ai);
    await controller.openMediaItem(
      const MediaItem(id: 'ep', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode', locator: 'episode.mkv'),
      showToast: false,
    );
    final reading = Completer<void>();
    final release = Completer<void>();
    backend.waitForWidth = () {
      if (!reading.isCompleted) reading.complete();
      return release.future;
    };
    final first = controller.selectCustomSlot('ai');
    await reading.future;
    final second = controller.selectCustomSlot('pure');
    await pumpEventQueue();
    release.complete();
    await Future.wait([first, second]);

    expect(controller.activeCustomSlotIdNotifier.value, 'pure');
    expect(backend.properties['sharpen'], '1.0');
  });

  test('compare restores the post-processing baseline and deletion cancels restore', () async {
    final (controller, backend) = await _pureController();
    await controller.openMediaItem(
      const MediaItem(id: 'ep', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode', locator: 'episode.mkv'),
      showToast: false,
    );
    await controller.switchQualitySlot(4);
    controller.handleHoldCompareKeyDown();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(backend.properties['sharpen'], '0.35');
    await controller.deleteCustomSlot(_pure.id);
    controller.handleHoldCompareKeyUp();
    await pumpEventQueue();

    expect(controller.activeSlot, 0);
    expect(backend.properties['sharpen'], '0.35');
  });

  test('changing slots during compare never reapplies the previous custom slot', () async {
    final (controller, backend) = await _pureController();
    await controller.saveCustomSlot(const CustomEnhancementSlot(
      id: 'other', name: 'Other', postProcess: MpvPostProcessConfig(sharpen: 2.0),
    ));
    await controller.openMediaItem(
      const MediaItem(id: 'ep', providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: 'Episode', locator: 'episode.mkv'),
      showToast: false,
    );
    await controller.switchQualitySlot(4);
    controller.handleHoldCompareKeyDown();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    expect(backend.properties['sharpen'], '0.35');
    backend.sharpenWrites.clear();
    await controller.switchQualitySlot(5);
    controller.handleHoldCompareKeyUp();
    await Future<void>.delayed(const Duration(milliseconds: 450));

    expect(backend.sharpenWrites, isNot(contains('1.0')));
    expect(backend.properties['sharpen'], '2.0');
    expect(controller.activeCustomSlotIdNotifier.value, 'other');
  });

  test('overlay skips occupied and reserved indices and exposes custom metadata', () async {
    const source = '''
[global]
backend=DirectML
backend_auto_fallback=yes
native=off
logging=yes
[slot_2]
profile_name=Reserved
[slot_4]
profile_name=Empty but occupied
''';
    final overlay = await EnhancementConfOverlay.build(
      sourceConfPath: 'source.conf',
      sourceContent: source,
      overlayPath: 'overlay.conf',
      customSlots: [_pure, _ai.copyWith(isExperimental: true)],
      targets: const {
        EnhancementConfigurableSlot.dualEngine: 1,
        EnhancementConfigurableSlot.interpolate: 3,
      },
      globalEngineOverrides: const GlobalEngineOverrides(logging: false),
      persistToDisk: false,
    );
    expect(overlay.customSlotPhysicalIndices, {'ai': 5});
    expect(overlay.content, contains('logging=no'));
    expect(overlay.content, contains('backend=TensorRT'));
    expect(overlay.content, contains('native=on'));
    expect(overlay.content, contains('backend_auto_fallback=no'));
    final spec = AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(overlay.content).single;
    expect(spec.customSlotId, 'ai');
    expect(spec.isExperimental, isTrue);
    expect(spec.speedPolicy, CustomSlotSpeedPolicy.allowSpeed);
  });

  test('blocked storage keeps session selection and global overrides usable', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-session-');
    addTearDown(() => root.delete(recursive: true));
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final path = p.join(root.path, 'settings.json');
    final store = VelaEnhancementStore(filePath: path);
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: store,
      persistToDisk: false,
    );
    final controller = await _initializePlayer(backend, engine, service);
    await controller.saveCustomSlot(_pure);
    final original = await File(path).readAsBytes();
    await Directory('$path.tmp').create();
    await controller.selectCustomSlot(_pure.id);
    expect(controller.activeCustomSlotIdNotifier.value, _pure.id);
    await controller.updateGlobalEngineOverrides(const GlobalEngineOverrides(logging: false));
    expect(store.preferences.globalEngineOverrides.logging, isFalse);
    expect(await File(path).readAsBytes(), original);
  });

  test('failed fifth slot stays out of memory and quota until saved', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-fail-');
    addTearDown(() => root.delete(recursive: true));
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final path = p.join(root.path, 'settings.json');
    final store = VelaEnhancementStore(filePath: path);
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: store,
      persistToDisk: false,
    );
    final controller = await _initializePlayer(backend, engine, service);
    const ids = ['one', 'two', 'three', 'four'];
    for (final id in ids) {
      await controller.saveCustomSlot(CustomEnhancementSlot(id: id, name: id));
    }
    final original = await File(path).readAsBytes();
    final blocked = await Directory('$path.tmp').create();
    const five = CustomEnhancementSlot(id: 'five', name: 'Five');
    await expectLater(controller.saveCustomSlot(five), throwsStateError);
    expect(store.preferences.customSlots.map((s) => s.id), ids);
    expect(service.preferences.customSlots.map((s) => s.id), ids);
    expect(controller.customSlotsNotifier.value.map((s) => s.id), ids);
    expect(await File(path).readAsBytes(), original);
    final failed = VelaEnhancementStore(filePath: path);
    await failed.load();
    expect(failed.preferences.customSlots.map((s) => s.id), ids);

    await blocked.delete();
    await controller.saveCustomSlot(five);
    await expectLater(controller.saveCustomSlot(
      const CustomEnhancementSlot(id: 'six', name: 'Six'),
    ), throwsStateError);
    final saved = VelaEnhancementStore(filePath: path);
    await saved.load();
    expect(saved.preferences.customSlots.map((s) => s.id), [...ids, 'five']);
  });

  test('workshop mutations keep order, quota and the selected slot in schema 3', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-crud-');
    addTearDown(() => root.delete(recursive: true));
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final settingsPath = p.join(root.path, 'settings.json');
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: VelaEnhancementStore(filePath: settingsPath),
      persistToDisk: false,
    );
    final controller = await _initializePlayer(backend, engine, service);
    await controller.saveCustomSlot(_pure);
    final copy = (await controller.cloneToCustomSlot(fromCustomSlotId: _pure.id))!;
    final original = (await controller.cloneToCustomSlot(
      fromBuiltInPreset: EnhancementPreset.s0Passthrough,
    ))!;
    expect(copy.name, 'Pure (副本)');
    expect(copy.id, isNot(_pure.id));
    expect(original.isPurePostProcess, isTrue);
    await controller.reorderCustomSlots(0, 3);
    await controller.switchQualitySlot(6);
    expect(controller.activeCustomSlotIdNotifier.value, _pure.id);
    await controller.saveCustomSlot(_pure.copyWith(
      postProcess: const MpvPostProcessConfig(sharpen: 0.75),
    ));
    expect(backend.properties['sharpen'], '0.75');

    for (final id in ['four', 'five']) {
      await controller.saveCustomSlot(CustomEnhancementSlot(id: id, name: id));
    }
    await expectLater(controller.saveCustomSlot(
      const CustomEnhancementSlot(id: 'six', name: 'Six'),
    ), throwsStateError);
    final reloaded = VelaEnhancementStore(filePath: settingsPath);
    await reloaded.load();
    expect(reloaded.preferences.customSlots.map((slot) => slot.id),
      [copy.id, original.id, _pure.id, 'four', 'five']);
    expect(reloaded.preferences.activeCustomSlotId, _pure.id);

    await controller.deleteCustomSlot(_pure.id);
    expect(controller.activeSlot, 0);
    expect(backend.properties['sharpen'], '0.35');
    final afterDelete = VelaEnhancementStore(filePath: settingsPath);
    await afterDelete.load();
    expect(afterDelete.preferences.activeCustomSlotId, isNull);
    expect(afterDelete.preferences.preset, EnhancementPreset.s0Passthrough);
  });

  test('custom AI applies, falls back at 4K, and heals after an unlocked filter error', () async {
    final root = await Directory.systemTemp.createTemp('vela-workshop-ai-');
    addTearDown(() => root.delete(recursive: true));
    final runtime = Directory(p.join(root.path, 'byor', 'animejanai'));
    Future<File> fixture(String relative, String content) async {
      final file = File(p.join(runtime.path, relative));
      await file.parent.create(recursive: true);
      return file.writeAsString(content);
    }
    final conf = await fixture('animejanai.conf', '''
[global]
config_version=3
backend=DirectML
native=off
backend_auto_fallback=yes
''');
    final source = await conf.readAsBytes();
    await fixture('inference/aji.dll', 'fixture');
    await fixture('runtime/nvinfer_11.dll', 'fixture');
    await fixture('onnx/WorkshopModel.onnx', 'fixture');
    await fixture('rife/rife_v4.26.onnx', 'fixture');
    final backend = _WorkshopBackend();
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final store = _PausedEditStore(p.join(root.path, 'settings.json'));
    await store.save(EnhancementPreferences.defaults.copyWith(
      byorRoot: runtime.parent.path,
      runtimeSource: EnhancementRuntimeSource.byor,
      customSlots: [_ai],
    ));
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: store,
      overlayPath: p.join(root.path, 'overlay.conf'),
      statsLogPath: p.join(root.path, 'stats.log'),
    );
    service.updateGpuAdapters(const [GpuAdapterInfo(
      description: 'NVIDIA GeForce RTX 4070',
      vendorId: 0x10DE, deviceId: 0, driverVersion: '1', driverDate: '', active: true,
    )]);
    final controller = await _initializePlayer(backend, engine, service);
    expect(controller.discoverAvailableUpscaleModels(), ['WorkshopModel']);
    expect(controller.discoverAvailableRifeModels(), ['426']);
    Future<void> openEpisode(String name) => controller.openMediaItem(
      MediaItem(id: name, providerId: 'fake', kind: MediaSourceKind.localFile,
        displayTitle: name, locator: '$name.mkv'),
      showToast: false,
    );
    backend.properties.addAll({'width': '1920', 'height': '1080', 'container-fps': '24'});
    await openEpisode('first');
    await controller.selectCustomSlot('ai');
    expect(controller.activeCustomSlotIdNotifier.value, 'ai');
    expect(backend.properties['sharpen'], '1.5');
    expect(controller.speedLocked, isFalse);
    expect(controller.enhancementCoordinator.requiresHwdecLock, isTrue);

    backend.vfWrites.clear();
    await controller.updateGlobalEngineOverrides(const GlobalEngineOverrides(
      reuseHeldFrames: false,
    ));
    expect(controller.activeCustomSlotIdNotifier.value, 'ai');
    expect(backend.vfWrites, ['', contains('@aji:animejanai')]);
    expect(await File(service.overlayConfPath).readAsString(), contains('reuse_held_frames=no'));
    expect(await conf.readAsBytes(), source);

    backend.properties.addAll({'width': '3840', 'height': '2160'});
    await openEpisode('second');
    expect(controller.activeSlot, 0);
    expect(controller.enhancementStatus.value.isBypassed, isTrue);
    expect(backend.properties['sharpen'], '0.35');
    expect(backend.properties['glsl-shaders'], '');

    await controller.saveCustomSlot(_ai.copyWith(unlockRangeEnvelope: true));
    expect(controller.activeCustomSlotIdNotifier.value, 'ai');
    final restored = Completer<void>();
    backend.onPropertyWrite = () {
      if (!restored.isCompleted &&
          backend.properties['sharpen'] == '0.35' &&
          backend.properties['glsl-shaders'] == '') {
        restored.complete();
      }
    };
    backend.logs.add(BackendLogEntry(
      level: BackendLogLevel.error, prefix: 'vf',
      message: 'Disabling filter aji because it has failed',
      timestamp: DateTime.now(),
    ));
    await restored.future.timeout(const Duration(seconds: 5));
    backend.onPropertyWrite = null;
    expect(controller.activeSlot, 0);
    expect(backend.properties['sharpen'], '0.35');
    expect(backend.properties['glsl-shaders'], '');
    await controller.selectCustomSlot('ai');
    expect(controller.activeCustomSlotIdNotifier.value, 'ai');

    // An older edit may commit, but must not unlock a newer filter failure.
    expect(engine.activeSlot, isNot(0));
    store.pause = true;
    final edit = service.saveCustomSlot(_pure);
    await store.entered.future;
    await service.handleCustomFilterFailure();
    expect(engine.activeSlot, 0);
    store.resume.complete();
    await edit;
    expect(service.preferences.customSlots.map((s) => s.id), ['ai', 'pure']);
    await service.refreshPreflight();
    expect(engine.activeSlot, 0);
  });
}

class _PausedEditStore extends VelaEnhancementStore {
  _PausedEditStore(String path) : super(filePath: path);
  bool pause = false;
  final entered = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<void> saveWorkshop(EnhancementPreferences preferences) async {
    if (pause) {
      entered.complete();
      await resume.future;
    }
    await super.saveWorkshop(preferences);
  }
}

Future<(VelaPlayerController, _WorkshopBackend)> _pureController({
  bool experimentalSelected = false,
}) async {
  final backend = _WorkshopBackend();
  final engine = AnimeJaNaiQualityEngine(backend: backend);
  final store = VelaEnhancementStore(persistToDisk: false);
  await store.save(EnhancementPreferences.defaults.copyWith(
    customSlots: [_pure.copyWith(isExperimental: experimentalSelected)],
    activeCustomSlotId: experimentalSelected ? _pure.id : null,
  ));
  final service = VelaEnhancementService(
    qualityEngine: engine,
    store: store,
    persistToDisk: false,
  );
  final controller = await _initializePlayer(backend, engine, service);
  return (controller, backend);
}

Future<VelaPlayerController> _initializePlayer(
  _WorkshopBackend backend,
  AnimeJaNaiQualityEngine engine,
  VelaEnhancementService service, {
  VelaRuntimeConfig runtimeConfig = _noRuntime,
}) async {
  final media = ControlCenterFakeMediaProvider();
  final controller = VelaPlayerController(
    runtimeConfig: runtimeConfig,
    playerBackend: backend,
    qualityEngine: engine,
    enhancementService: service,
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
  );
  addTearDown(controller.dispose);
  await controller.initialize();
  return controller;
}

class _SampledWorkshopBackend extends _WorkshopBackend {
  final states = StreamController<PlaybackState>.broadcast();
  final samples = StreamController<PlaybackTelemetry>.broadcast();

  @override
  Stream<PlaybackState> get stateStream => states.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => samples.stream;

  @override
  Future<void> dispose() async {
    await states.close();
    await samples.close();
    await super.dispose();
  }
}

class _WorkshopBackend extends ControlCenterFakePlayerBackend {
  final logs = StreamController<BackendLogEntry>.broadcast();
  final properties = <String, String>{'sharpen': '0.35'};
  final vfWrites = <String>[];
  final commands = <List<String>>[];
  final sharpenWrites = <String>[];
  final rates = <double>[];
  Future<void> Function()? waitForWidth;
  void Function()? onPropertyWrite;

  @override
  Stream<BackendLogEntry> get logStream => logs.stream;

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'width') await waitForWidth?.call();
    return properties[name];
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
    if (name == 'vf') vfWrites.add(value);
    if (name == 'sharpen') sharpenWrites.add(value);
    onPropertyWrite?.call();
  }

  @override
  Future<void> setRate(double rate) async {
    rates.add(rate);
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {
    commands.add(command);
  }

  @override
  Future<void> dispose() async {
    await logs.close();
    await super.dispose();
  }
}
