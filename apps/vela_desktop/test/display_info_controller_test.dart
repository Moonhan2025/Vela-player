import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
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
  displayTitle: '[ANi] Frieren - 01 [1080p].mkv',
  locator: '[ANi] Frieren - 01 [1080p].mkv',
);

const _frierenCandidate = BangumiSubjectCandidate(
  id: 400602,
  name: 'Frieren',
  nameCn: '葬送的芙莉莲',
);

void main() {
  late _FakeBackend backend;
  late _FakeBangumiClient client;
  late LocalWatchHistoryStore history;
  late VelaPlayerController controller;

  setUp(() async {
    backend = _FakeBackend();
    client = _FakeBangumiClient(
      (keyword) async => <BangumiSubjectCandidate>[_frierenCandidate],
    );
    history = LocalWatchHistoryStore(persistToDisk: false);
    controller = VelaPlayerController(
      runtimeConfig: _runtimeConfig,
      playerBackend: backend,
      qualityEngine: _FakeQualityEngine(),
      danmakuPipeline: _FakePipeline(),
      mediaProvider: _FakeProvider(),
      identityResolver: _FakeProvider(),
      historyStore: history,
      titleMatcher: BangumiTitleMatcher(
        client: client,
        overrideStore: history,
        minRequestInterval: Duration.zero,
      ),
    );
    await controller.initialize();
  });

  tearDown(() {
    controller.dispose();
  });

  group('open-path display info', () {
    test('filename fallback is synchronous; backfill never notifies listeners',
        () async {
      final gate = Completer<List<BangumiSubjectCandidate>>();
      client.handler = (keyword) => gate.future;

      await controller.openMediaItem(_item, showToast: false);
      // Drain the pre-existing open-path background work (danmaku load and
      // recommendation refresh legitimately notify) before counting.
      await pumpEventQueue();
      final primed = controller.displayInfoListenable.value;
      expect(primed, hasLength(1));
      final info = primed.values.single;
      expect(info.source, DisplayTitleSource.filenameFallback);
      expect(info.originalFileName, '[ANi] Frieren - 01 [1080p].mkv');

      var notifications = 0;
      controller.addListener(() => notifications++);
      gate.complete(<BangumiSubjectCandidate>[_frierenCandidate]);
      await pumpEventQueue();

      expect(notifications, 0);
      final resolved = controller.displayInfoListenable.value.values.single;
      expect(resolved.source, DisplayTitleSource.bangumiMatched);
      expect(resolved.primaryTitle, '葬送的芙莉莲');
      expect(resolved.bangumiSubjectId, 400602);
      expect(resolved.hasDistinctSubtitle, isTrue);
    });

    test('SP/OVA items stay on filename fallback without any query', () async {
      controller.requestDisplayInfoForPaths(
        <String>['/media/anime/Frieren/[ANi] Frieren - SP01 [1080p].mkv'],
      );
      await pumpEventQueue();
      final info = controller.displayInfoListenable.value.values.single;
      expect(info.source, DisplayTitleSource.filenameFallback);
      expect(info.isSpecialOrExtra, isTrue);
      expect(client.queries, isEmpty);
    });

    test('closeCurrentMedia clears all display entries', () async {
      await controller.openMediaItem(_item, showToast: false);
      await pumpEventQueue();
      expect(controller.displayInfoListenable.value, isNotEmpty);
      await controller.closeCurrentMedia();
      expect(controller.displayInfoListenable.value, isEmpty);
    });
  });

  group('episode drawer on-demand resolution', () {
    test('visible same-folder paths share one query and zero notifications',
        () async {
      const paths = <String>[
        '/media/anime/Frieren/[ANi] Frieren - 01 [1080p].mkv',
        '/media/anime/Frieren/[ANi] Frieren - 02 [1080p].mkv',
      ];
      controller.requestDisplayInfoForPaths(paths);
      expect(controller.displayInfoListenable.value, hasLength(2));

      var notifications = 0;
      controller.addListener(() => notifications++);
      await pumpEventQueue();

      expect(notifications, 0);
      expect(client.queries, hasLength(1));
      for (final info in controller.displayInfoListenable.value.values) {
        expect(info.source, DisplayTitleSource.bangumiMatched);
        expect(info.primaryTitle, '葬送的芙莉莲');
      }

      // Re-requesting already-primed paths never re-queries.
      controller.requestDisplayInfoForPaths(paths);
      await pumpEventQueue();
      expect(client.queries, hasLength(1));
      expect(notifications, 0);
    });
  });

  group('setManualMediaDisplayTitle', () {
    test('applies and restores default without notifyListeners', () async {
      await controller.openMediaItem(_item, showToast: false);
      await pumpEventQueue();
      final key = controller.displayInfoListenable.value.keys.single;

      var notifications = 0;
      controller.addListener(() => notifications++);

      await controller.setManualMediaDisplayTitle(key, '我的芙莉莲');
      var info = controller.displayInfoListenable.value[key]!;
      expect(info.source, DisplayTitleSource.manualOverride);
      expect(info.primaryTitle, '我的芙莉莲');
      expect(history.getManualTitle(key), '我的芙莉莲');
      expect(notifications, 0);

      await controller.setManualMediaDisplayTitle(key, null);
      await pumpEventQueue();
      info = controller.displayInfoListenable.value[key]!;
      expect(info.source, DisplayTitleSource.bangumiMatched);
      expect(info.primaryTitle, '葬送的芙莉莲');
      expect(history.getManualTitle(key), isNull);
      expect(notifications, 0);
    });

    test('manual rename during an in-flight lookup is never clobbered',
        () async {
      final gate = Completer<List<BangumiSubjectCandidate>>();
      client.handler = (keyword) => gate.future;
      await controller.openMediaItem(_item, showToast: false);
      final key = controller.displayInfoListenable.value.keys.single;

      await controller.setManualMediaDisplayTitle(key, '手动改名');
      gate.complete(<BangumiSubjectCandidate>[_frierenCandidate]);
      await pumpEventQueue();

      final info = controller.displayInfoListenable.value[key]!;
      expect(info.source, DisplayTitleSource.manualOverride);
      expect(info.primaryTitle, '手动改名');
    });

    test('unknown identity key persists the override for the next open',
        () async {
      await controller.setManualMediaDisplayTitle('md5-unknown', '预置标题');
      expect(history.getManualTitle('md5-unknown'), '预置标题');
      expect(controller.displayInfoListenable.value, isEmpty);
    });
  });

  group('readEngineProperty', () {
    test('passes through backend values and maps null to empty string',
        () async {
      backend.properties['width'] = '3840';
      expect(await controller.readEngineProperty('width'), '3840');
      expect(await controller.readEngineProperty('missing'), '');
    });
  });
}

class _FakeBangumiClient implements BangumiSearchClient {
  _FakeBangumiClient(this.handler);

  Future<List<BangumiSubjectCandidate>> Function(String keyword) handler;
  final List<String> queries = <String>[];

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) {
    queries.add(cleanKeyword);
    return handler(cleanKeyword);
  }
}

class _FakeBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final _host = _FakeSurfaceHost();

  final Map<String, String> properties = <String, String>{};

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => const PlaybackState();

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
  Future<String?> getEngineProperty(String name) async => properties[name];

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

  static const _slots = <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
  ];

  @override
  List<QualitySlotSpec> get availableSlots => _slots;

  @override
  int get activeSlot => 0;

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
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(targetSlot: slotIndex, succeeded: true, elapsedMs: 1);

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