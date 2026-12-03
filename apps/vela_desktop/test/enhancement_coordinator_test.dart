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
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
import 'package:vela_desktop/src/quality/vela_enhancement_store.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

void main() {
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
    final passthrough = coordinator.switchQualitySlot(0);
    width.complete('1920');
    await Future.wait([selecting, passthrough]);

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
  EnhancementPreferences get preferences => EnhancementPreferences.defaults;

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
