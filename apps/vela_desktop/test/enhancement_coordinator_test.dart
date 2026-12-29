import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/gpu_compat.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

void main() {
  EnhancementCoordinator setupCoordinator(
    VelaEnhancementService service,
    _RapidEngine engine, {
    int height = 1080,
    _TestPlayerBackend? backend,
  }) {
    const item = MediaItem(
      id: 'ep', providerId: 'test', kind: MediaSourceKind.localFile,
      displayTitle: 'Episode', locator: 'ep.mkv',
    );
    final coordinator = EnhancementCoordinator(
      qualityEngine: engine,
      playerBackend: backend ?? _TestPlayerBackend((name) async =>
        {'width': '1920', 'height': '$height', 'container-fps': '24'}[name]),
      enhancementService: service,
      readMediaSession: () => (generation: 1, item: item, visible: true),
      applyHwdecPolicy: () async {},
      restoreHwdecPolicy: () async {},
      prepareManualSwitch: () async {},
      persistWatchProgress: () async {},
      enforceSpeedLock: ({bool announce = false}) {},
      setStatusMessage: (_) {},
      publishToast: (_, {String? subtitle, VelaToastKind? kind, Duration? duration}) {},
    );
    addTearDown(engine.dispose);
    if (service is _UnknownRangeService) addTearDown(service.dispose);
    addTearDown(coordinator.dispose);
    return coordinator;
  }

  test('source reads overlap and a superseded series switch never publishes', () async {
    final started = <String>[];
    final width = Completer<String?>();
    final backend = _TestPlayerBackend((key) async {
      started.add(key);
      if (key == 'width') return width.future;
      return {'height': '1080', 'container-fps': '24'}[key];
    });
    final engine = _RapidEngine();
    final coordinator = setupCoordinator(_UnknownRangeService(), engine, backend: backend);
    final pending = coordinator.applySeriesSlotOverride('1', 1);
    await Future<void>.delayed(Duration.zero);
    final beforeWidth = started.toList();
    await coordinator.applySeriesSlotOverride(null, 1, applyNow: false);
    width.complete('1920');
    await pending;
    expect(engine.calls, isEmpty);
    expect(beforeWidth, containsAll(['width', 'height', 'container-fps']));
  });

  for (final viaPanel in [true, false]) {
    test('late series range retry cannot override manual passthrough (panel=$viaPanel)', () async {
      final backend = _TestPlayerBackend(null);
      final engine = _RapidEngine()..completeSwitch();
      final service = _UnknownRangeService()..finishPanel.complete();
      final coordinator = setupCoordinator(service, engine, backend: backend);
      await coordinator.applySeriesSlotOverride('1', 1);
      if (viaPanel) {
        await coordinator.setEnhancementEnabled(false);
      } else {
        await coordinator.switchQualitySlot(0);
      }
      expect(engine.activeSlot, 0);
      backend.properties.addAll({'width': '1920', 'height': '1080', 'container-fps': '24'});
      await Future<void>.delayed(const Duration(milliseconds: 750));
      expect(engine.activeSlot, 0);
    });
  }

  test('series preset wins over the global workshop slot on compare release', () async {
    const global = CustomEnhancementSlot(id: 'global', name: 'Global');
    final service = _UnknownRangeService()
      ..preferences = EnhancementPreferences.defaults.copyWith(
        customSlots: [global], activeCustomSlotId: global.id,
      );
    final engine = _RapidEngine()..completeSwitch();
    final coordinator = setupCoordinator(service, engine);
    await coordinator.applySeriesSlotOverride('1', 1);
    expect(engine.activeSlot, 1);
    await coordinator.compareWithOriginal();
    expect(engine.activeSlot, 0);
    await coordinator.restoreAfterCompare(1);
    expect(engine.activeSlot, 1);
    expect(service.preferences.activeCustomSlotId, global.id);
  });

  test('manual preset clears series postprocessing without rewriting the scheme', () async {
    const custom = CustomEnhancementSlot(
      id: 'pure', name: 'Pure', postProcess: MpvPostProcessConfig(sharpen: 1.5),
    );
    final service = _UnknownRangeService()
      ..preferences = EnhancementPreferences.defaults.copyWith(customSlots: [custom]);
    final backend = _TestPlayerBackend(null)..properties['sharpen'] = '0.35';
    final coordinator = setupCoordinator(service, _RapidEngine()..completeSwitch(), backend: backend);
    await coordinator.applySeriesSlotOverride(custom.id, 1);
    await coordinator.switchQualitySlot(1);
    expect(backend.properties['sharpen'], '0.35');
    expect(service.preferences.customSlots.single.id, custom.id);
  });

  test('series pure postprocessing resets its label on explicit original', () async {
    const custom = CustomEnhancementSlot(
      id: 'pure', name: 'Pure', postProcess: MpvPostProcessConfig(sharpen: 1.5),
    );
    final service = _UnknownRangeService()
      ..preferences = EnhancementPreferences.defaults.copyWith(customSlots: [custom]);
    final backend = _TestPlayerBackend(null)..properties['sharpen'] = '0.35';
    final coordinator = setupCoordinator(service, _RapidEngine(), backend: backend);
    await coordinator.applySeriesSlotOverride(custom.id, 1);
    expect(coordinator.activeCustomSlotIdNotifier.value, custom.id);
    await coordinator.applySeriesSlotOverride('0', 1);
    expect(backend.properties['sharpen'], '0.35');
    expect(coordinator.activeCustomSlotIdNotifier.value, isNull);
  });

  for (final fail in [true, false]) {
    test('series AI postprocessing waits for slot confirmation (fail=$fail)', () async {
      const custom = CustomEnhancementSlot(
        id: 'series', name: 'Series',
        chains: [CustomEnhancementChain(upscale: true, modelNames: ['TestModel'])],
        postProcess: MpvPostProcessConfig(sharpen: 1.5),
      );
      final service = _UnknownRangeService()
        ..preferences = EnhancementPreferences.defaults.copyWith(customSlots: [custom]);
      final backend = _TestPlayerBackend(null)
        ..properties.addAll({'width': '1920', 'height': '1080',
          'container-fps': '24', 'sharpen': '0.35'});
      final engine = _RapidEngine()..reject = fail;
      final coordinator = setupCoordinator(service, engine, backend: backend);
      final switched = coordinator.applySeriesSlotOverride(custom.id, 1);
      await engine.switchStarted.future;
      final pending = backend.properties['sharpen'];
      engine.completeSwitch();
      await switched;
      expect(backend.properties['sharpen'], fail ? '0.35' : '1.5');
      expect(pending, '0.35');
      expect(coordinator.activeCustomSlotIdNotifier.value, fail ? isNull : custom.id);
      if (!fail) {
        coordinator.attach();
        engine..current = 0..isFilterFailed = true;
        engine.slots.add(0);
        await Future<void>.delayed(Duration.zero);
        expect(backend.properties['sharpen'], '0.35');
        expect(coordinator.activeCustomSlotIdNotifier.value, isNull);
      }
    });
  }

  for (final preset in [true, false]) {
    test('panel intent survives an in-flight manual switch: $preset', () async {
      final service = _UnknownRangeService()..finishPanel.complete();
      final engine = _RapidEngine();
      final coordinator = setupCoordinator(service, engine);
      final switching = coordinator.switchQualitySlot(1);
      await engine.switchStarted.future;
      final panel = preset
          ? coordinator.setEnhancementPreset(EnhancementPreset.s0Passthrough)
          : coordinator.setEnhancementEnabled(false);
      expect(service.panelStarted.isCompleted, isFalse);
      engine.completeSwitch();
      await Future.wait([switching, panel]);
      expect(service.panelStarted.isCompleted, isTrue);
      if (!preset) expect(engine.current, 0);
      expect(coordinator.pendingManualSwitch, isNull);
    });

    test('panel ${preset ? 'preset' : 'toggle'} blocks navigation until idle', () async {
      final service = _UnknownRangeService();
      final coordinator = setupCoordinator(service, _RapidEngine());
      final work = preset
          ? coordinator.setEnhancementPreset(EnhancementPreset.s0Passthrough)
          : coordinator.setEnhancementEnabled(true);
      final pending = coordinator.pendingManualSwitch;
      await service.panelStarted.future;
      final wasBusy = coordinator.busy;
      service.finishPanel.complete();
      await pending;
      expect(wasBusy, isTrue);
      expect(pending, isNotNull);
      expect(coordinator.busy, isFalse);
      expect(coordinator.pendingManualSwitch, isNull);
      await work;
    });
  }

  test('workshop edit queued behind a switch cannot erase its wait signal', () async {
    final service = _UnknownRangeService();
    final engine = _RapidEngine();
    final coordinator = setupCoordinator(service, engine);
    final switching = coordinator.switchQualitySlot(1);
    await engine.switchStarted.future;
    final first = coordinator.pendingManualSwitch;
    final edit = coordinator.reorderCustomSlots(0, 1);
    final tail = coordinator.pendingManualSwitch;
    engine.completeSwitch();
    await first;
    await service.panelStarted.future;
    final stillPending = coordinator.pendingManualSwitch;
    service.finishPanel.complete();
    await Future.wait([switching, edit]);
    expect(tail, isNotNull);
    expect(stillPending, same(tail));
    await tail;
    expect(coordinator.busy, isFalse);
    expect(coordinator.pendingManualSwitch, isNull);
  });

  test('enabled S0 owns open instead of reasserting the previous slot', () async {
    final service = _UnknownRangeService()
      ..preferences = EnhancementPreferences.defaults.copyWith(enabled: true);
    final engine = _RapidEngine()
      ..current = 1
      ..completeSwitch();
    final coordinator = setupCoordinator(service, engine);
    expect(coordinator.controlsMediaOpen, isTrue);
    await coordinator.applyAfterOpen();
    expect(engine.calls, [0]);
  });

  test('explicitly disabling a hand-picked legacy slot returns to S0', () async {
    final service = _UnknownRangeService()..finishPanel.complete();
    final engine = _RapidEngine()
      ..current = 1
      ..completeSwitch();
    final coordinator = setupCoordinator(service, engine);
    await coordinator.applyAfterOpen();
    await coordinator.setEnhancementEnabled(false);
    expect(engine.calls, [0]);
    expect(coordinator.activeSlot, 0);
    expect(coordinator.statusNotifier.value.isActive, isFalse);
  });

  test('panel error releases the navigation barrier without hiding the error', () async {
    final service = _UnknownRangeService();
    final coordinator = setupCoordinator(service, _RapidEngine());
    final action = coordinator.setEnhancementPreset(EnhancementPreset.s1UpscaleRife);
    final error = expectLater(action, throwsStateError);
    await service.panelStarted.future;
    final pending = coordinator.pendingManualSwitch;
    service.finishPanel.completeError(StateError('test'));
    await pending;
    await error;
    expect(pending, isNotNull);
    expect(coordinator.busy, isFalse);
    expect(coordinator.pendingManualSwitch, isNull);
  });

  for (final mode in ['legacy', 'unsupported', 'failed', 'series']) {
    test('disabled passive probe preserves only valid legacy slots ($mode)', () async {
      final service = _UnknownRangeService();
      final engine = _RapidEngine()
        ..current = 1
        ..isFilterFailed = mode == 'failed'
        ..completeSwitch();
      final coordinator = setupCoordinator(
        service, engine, height: mode == 'unsupported' ? 1200 : 1080,
      );
      expect(coordinator.controlsMediaOpen, isFalse);
      if (mode == 'series') {
        await coordinator.applySeriesSlotOverride('1', 1, applyNow: false);
        await coordinator.applySeriesSlotOverride(null, 1, applyNow: false);
      }
      await coordinator.applyAfterOpen();
      if (mode == 'legacy') {
        expect(engine.calls, isEmpty);
        expect(coordinator.activeSlot, 1);
        expect(coordinator.statusNotifier.value.isActive, isTrue);
      } else {
        expect(engine.activeSlot, 0);
      }
    });
  }

  test('burst keeps only the latest queued manual slot after a running switch', () async {
    final engine = _RapidEngine();
    final controller = createTestPlayer(engine);
    addTearDown(controller.dispose);
    final first = controller.switchQualitySlot(1);
    await engine.switchStarted.future;
    final burst = [for (final slot in [2, 3, 0, 1, 2, 3, 0, 2])
      controller.switchQualitySlot(slot)];
    engine.completeSwitch();
    await Future.wait([first, ...burst]);
    expect(engine.calls, [1, 2]);
    expect(controller.activeSlot, 2);
    expect(controller.busy, isFalse);
  });

  test('superseded source probe cannot switch an intermediate slot', () async {
    final engine = _RapidEngine()..completeSwitch();
    final probing = Completer<void>();
    final width = Completer<String?>();
    final controller = createTestPlayer(engine, readProperty: (name) async {
      if (name == 'width') {
        if (!probing.isCompleted) probing.complete();
        return width.future;
      }
      return {'height':'1080', 'container-fps':'24'}[name];
    });
    addTearDown(controller.dispose);
    final first = controller.switchQualitySlot(3);
    await probing.future;
    final last = controller.switchQualitySlot(0);
    width.complete('1920');
    await Future.wait([first, last]);
    expect(engine.calls, [0]);
    expect(controller.activeSlot, 0);
  });

  test('quality slot transitions publish without notifying the playback stage', () async {
    final engine = TestQualityEngine();
    final controller = createTestPlayer(engine);
    addTearDown(controller.dispose);
    var stageNotifications = 0;
    controller.addListener(() => stageNotifications++);

    final switching = controller.switchQualitySlot(0);
    expect(controller.busy, isTrue);
    await engine.switchStarted.future;
    engine.completeSwitch();
    await switching;

    expect(controller.busy, isFalse);
    expect(controller.activeSlot, 0);
    expect(controller.enhancementStatus.value.activation, EnhancementActivation.ready);
    expect(stageNotifications, 0);
  });

  test('disposing during source metadata read prevents a late slot command', () async {
    final engine = TestQualityEngine();
    final widthRead = Completer<void>();
    final width = Completer<String?>();
    final controller = createTestPlayer(engine, readProperty: (name) async {
      switch (name) {
        case 'width':
          widthRead.complete();
          return width.future;
        case 'height':
          return '1080';
        case 'container-fps':
          return '24';
      }
      return null;
    });
    addTearDown(controller.dispose);

    final switching = controller.switchQualitySlot(1);
    await widthRead.future;
    controller.dispose();
    width.complete('1920');
    // Allow the baseline switch to finish if it incorrectly reaches the engine.
    engine.completeSwitch();
    await switching;

    expect(engine.switchStarted.isCompleted, isFalse);
  });

  test('passthrough requested during custom AI selection restores the baseline', () async {
    final root = await Directory.systemTemp.createTemp('vela-coordinator-');
    addTearDown(() => root.delete(recursive: true));
    final runtime = await Directory(p.join(root.path, 'runtime')).create();
    final dll = await File(p.join(runtime.path, 'aji.dll')).create();
    final conf = await File(p.join(runtime.path, 'animejanai.conf')).create();
    final statsLogPath = p.join(root.path, 'stats.log');
    final store = VelaEnhancementStore(filePath: p.join(root.path, 'settings.json'));
    const slot = CustomEnhancementSlot(
      id: 'ai_custom_test',
      name: 'Custom AI',
      chains: [CustomEnhancementChain(upscale: true, modelNames: ['TestModel'])],
      postProcess: MpvPostProcessConfig(sharpen: 1.5),
    );
    await store.save(EnhancementPreferences.defaults.copyWith(customSlots: [slot]));

    final widthRead = Completer<void>();
    final width = Completer<String?>();
    final backend = _TestPlayerBackend((name) async {
      switch (name) {
        case 'width':
          widthRead.complete();
          return width.future;
        case 'height':
          return '1080';
        case 'container-fps':
          return '24';
      }
      return null;
    });
    backend.properties['sharpen'] = '0.35';
    final engine = AnimeJaNaiQualityEngine(backend: backend);
    final service = VelaEnhancementService(
      qualityEngine: engine,
      store: store,
      overlayPath: p.join(root.path, 'overlay.conf'),
      statsLogPath: statsLogPath,
    );
    final coordinator = EnhancementCoordinator(
      qualityEngine: engine,
      playerBackend: backend,
      enhancementService: service,
      readMediaSession: () => (generation: 1, item: null, visible: true),
      applyHwdecPolicy: () async {},
      restoreHwdecPolicy: () async {},
      prepareManualSwitch: () async {},
      persistWatchProgress: () async {},
      enforceSpeedLock: ({bool announce = false}) {},
      setStatusMessage: (_) {},
      publishToast: (_, {String? subtitle, VelaToastKind? kind, Duration? duration}) {},
    );
    addTearDown(engine.dispose);
    addTearDown(coordinator.dispose);
    await coordinator.initialize(QualityRuntimeConfig(
      ajiDllPath: dll.path,
      animejanaiConfPath: conf.path,
      modelDir: runtime.path,
      rifeModelDir: runtime.path,
      statsLogPath: statsLogPath,
    ), []);

    final selecting = coordinator.selectCustomSlot(slot.id);
    await widthRead.future;
    expect(coordinator.busy, isTrue);
    final customWait = coordinator.pendingManualSwitch;
    final passthrough = coordinator.switchQualitySlot(0);
    width.complete('1920');
    await Future.wait([selecting, passthrough]);
    expect(customWait, isNotNull);
    await customWait;
    expect(coordinator.pendingManualSwitch, isNull);

    expect(coordinator.activeCustomSlotIdNotifier.value, isNull);
    expect(coordinator.activeSlot, 0);
    expect(engine.activeSlot, 0);
    expect(backend.properties['sharpen'], '0.35');
    expect(coordinator.busy, isFalse);
    final reloaded = VelaEnhancementStore(filePath: store.filePath);
    await reloaded.load();
    expect(reloaded.preferences.activeCustomSlotId, isNull);
    expect(reloaded.preferences.preset, EnhancementPreset.s0Passthrough);
  });

  test('in-flight global S2 retry reapplies S2 after same-media manual S0', () async {
    final root = await Directory.systemTemp.createTemp('vela-range-');
    addTearDown(() => root.delete(recursive: true));
    final byor = p.join(root.path, 'byor');
    final conf = EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf();
    for (final path in ['inference/aji.dll', 'runtime/trt/nvinfer_11.dll',
        'onnx/model.onnx', 'rife/rife_v4.26.onnx', 'animejanai.conf']) {
      final file = File(p.join(byor, 'animejanai', path));
      await file.parent.create(recursive: true);
      await file.writeAsString(path.endsWith('.conf') ? conf : 'fixture');
    }
    final store = VelaEnhancementStore(filePath: p.join(root.path, 'settings.json'));
    await store.save(EnhancementPreferences.defaults.copyWith(
      byorRoot: byor, runtimeSource: EnhancementRuntimeSource.byor,
      enabled: true, preset: EnhancementPreset.s2AjiBalanced,
    ));
    final engine = _RapidEngine(profile: AnimeJaNaiQualityEngine.parseAnimeJaNaiConf(conf))..completeSwitch();
    final service = VelaEnhancementService(qualityEngine: engine, store: store,
        overlayPath: p.join(root.path, 'overlay.conf'));
    final started = Completer<void>(), width = Completer<String?>();
    var reads = 0;
    final backend = _TestPlayerBackend((key) async {
      if (key == 'width' && ++reads == 2) {
        started.complete();
        return width.future;
      }
      return reads < 2 ? null : {'height': '1080', 'container-fps': '24'}[key];
    });
    final coordinator = setupCoordinator(service, engine, backend: backend);
    await coordinator.initialize(null, const [GpuAdapterInfo(
      description: 'NVIDIA GeForce RTX 4070 SUPER', vendorId: 0x10DE, deviceId: 0,
      driverVersion: '31.0.15.5222', driverDate: '2025-01-01', active: true,
    )]);
    await coordinator.applyAfterOpen();
    expect(service.rangeStatus, EnhancementRangeStatus.unknown);
    await started.future.timeout(const Duration(seconds: 3));
    await coordinator.switchQualitySlot(0);
    expect(engine.activeSlot, 0);
    expect(service.preferences.enabled, isTrue);
    final before = engine.calls.length;
    final published = Completer<void>();
    coordinator.statusNotifier.addListener(() { if (!published.isCompleted) published.complete(); });
    width.complete('1920');
    await published.future.timeout(const Duration(seconds: 3));
    expect(service.rangeStatus, EnhancementRangeStatus.withinRange);
    expect(engine.calls.skip(before), [2]);
  });
  testWidgets('manual S0 before global retry prevents a new read', (tester) async {
    var reads = 0;
    final coordinator = setupCoordinator(_UnknownRangeService(), _RapidEngine()..completeSwitch(),
        backend: _TestPlayerBackend((key) async { if (key == 'width') reads++; return null; }));
    await coordinator.applyAfterOpen();
    await coordinator.switchQualitySlot(0);
    await tester.pump(const Duration(milliseconds: 600));
    expect(reads, 1);
  });

  testWidgets('scheduled range retry belongs to the media generation that scheduled it', (tester) async {
    final engine = TestQualityEngine();
    final service = _UnknownRangeService();
    const item = MediaItem(
      id: 'episode',
      providerId: 'test',
      kind: MediaSourceKind.localFile,
      displayTitle: 'Episode',
      locator: 'episode.mkv',
    );
    var generation = 1;
    var widthReads = 0;
    final coordinator = EnhancementCoordinator(
      qualityEngine: engine,
      playerBackend: _TestPlayerBackend((property) async {
        if (property == 'width') widthReads++;
        return null;
      }),
      enhancementService: service,
      readMediaSession: () => (generation: generation, item: item, visible: true),
      applyHwdecPolicy: () async {},
      restoreHwdecPolicy: () async {},
      prepareManualSwitch: () async {},
      persistWatchProgress: () async {},
      enforceSpeedLock: ({bool announce = false}) {},
      setStatusMessage: (_) {},
      publishToast: (_, {String? subtitle, VelaToastKind? kind, Duration? duration}) {},
    );
    addTearDown(engine.dispose);
    addTearDown(service.dispose);
    await coordinator.applyAfterOpen();
    expect(widthReads, 1);
    // Close invalidates the generation before the serialized stop clears its item.
    generation++;
    await tester.pump(const Duration(milliseconds: 600));
    coordinator.dispose();

    expect(widthReads, 1);
  });
}

VelaPlayerController createTestPlayer(
  TestQualityEngine engine, {
  Future<String?> Function(String)? readProperty,
}) {
  final history = LocalWatchHistoryStore(persistToDisk: false);
  final media = LocalFileMediaSourceProvider(historyStore: history);
  return VelaPlayerController(
    runtimeConfig: const VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: '',
      danmuApiLauncherPath: '',
    ),
    playerBackend: _TestPlayerBackend(readProperty),
    qualityEngine: engine,
    danmakuPipeline: _TestDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: history,
  );
}

class TestQualityEngine implements QualityProfileEngine {
  TestQualityEngine({
    this.availableSlots = const [AnimeJaNaiQualityEngine.passthroughSlot],
  });

  final switchStarted = Completer<int>();
  final _switchResult = Completer<QualitySwitchResult>();
  final slots = StreamController<int>.broadcast();

  @override
  final List<QualitySlotSpec> availableSlots;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  void completeSwitch() {
    _switchResult.complete(const QualitySwitchResult(
      targetSlot: 0,
      succeeded: true,
      elapsedMs: 1,
    ));
  }

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) {
    switchStarted.complete(slotIndex);
    return _switchResult.future;
  }

  @override
  int get activeSlot => 0;

  @override
  Stream<int> get activeSlotStream => slots.stream;

  @override
  bool isFilterFailed = false;

  @override
  Future<void> dispose() => slots.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RapidEngine extends TestQualityEngine {
  _RapidEngine({List<QualitySlotSpec>? profile}) : super(availableSlots: profile ?? const [
    AnimeJaNaiQualityEngine.passthroughSlot,
    QualitySlotSpec(slotIndex: 1, name: 'AI', tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt, usesUpscale: true, usesRife: true),
  ]);

  final calls = <int>[];
  @override
  bool get isFilterAttached => false;
  bool reject = false;
  int current = 0;

  @override
  int get activeSlot => current;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    calls.add(slotIndex);
    if (calls.length == 1) await super.switchSlot(slotIndex);
    if (reject) {
      return QualitySwitchResult(targetSlot: slotIndex, succeeded: false, elapsedMs: 1);
    }
    current = slotIndex;
    return QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);
  }
}

class _TestPlayerBackend implements PlayerBackend {
  _TestPlayerBackend(this.readProperty);

  final Future<String?> Function(String)? readProperty;
  final properties = <String, String>{};

  @override
  Stream<BackendLogEntry> get logStream => const Stream.empty();

  @override
  Stream<PlaybackTelemetry> get telemetryStream => const Stream.empty();

  @override
  Future<String?> getEngineProperty(String name) async =>
      await readProperty?.call(name) ?? properties[name];

  @override
  Future<void> setEngineProperty(String name, String value) async {
    properties[name] = value;
  }

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestDanmakuPipeline implements DanmakuPipeline {
  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnknownRangeService implements VelaEnhancementService {
  final _options = ValueNotifier<List<EnhancementChainOption>>(const []);
  final _bindings = ValueNotifier(EnhancementSlotBindings.defaults);

  @override
  EnhancementPreferences preferences = EnhancementPreferences.defaults;

  final panelStarted = Completer<void>();
  final finishPanel = Completer<void>();

  @override
  EnhancementRangeStatus get rangeStatus => EnhancementRangeStatus.withinRange;

  @override
  int? physicalIndexForPreset(EnhancementPreset preset) => preset.index;

  @override
  int? physicalIndexForCustomSlot(String id) => 1;

  @override
  String? get effectiveCustomSlotId => null;

  @override
  bool isUnavailablePreset(EnhancementPreset preset) => false;

  @override
  bool isUnavailablePhysicalSlot(int index) => false;

  @override
  Future<EnhancementStatus> setEnabled(bool enabled) async {
    panelStarted.complete();
    await finishPanel.future;
    return status;
  }

  @override
  Future<EnhancementStatus> setPreset(EnhancementPreset preset) => setEnabled(true);

  @override
  Future<void> reorderCustomSlots(int oldIndex, int newIndex) async {
    await setEnabled(true);
  }

  @override
  EnhancementStatus get status => EnhancementStatus.initial;

  @override
  ValueListenable<List<EnhancementChainOption>> get availableChainOptionsNotifier => _options;

  @override
  ValueListenable<EnhancementSlotBindings> get slotBindingsNotifier => _bindings;

  @override
  Future<EnhancementStatus> handleMediaOpened({
    required int width,
    required int height,
    required double fps,
  }) async => status;

  void dispose() {
    _options.dispose();
    _bindings.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
