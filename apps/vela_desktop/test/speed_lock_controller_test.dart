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

class _FakeBackend implements PlayerBackend {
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

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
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