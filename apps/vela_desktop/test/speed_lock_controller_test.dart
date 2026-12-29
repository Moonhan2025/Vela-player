import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _item = MediaItem(
  id: 'ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'EP1',
  locator: 'ep1.mkv',
);

void main() {
  late _FakeBackend backend;
  late _FakeQualityEngine engine;
  late AppSettingsStore store;
  late VelaPlayerController controller;

  setUp(() async {
    backend = _FakeBackend();
    engine = _FakeQualityEngine();
    store = AppSettingsStore(persistToDisk: false);
    controller = VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: backend,
      qualityEngine: engine,
      danmakuPipeline: _FakePipeline(),
      mediaProvider: _FakeProvider(),
      identityResolver: _FakeProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: store,
    );
    // Registers the state/telemetry listeners the gate relies on.
    await controller.initialize();
  });

  tearDown(() {
    controller.dispose();
  });

  group('setRate speed-lock gate', () {
    test('clamps >1.0x to 1.0x with one toast while enhancement is locked', () async {
      await controller.switchQualitySlot(1);
      await controller.setRate(2.0);
      expect(backend.rates.last, 1.0);
      expect(controller.activeToast?.title, contains('锁定 1.0x'));
    });

    test('keeps slower rates untouched while locked', () async {
      await controller.switchQualitySlot(1);
      await controller.setRate(0.5);
      expect(backend.rates.last, 0.5);
    });

    test('passthrough S0 never clamps', () async {
      await controller.setRate(2.0);
      expect(backend.rates.last, 2.0);
      expect(controller.activeToast, isNull);
    });

    test('allowed enhancement passes >1.0x through', () async {
      await controller.setAllowSpeedWithEnhancement(true);
      await controller.switchQualitySlot(1);
      await controller.setRate(2.0);
      expect(backend.rates.last, 2.0);
    });
  });

  group('slot-switch and open gates', () {
    for (final rate in [0.5, 1.0, 1.5]) {
      test('rate $rate before AI slot entry converges to 1x', () async {
        await controller.setRate(rate);
        backend.emitState(PlaybackState(
          status: PlaybackStatus.playing, currentUri: 'ep1.mkv', rate: rate,
        ));
        await pumpEventQueue();
        expect(controller.playbackState.rate, rate);
        final writes = backend.rates.length;
        await controller.switchQualitySlot(1);
        expect(controller.speedLocked, isTrue);
        expect(backend.rates.skip(writes), rate == 1 ? isEmpty : equals([1.0]));
      });

      test('rate $rate after AI slot entry is capped at 1x', () async {
        await controller.switchQualitySlot(1);
        expect(controller.speedLocked, isTrue);
        await controller.setRate(rate);
        expect(backend.rates.last, rate > 1 ? 1.0 : rate);
      });
    }

    test('pure postprocessing follows explicit lock and otherwise stays unlocked', () {
      for (final policy in CustomSlotSpeedPolicy.values) {
        expect(SpeedLockPolicy.isLockedForSlot(
          activeSlot: 1, allowSpeedWithEnhancement: false,
          isPurePostProcess: true, speedPolicy: policy,
        ), policy == CustomSlotSpeedPolicy.alwaysLock1x);
      }
    });

    test('switchQualitySlot converges a running >1x rate and announces once', () async {
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      await controller.switchQualitySlot(1);
      expect(backend.rates.last, 1.0);
      expect(controller.activeToast?.title, contains('锁定 1.0x'));
    });

    test('switching back to S0 does not restore the old fast rate', () async {
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      await controller.switchQualitySlot(1);
      expect(backend.rates.last, 1.0);
      await controller.switchQualitySlot(0);
      expect(backend.rates.last, 1.0);
      expect(backend.rates, isNot(contains(2.0)));
    });

    test('silent open path enforces the lock with zero toasts', () async {
      await controller.switchQualitySlot(1);
      final toastIdBefore = controller.activeToast?.id;
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      await controller.openMediaItem(_item, showToast: false);
      expect(backend.rates.last, 1.0);
      expect(controller.activeToast?.id, toastIdBefore);
    });

    test('preferredSlot open path enforces the lock after the switch', () async {
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      await controller.openMediaItem(_item, preferredSlot: 1, showToast: false);
      expect(engine.activeSlot, 1);
      expect(controller.activeSlot, 1);
      expect(backend.rates.last, 1.0);
      expect(controller.activeToast, isNull);
    });

    test('revoking the permission while >1x converges immediately with a toast', () async {
      await controller.setAllowSpeedWithEnhancement(true);
      await controller.switchQualitySlot(1);
      await controller.setRate(2.0);
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      await controller.setAllowSpeedWithEnhancement(false);
      expect(backend.rates.last, 1.0);
      expect(controller.activeToast?.title, contains('锁定 1.0x'));
      expect(store.allowSpeedWithEnhancement, isFalse);
    });
  });

  group('stateStream read-back gate', () {
    test('external >1x read-back converges silently while locked', () async {
      await controller.switchQualitySlot(1);
      final toastIdBefore = controller.activeToast?.id;
      // Simulates an external rate change (mpv IPC / script) that bypasses
      // controller.setRate: only the state stream reports the new rate.
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      expect(backend.rates.last, 1.0);
      // Silent convergence: no new toast on top of the switch toast.
      expect(controller.activeToast?.id, toastIdBefore);
    });

    test('converged 1.0x read-back never re-triggers the gate', () async {
      await controller.switchQualitySlot(1);
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      final rateWrites = backend.rates.length;
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 1.0,
      ));
      await pumpEventQueue();
      expect(backend.rates.length, rateWrites);
      expect(backend.rates.last, 1.0);
    });

    test('slower external read-back stays untouched while locked', () async {
      await controller.switchQualitySlot(1);
      final rateWrites = backend.rates.length;
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 0.5,
      ));
      await pumpEventQueue();
      expect(backend.rates.length, rateWrites);
      expect(controller.playbackState.rate, 0.5);
    });

    test('unlocked enhancement passes external >1x read-back through', () async {
      await controller.setAllowSpeedWithEnhancement(true);
      await controller.switchQualitySlot(1);
      final rateWrites = backend.rates.length;
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();
      expect(backend.rates.length, rateWrites);
      expect(controller.playbackState.rate, 2.0);
    });
  });

  group('settings wiring', () {
    test('loadPlaybackUiSettings loads the persisted allow flag', () async {
      await store.setAllowSpeedWithEnhancement(true);
      await controller.loadPlaybackUiSettings();
      expect(controller.allowSpeedWithEnhancement, isTrue);
      expect(controller.speedLocked, isFalse);
    });

    test('speedLocked reflects slot and permission combinations', () async {
      expect(controller.speedLocked, isFalse);
      await controller.switchQualitySlot(1);
      expect(controller.speedLocked, isTrue);
      await controller.setAllowSpeedWithEnhancement(true);
      expect(controller.speedLocked, isFalse);
      await controller.switchQualitySlot(0);
      expect(controller.speedLocked, isFalse);
    });
  });

  group('once-per-session drop warning', () {
    Future<void> sampleDrop(int ms, int drops) async {
      backend.emitState(PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(milliseconds: ms),
        currentUri: _item.locator,
      ));
      await pumpEventQueue();
      backend.emitTelemetry(PlaybackTelemetry(frameDropCount: drops));
      await pumpEventQueue();
    }

    Future<void> triggerDrops(int slot) async {
      // Publish the non-standard physical indices through the legacy loader.
      await controller.enhancementCoordinator.initialize(const QualityRuntimeConfig(
        ajiDllPath: 'aji.dll',
        animejanaiConfPath: 'animejanai.conf',
        modelDir: 'onnx',
        rifeModelDir: 'rife',
        statsLogPath: 'stats.log',
      ), const []);
      await controller.openMediaItem(_item, showToast: false);
      await controller.switchQualitySlot(slot);
      for (var i = 0; i <= 4; i++) {
        await sampleDrop(2000 + i * 500, i * 10);
      }
      expect(controller.activeToast!.title, contains('持续掉帧'));
    }

    for (final choice in {'仅超分': 1, '仅补帧': 9, '保持当前': 6}.entries) {
      test('dual warning lets the user choose ${choice.key} once', () async {
        await triggerDrops(6);
        final actions = controller.activeToast!.actions;
        expect(actions.map((a) => a.label), ['仅超分', '仅补帧', '保持当前']);
        expect(engine.activeSlot, 6);
        actions.firstWhere((a) => a.label == choice.key).onPressed();
        await pumpEventQueue(times: 40);
        expect(engine.activeSlot, choice.value);
        actions.first.onPressed();
        await pumpEventQueue();
        expect(engine.activeSlot, choice.value);
      });
    }

    test('a returned switch failure never displays engine output', () async {
      await triggerDrops(6);
      engine.failSwitch = true;
      controller.activeToast!.actions.first.onPressed();
      await pumpEventQueue(times: 40);
      expect(controller.activeToast!.subtitle, isNot(contains('internal')));
      expect(controller.activeToast!.title, contains('无法切换画质'));
      expect(engine.activeSlot, 6);
    });

    test('a failed one-tap change reports a safe error', () async {
      await triggerDrops(6);
      engine.rejectSwitch = true;
      controller.activeToast!.actions.first.onPressed();
      await pumpEventQueue(times: 40);
      expect(controller.activeToast!.title, contains('无法切换画质'));
      expect(controller.activeToast!.subtitle, isNot(contains('internal')));
      expect(engine.activeSlot, 6);
    });

    test('single-engine warning permits an explicit passthrough', () async {
      await triggerDrops(1);
      final actions = controller.activeToast!.actions;
      expect(actions.map((a) => a.label), ['切回原画', '保持当前']);
      actions.first.onPressed();
      await pumpEventQueue(times: 40);
      expect(engine.activeSlot, 0);
    });

    test('short seeks do not combine two transient drop bursts', () async {
      await controller.openMediaItem(_item, showToast: false);
      await controller.switchQualitySlot(1);
      await sampleDrop(0, 0);
      await sampleDrop(500, 15);
      await sampleDrop(1000, 30);
      await controller.seekTo(const Duration(milliseconds: 1750));
      await sampleDrop(1750, 50);
      await sampleDrop(2250, 70);
      expect(controller.activeToast?.title, isNot(contains('持续掉帧')));
    });

    test('a previous warning cannot change a reopened episode', () async {
      await triggerDrops(6);
      final old = controller.activeToast!.actions.first;
      await controller.openMediaItem(_item, preferredSlot: 6, showToast: false);
      old.onPressed();
      await pumpEventQueue();
      expect(engine.activeSlot, 6);
    });

    test('leaving and returning to a slot invalidates its drop warning', () async {
      await triggerDrops(6);
      final old = controller.activeToast!.actions.first;
      await controller.switchQualitySlot(0);
      await controller.switchQualitySlot(6);
      old.onPressed();
      await pumpEventQueue();
      expect(engine.activeSlot, 6);
    });

    test('normal speed warns only on sustained new drops with stats closed', () async {
      await controller.switchQualitySlot(1);
      controller.observeTelemetry(false);
      Future<void> sample(int ms, int drops) async {
        backend.emitState(PlaybackState(
          status: PlaybackStatus.playing,
          position: Duration(milliseconds: ms),
          currentUri: 'ep1.mkv',
        ));
        await pumpEventQueue();
        backend.emitTelemetry(PlaybackTelemetry(frameDropCount: drops));
        await pumpEventQueue();
      }
      await sample(0, 450);
      await sample(500, 511);
      await sample(1000, 511);
      await sample(20000, 950);
      await sample(20500, 2);
      expect(controller.activeToast?.title, isNot(contains('持续掉帧')));
      expect(backend.observed, isTrue);
      for (var i = 1; i <= 4; i++) {
        await sample(20500 + i * 500, 2 + i * 12);
      }
      expect(controller.activeToast?.title, contains('持续掉帧'));
      final id = controller.activeToast!.id;
      await sample(23000, 100);
      expect(controller.activeToast?.id, id);
      expect(backend.observed, isFalse);
      controller.observeTelemetry(true);
      expect(backend.observed, isTrue);
      await controller.switchQualitySlot(0);
      expect(backend.observed, isTrue);
      controller.observeTelemetry(false);
      expect(backend.observed, isFalse);
    });

    test('fires once at the conservative threshold while allowed at >1x', () async {
      await controller.initialize();
      await controller.setAllowSpeedWithEnhancement(true);
      await controller.switchQualitySlot(1);
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 2.0,
      ));
      await pumpEventQueue();

      // Below threshold: no warning.
      backend.emitTelemetry(const PlaybackTelemetry(frameDropCount: 29));
      await pumpEventQueue();
      expect(controller.activeToast?.title, isNot(contains('掉帧')));

      // At threshold: exactly one warning.
      backend.emitTelemetry(const PlaybackTelemetry(frameDropCount: 30));
      await pumpEventQueue();
      expect(controller.activeToast?.title, contains('倍速 + 增强出现掉帧'));
      final warningId = controller.activeToast!.id;

      // Further drops never re-toast this session.
      backend.emitTelemetry(const PlaybackTelemetry(frameDropCount: 90));
      await pumpEventQueue();
      expect(controller.activeToast?.id, warningId);
    });

    test('decoder drops cross the secondary threshold too', () async {
      await controller.initialize();
      await controller.setAllowSpeedWithEnhancement(true);
      await controller.switchQualitySlot(1);
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 1.5,
      ));
      await pumpEventQueue();
      backend.emitTelemetry(const PlaybackTelemetry(decoderFrameDropCount: 10));
      await pumpEventQueue();
      expect(controller.activeToast?.title, contains('倍速 + 增强出现掉帧'));
    });

    test('no warning while the permission stays off', () async {
      await controller.initialize();
      await controller.switchQualitySlot(1);
      backend.emitState(const PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: 'ep1.mkv',
        rate: 1.0,
      ));
      await pumpEventQueue();
      backend.emitTelemetry(const PlaybackTelemetry(frameDropCount: 200));
      await pumpEventQueue();
      expect(controller.activeToast?.title, isNot(contains('掉帧')));
    });
  });
}

class _FakeBackend implements PlaybackTelemetryControl {
  bool observed = false;

  @override
  void setTelemetryObserved(bool value) => observed = value;

  @override
  Future<PlaybackTelemetry?> pollTelemetry() async => null;
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final _host = _FakeSurfaceHost();

  final List<double> rates = <double>[];
  PlaybackState _state = const PlaybackState();

  void emitState(PlaybackState state) {
    _state = state;
    _stateController.add(state);
  }

  void emitTelemetry(PlaybackTelemetry t) => _telemetryController.add(t);

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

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
  Future<void> setRate(double rate) async {
    rates.add(rate);
  }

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
  Future<String?> getEngineProperty(String name) async => null;

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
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
  Future<int?> acquireNativeHandle() async => null;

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

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  int _activeSlot = 0;

  static const _slots = <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'Upscale',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
    QualitySlotSpec(
      slotIndex: 6,
      name: 'Dual',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
    QualitySlotSpec(
      slotIndex: 9,
      name: 'RIFE',
      tier: QualityTier.interpolationOnly,
      backend: QualityBackendKind.tensorRt,
      usesRife: true,
    ),
  ];

  @override
  List<QualitySlotSpec> get availableSlots => _slots;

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
      _slots;

  bool rejectSwitch = false;
  bool failSwitch = false;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    if (rejectSwitch) throw StateError('internal diagnostic');
    if (failSwitch) {
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: false,
        elapsedMs: 1,
        errorMessage: 'internal private/video.mkv?access_token=fixture',
      );
    }
    _activeSlot = slotIndex;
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
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _FakePipeline implements DanmakuPipeline {
  final _sourcesController =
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
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) =>
      const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) =>
      throw UnimplementedError();

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _FakeProvider implements MediaSourceProvider, MediaIdentityResolver {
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
