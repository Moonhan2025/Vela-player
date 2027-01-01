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

    test('SurfaceRect.toPhysical handles non-positive DPR, negative size, and max clamp', () {
      const rect = SurfaceRect(left: 10.6, top: -3.4, width: 100.4, height: 200.6);
      const expectedFallback = PhysicalSurfaceRect(
        left: 11,
        top: -3,
        width: 100,
        height: 201,
      );
      expect(rect.toPhysical(0.0), expectedFallback);
      expect(rect.toPhysical(-2.0), expectedFallback);

      const negativeSize = SurfaceRect(
        left: 5.0,
        top: 6.0,
        width: -10.0,
        height: -0.6,
      );
      expect(negativeSize.isEmpty, isTrue);
      final negativePhysical = negativeSize.toPhysical(2.0);
      expect(
        negativePhysical,
        const PhysicalSurfaceRect(left: 10, top: 12, width: 0, height: 0),
      );
      expect(negativePhysical.isEmpty, isTrue);

      const singleAxisNegative = SurfaceRect(
        left: 0.0,
        top: 0.0,
        width: -1.0,
        height: 50.0,
      );
      expect(singleAxisNegative.isEmpty, isTrue);
      expect(singleAxisNegative.toPhysical(1.5).isEmpty, isTrue);

      const oversized = SurfaceRect(
        left: 0.0,
        top: 0.0,
        width: 2000000.0,
        height: 600000.0,
      );
      expect(
        oversized.toPhysical(2.0),
        const PhysicalSurfaceRect(
          left: 0,
          top: 0,
          width: 1 << 20,
          height: 1 << 20,
        ),
      );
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

    test('MpvOptionCodec handles empty paths, special chars, and 4-byte UTF-8 emojis', () {
      expect(MpvOptionCodec.escapeLengthPrefixedPath(''), '%0%');

      // 'C:/clips/ep:1 100%/🎬.conf': 19 ASCII + 4-byte UTF-8 emoji (UTF-16 length 2) + 5 ASCII = 28 bytes.
      const specialAndEmojiPath = r'C:\clips\ep:1 100%\🎬.conf';
      expect(specialAndEmojiPath.length, 26);
      expect(
        MpvOptionCodec.escapeLengthPrefixedPath(specialAndEmojiPath),
        '%28%C:/clips/ep:1 100%/🎬.conf',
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
        ':queue-depth=1'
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

  group('PlaybackQueue & PlaybackEndState contracts', () {
    PlaybackQueueEntry entry(
      String id, {
      Duration? duration,
      String? localPath,
      String? partialFileHash16Mb,
    }) {
      return PlaybackQueueEntry(
        item: MediaItem(
          id: id,
          providerId: 'local',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Episode $id',
          locator: 'D:/anime/$id.mkv',
        ),
        duration: duration,
        localPath: localPath,
        partialFileHash16Mb: partialFileHash16Mb,
      );
    }

    test('empty queue exposes no current/next/previous and rejects selection', () {
      const queue = PlaybackQueue.empty();
      expect(queue.isEmpty, isTrue);
      expect(queue.isNotEmpty, isFalse);
      expect(queue.length, 0);
      expect(queue.currentIndex, -1);
      expect(queue.hasCurrent, isFalse);
      expect(queue.current, isNull);
      expect(queue.hasNext, isFalse);
      expect(queue.next, isNull);
      expect(queue.hasPrevious, isFalse);
      expect(queue.previous, isNull);
      expect(queue.entries, isEmpty);
      expect(() => queue.jumpTo(0), throwsRangeError);
    });

    test('first, middle and last indexes resolve current/next/previous', () {
      final entries = <PlaybackQueueEntry>[
        entry('ep1'),
        entry('ep2'),
        entry('ep3'),
      ];

      final first = PlaybackQueue(entries: entries, currentIndex: 0);
      expect(first.current!.item.id, 'ep1');
      expect(first.hasPrevious, isFalse);
      expect(first.previous, isNull);
      expect(first.hasNext, isTrue);
      expect(first.next!.item.id, 'ep2');

      final middle = first.jumpTo(1);
      expect(first.currentIndex, 0, reason: 'snapshots must not mutate');
      expect(middle.current!.item.id, 'ep2');
      expect(middle.hasPrevious, isTrue);
      expect(middle.previous!.item.id, 'ep1');
      expect(middle.hasNext, isTrue);
      expect(middle.next!.item.id, 'ep3');

      final last = middle.jumpTo(2);
      expect(last.current!.item.id, 'ep3');
      expect(last.hasPrevious, isTrue);
      expect(last.previous!.item.id, 'ep2');
      expect(last.hasNext, isFalse);
      expect(last.next, isNull);

      expect(() => last.jumpTo(3), throwsRangeError);
      expect(() => last.jumpTo(-1), throwsRangeError);
    });

    test('not-started queue keeps entries but has no active position', () {
      final queue = PlaybackQueue(
        entries: <PlaybackQueueEntry>[entry('ep1'), entry('ep2')],
      );
      expect(queue.currentIndex, -1);
      expect(queue.hasCurrent, isFalse);
      expect(queue.current, isNull);
      expect(queue.hasNext, isFalse);
      expect(queue.hasPrevious, isFalse);
      expect(queue.jumpTo(0).current!.item.id, 'ep1');
    });

    test('entries are defensively copied into an unmodifiable list', () {
      final source = <PlaybackQueueEntry>[entry('ep1')];
      final queue = PlaybackQueue(entries: source, currentIndex: 0);

      source.add(entry('ep2'));
      expect(queue.length, 1);
      expect(queue.current!.item.id, 'ep1');
      expect(() => queue.entries.add(entry('ep3')), throwsUnsupportedError);
    });

    test('entry reuses MediaItem and carries Stage 2 seed fields', () {
      final item = MediaItem(
        id: 'ep1',
        providerId: 'local',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Episode 1',
        locator: 'D:/anime/ep1.mkv',
        duration: const Duration(minutes: 24),
      );
      final seeded = PlaybackQueueEntry(
        item: item,
        localPath: 'D:/anime/ep1.mkv',
        partialFileHash16Mb: 'aa11bb22',
        duration: const Duration(minutes: 23, seconds: 40),
      );
      expect(seeded.item, same(item));
      expect(seeded.localPath, 'D:/anime/ep1.mkv');
      expect(seeded.partialFileHash16Mb, 'aa11bb22');
      expect(seeded.effectiveDuration, const Duration(minutes: 23, seconds: 40));

      final fallback = PlaybackQueueEntry(item: item);
      expect(fallback.localPath, isNull);
      expect(fallback.partialFileHash16Mb, isNull);
      expect(fallback.effectiveDuration, const Duration(minutes: 24));
    });

    test('completed end state derives canAutoAdvance and next', () {
      final entries = <PlaybackQueueEntry>[
        entry('ep1'),
        entry('ep2'),
        entry('ep3'),
      ];

      final middle = PlaybackEndState.completed(
        queue: PlaybackQueue(entries: entries, currentIndex: 0),
      );
      expect(middle.reason, PlaybackEndReason.completed);
      expect(middle.canAutoAdvance, isTrue);
      expect(middle.next!.item.id, 'ep2');
      expect(middle.message, isEmpty);

      final last = PlaybackEndState.completed(
        queue: PlaybackQueue(entries: entries, currentIndex: 2),
      );
      expect(last.canAutoAdvance, isFalse);
      expect(last.next, isNull);

      final empty = PlaybackEndState.completed(queue: const PlaybackQueue.empty());
      expect(empty.canAutoAdvance, isFalse);
      expect(empty.next, isNull);
    });

    test('error and stopped end states do not auto advance by default', () {
      final failed = PlaybackEndState.error(message: 'decoder failed');
      expect(failed.reason, PlaybackEndReason.error);
      expect(failed.canAutoAdvance, isFalse);
      expect(failed.next, isNull);
      expect(failed.message, 'decoder failed');

      final stopped = PlaybackEndState.stopped();
      expect(stopped.reason, PlaybackEndReason.stopped);
      expect(stopped.canAutoAdvance, isFalse);
      expect(stopped.next, isNull);
      expect(stopped.message, isEmpty);

      // A custom terminal policy may still point at the next entry without
      // granting automatic advancement.
      final custom = PlaybackEndState(
        reason: PlaybackEndReason.error,
        next: entry('ep2'),
      );
      expect(custom.canAutoAdvance, isFalse);
      expect(custom.next!.item.id, 'ep2');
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
