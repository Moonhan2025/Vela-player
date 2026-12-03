import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/enhancement_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/quality/animejanai_quality_engine.dart';
import 'package:vela_desktop/src/quality/enhancement_service.dart';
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

  @override
  Future<String?> getEngineProperty(String name) async =>
      readProperty?.call(name);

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
