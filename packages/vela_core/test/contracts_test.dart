import 'dart:async';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  group('Plan B surface host & Windows config contracts', () {
    test('SurfaceRect.toPhysical rounds logical coords using DPR', () {
      const rect = SurfaceRect(left: 10.2, top: 32.0, width: 880.4, height: 636.6);
      final physical = rect.toPhysical(1.5);
      expect(
        physical,
        const PhysicalSurfaceRect(left: 15, top: 48, width: 1321, height: 955),
      );
      expect(SurfaceRect.zero.isEmpty, isTrue);
    });

    test('PlayerBackendConfig.windowsPlanB locks Vulkan gpu-next baseline', () {
      final config = PlayerBackendConfig.windowsPlanB(
        libmpvPath: 'C:/Apps/mpv-AnimeJaNai/libmpv-2.dll',
      );
      expect(config.vo, 'gpu-next');
      expect(config.gpuApi, 'vulkan');
      expect(config.hwdec, 'nvdec');
      expect(config.vulkanQueueCount, 3);
      expect(config.blendSubtitles, isFalse);
      expect(config.logLevel, BackendLogLevel.warn);

      final verbose = PlayerBackendConfig.windowsPlanB(
        logLevel: BackendLogLevel.info,
      );
      expect(verbose.logLevel, BackendLogLevel.info);
    });
  });

  group('AnimeJaNai option codecs & RIFE sync policy', () {
    test('MpvOptionCodec escapes Windows and UTF-8 multibyte paths by byte count', () {
      const asciiPath = r'C:\mpv-AnimeJaNai\animejanai\animejanai.conf';
      expect(
        MpvOptionCodec.escapeLengthPrefixedPath(asciiPath),
        '%44%C:/mpv-AnimeJaNai/animejanai/animejanai.conf',
      );

      // 'D:/番剧/test.conf': 2 Chinese chars * 3 UTF-8 bytes + 13 ASCII bytes = 19 bytes.
      const utf8Path = r'D:\番剧\test.conf';
      expect(
        MpvOptionCodec.escapeLengthPrefixedPath(utf8Path),
        '%19%D:/番剧/test.conf',
      );
    });

    test('MpvOptionCodec.buildAnimeJaNaiVfSpec formats full @aji chain', () {
      const runtime = QualityRuntimeConfig(
        ajiDllPath: r'C:\aji\aji.dll',
        animejanaiConfPath: r'C:\aji\animejanai.conf',
        modelDir: r'C:\aji\onnx',
        rifeModelDir: r'C:\aji\rife',
        statsLogPath: r'C:\aji\stats.log',
      );
      final vf = MpvOptionCodec.buildAnimeJaNaiVfSpec(runtime, slot: 1);
      expect(
        vf,
        '@aji:animejanai'
        ':lib=%14%C:/aji/aji.dll'
        ':conf=%22%C:/aji/animejanai.conf'
        ':model-dir=%11%C:/aji/onnx'
        ':rife-model-dir=%11%C:/aji/rife'
        ':stats=%16%C:/aji/stats.log'
        ':slot=1',
      );
    });

    test('RifeSyncPolicy binds audio sync when RIFE enabled and display-resample otherwise', () {
      expect(
        RifeSyncPolicy.propertiesFor(isRifeEnabled: true),
        const <String, String>{
          'video-sync': 'audio',
          'interpolation': 'no',
        },
      );
      expect(
        RifeSyncPolicy.propertiesFor(isRifeEnabled: false),
        const <String, String>{
          'video-sync': 'display-resample',
          'interpolation': 'yes',
          'tscale': 'oversample',
        },
      );
    });
  });

  group('Core contract composability', () {
    test('PlayerBackend exposes NativeVideoSurfaceHost & WindowStateSnapshot', () async {
      final host = _FakeSurfaceHost();
      final backend = _FakePlayerBackend(host);

      await backend.initialize(PlayerBackendConfig.windowsPlanB());
      expect(await backend.surfaceHost.acquireNativeHandle(), 4067078);

      await backend.surfaceHost.syncStageRect(
        const SurfaceRect(left: 0, top: 32, width: 880, height: 636),
        1.0,
        visible: true,
      );
      expect(backend.surfaceHost.currentWindowState.isStageVisible, isTrue);

      await backend.open(const MediaOpenRequest(uri: 'D:/video.mkv'));
      expect(backend.currentState.isPlaying, isTrue);

      await backend.dispose();
    });

    test('DanmakuPipeline and MediaSourceProvider contract signatures compile cleanly', () async {
      final danmaku = _FakeDanmakuPipeline();
      final load = await danmaku.loadForEpisode(episodeKey: 'bgm-123-ep1');
      expect(load.episodeKey, 'bgm-123-ep1');
      expect(danmaku.queryWindow(const Duration(seconds: 5)), isEmpty);

      final provider = _FakeMediaSourceProvider();
      final page = await provider.browse();
      expect(page.items, hasLength(1));
      final openReq = await provider.resolvePlayable(page.items.first);
      expect(openReq.uri, 'D:/anime/ep01.mkv');
    });
  });
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 4067078;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible && !logicalRect.isEmpty);
    _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async {
    _state = _state.copyWith(isFullscreen: !_state.isFullscreen);
    _controller.add(_state);
    return _state.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async {
    _state = _state.copyWith(isPip: !_state.isPip);
    _controller.add(_state);
    return _state.isPip;
  }

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {
    _state = _state.copyWith(isMinimized: true);
    _controller.add(_state);
  }

  @override
  Future<bool> toggleMaximizeWindow() async {
    _state = _state.copyWith(isMaximized: !_state.isMaximized);
    _controller.add(_state);
    return _state.isMaximized;
  }

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend(this.surfaceHost);

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  PlaybackState _state = const PlaybackState();

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    _state = _state.copyWith(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: request.autoPlay ? PlaybackStatus.playing : PlaybackStatus.paused,
      currentUri: request.uri,
    );
    _stateController.add(_state);
  }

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
  Future<String?> getEngineProperty(String name) async => null;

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
  }) {
    return const <DanmakuComment>[];
  }

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    return DanmakuSendResult(
      comment: DanmakuComment(
        id: 'local-1',
        sourceId: 'local',
        timestamp: request.timestamp,
        text: request.text,
        mode: request.mode,
        colorArgb: request.colorArgb,
        isSelf: true,
      ),
      persistedLocally: true,
      syncedUpstream: false,
    );
  }

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _FakeMediaSourceProvider implements MediaSourceProvider {
  @override
  String get providerId => 'local';

  @override
  String get displayName => '本地目录';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => true;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async {
    return const MediaCatalogPage(
      items: <MediaItem>[
        MediaItem(
          id: '1',
          providerId: 'local',
          kind: MediaSourceKind.localFile,
          displayTitle: 'EP01',
          locator: 'D:/anime/ep01.mkv',
        ),
      ],
    );
  }

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async {
    return browse();
  }

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async {
    return MediaOpenRequest(uri: item.locator);
  }
}
