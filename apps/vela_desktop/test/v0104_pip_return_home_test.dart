import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory scratch;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('vela_v0104_pip_');
  });

  tearDown(() async {
    if (await scratch.exists()) {
      await scratch.delete(recursive: true);
    }
  });

  test('closeCurrentMedia exits PiP, hides stage, and restores normal window state', () async {
    final host = _PipFakeSurfaceHost();
    final backend = _PipFakePlayerBackend(host);
    final media = _FakeMediaProvider();
    final controller = _makeController(backend, media);
    addTearDown(controller.dispose);

    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 1);

    await controller.openMediaItem(_mediaItem('ep01'));
    expect(controller.mediaVisible, isTrue);
    expect(host.stageVisible, isTrue);

    await controller.togglePictureInPicture();
    expect(controller.windowState.isPip, isTrue);
    expect(host.currentWindowState.isPip, isTrue);
    expect(host.togglePipCalls, 1);

    await controller.closeCurrentMedia();
    expect(controller.mediaVisible, isFalse);
    expect(controller.windowState.isPip, isFalse);
    expect(host.currentWindowState.isPip, isFalse);
    expect(host.stageVisible, isFalse);
    expect(host.togglePipCalls, 2);
  });

  test('completed playback followed by return-home exits PiP before showing home', () async {
    final host = _PipFakeSurfaceHost();
    final backend = _PipFakePlayerBackend(host);
    final media = _FakeMediaProvider();
    final controller = _makeController(backend, media);
    addTearDown(controller.dispose);

    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 1);
    await controller.openMediaItem(_mediaItem('ep02'));
    await controller.togglePictureInPicture();
    expect(controller.windowState.isPip, isTrue);

    const video = PlaybackState(
      status: PlaybackStatus.playing,
      tracks: [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      currentUri: 'ep02.mkv',
      position: Duration(milliseconds: 40),
      duration: Duration(minutes: 24),
    );
    backend.emitState(video);
    backend.emitState(video.copyWith(status: PlaybackStatus.completed, position: video.duration));
    await Future<void>.delayed(Duration.zero);
    expect(controller.playbackState.status, PlaybackStatus.completed);

    await controller.closeCurrentMedia();
    expect(controller.mediaVisible, isFalse);
    expect(controller.windowState.isPip, isFalse);
    expect(host.currentWindowState.isPip, isFalse);
    expect(host.stageVisible, isFalse);
  });

  test(
    'red-green race: double closeCurrentMedia in PiP and stale host snapshot exit PiP once without re-entering',
    () async {
      // Host returns `false` from togglePictureInPicture before its stream updates
      // `currentWindowState`, and double closeCurrentMedia calls race.
      final host = _PipFakeSurfaceHost(lagCurrentStateUpdateOnExit: true);
      final backend = _PipFakePlayerBackend(host);
      final media = _FakeMediaProvider();
      final controller = _makeController(backend, media);
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 1);
      await controller.openMediaItem(_mediaItem('ep03'));
      await controller.togglePictureInPicture();
      expect(controller.windowState.isPip, isTrue);

      await Future.wait([
        controller.closeCurrentMedia(),
        controller.closeCurrentMedia(),
      ]);

      expect(controller.mediaVisible, isFalse);
      expect(controller.windowState.isPip, isFalse);
      // 1st toggle entered PiP; only 1 exit toggle may occur across double close.
      expect(host.togglePipCalls, 2);
    },
  );

  test('open failure while in PiP closes media and exits PiP cleanly', () async {
    final host = _PipFakeSurfaceHost();
    final backend = _PipFakePlayerBackend(host);
    final media = _FakeMediaProvider();
    final controller = _makeController(backend, media);
    addTearDown(controller.dispose);

    await controller.initialize();
    await controller.syncStageBounds(const Rect.fromLTWH(0, 0, 1280, 720), 1);
    await controller.openMediaItem(_mediaItem('ep01'));
    await controller.togglePictureInPicture();
    expect(controller.windowState.isPip, isTrue);

    backend.failNextOpen = true;
    await controller.openMediaItem(_mediaItem('broken'));

    expect(controller.mediaVisible, isFalse);
    expect(controller.windowState.isPip, isFalse);
    expect(host.stageVisible, isFalse);
  });

  test('AppSettingsStore loads legacy >=640x360 bounds for lifting and drops <640x360', () async {
    final path = p.join(scratch.path, 'vela_settings.json');
    await File(path).writeAsString(
      jsonEncode({
        'version': 1,
        'windowBounds': {
          'left': 80,
          'top': 80,
          'width': 800,
          'height': 500,
          'maximized': false,
        },
      }),
    );
    final store = AppSettingsStore(stateFilePath: path);
    await store.load();
    expect(store.windowBounds, isNotNull);
    expect(store.windowBounds!.width, 800);
    expect(store.windowBounds!.height, 500);

    await File(path).writeAsString(
      jsonEncode({
        'version': 1,
        'windowBounds': {
          'left': 80,
          'top': 80,
          'width': 500,
          'height': 300,
          'maximized': false,
        },
      }),
    );
    final tooSmall = AppSettingsStore(stateFilePath: path);
    await tooSmall.load();
    expect(tooSmall.windowBounds, isNull);
  });
}

MediaItem _mediaItem(String id) => MediaItem(
      id: id,
      providerId: 'fake',
      kind: MediaSourceKind.localFile,
      displayTitle: id,
      locator: '$id.mkv',
    );

VelaPlayerController _makeController(
  PlayerBackend backend,
  _FakeMediaProvider media,
) =>
    VelaPlayerController(
      runtimeConfig: const VelaRuntimeConfig(
        ajiRuntimeRoot: '',
        animejanaiConfPath: '',
        defaultHwdec: 'nvdec',
        defaultMediaDir: '',
        danmuApiEndpoint: '',
        danmuApiLauncherPath: '',
      ),
      playerBackend: backend,
      qualityEngine: _FakeQualityEngine(),
      danmakuPipeline: _FakeDanmakuPipeline(),
      mediaProvider: media,
      identityResolver: media,
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
      settingsStore: AppSettingsStore(persistToDisk: false),
    );

class _PipFakeSurfaceHost implements NativeVideoSurfaceHost {
  _PipFakeSurfaceHost({this.lagCurrentStateUpdateOnExit = false});

  final bool lagCurrentStateUpdateOnExit;
  final _windowController = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();
  bool stageVisible = false;
  int togglePipCalls = 0;

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _windowController.stream;

  @override
  Future<int?> acquireNativeHandle() async => 42;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    stageVisible = visible;
    _state = _state.copyWith(isStageVisible: visible);
    _windowController.add(_state);
  }

  @override
  Future<bool> togglePictureInPicture() async {
    togglePipCalls++;
    final nextPip = !_state.isPip;
    if (lagCurrentStateUpdateOnExit && !nextPip) {
      // Simulate a host whose return value arrives before currentWindowState/stream updates.
      scheduleMicrotask(() {
        _state = _state.copyWith(isPip: false, isFullscreen: false, isMaximized: false);
        if (!_windowController.isClosed) {
          _windowController.add(_state);
        }
      });
      return false;
    }
    _state = _state.copyWith(isPip: nextPip, isFullscreen: false, isMaximized: false);
    _windowController.add(_state);
    return nextPip;
  }

  @override
  Future<bool> toggleFullscreen() async => false;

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

class _PipFakePlayerBackend implements PlayerBackend {
  _PipFakePlayerBackend(this._host);

  final _PipFakeSurfaceHost _host;
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logsController = StreamController<BackendLogEntry>.broadcast();
  PlaybackState _state = const PlaybackState();
  bool failNextOpen = false;

  void emitState(PlaybackState next) {
    _state = next;
    _stateController.add(next);
  }

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logsController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    if (failNextOpen) {
      failNextOpen = false;
      throw StateError('open failed');
    }
    emitState(
      PlaybackState(
        status: PlaybackStatus.playing,
        currentUri: request.uri,
        position: Duration.zero,
        duration: const Duration(minutes: 24),
      ),
    );
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> stop() async {
    emitState(const PlaybackState(status: PlaybackStatus.idle));
  }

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
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();

  @override
  int get activeSlot => 0;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  List<QualitySlotSpec> get availableSlots => const [
        QualitySlotSpec(
          slotIndex: 0,
          name: 'Passthrough',
          tier: QualityTier.passthrough,
          backend: QualityBackendKind.passthrough,
          usesUpscale: false,
          usesRife: false,
        ),
      ];

  @override
  bool get isFilterAttached => false;

  @override
  bool get isFilterFailed => false;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: 1,
      );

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

class _FakeDanmakuPipeline implements DanmakuPipeline {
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

class _FakeMediaProvider implements MediaSourceProvider, MediaIdentityResolver {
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
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      MediaEpisodeIdentity(
        episodeKey: item.id,
        series: MediaIdentity(canonicalId: item.id, title: item.displayTitle),
        episodeIndex: 1,
      );
}
