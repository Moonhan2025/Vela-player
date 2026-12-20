import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

void main() {
  testWidgets(
    'Empty home guards against bleed-through and media open reveals Plan B stage & OSD',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final surfaceHost = _FakeSurfaceHost();
      final backend = _FakePlayerBackend(surfaceHost);
      final quality = _FakeQualityEngine();
      final danmaku = _FakeDanmakuPipeline();
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final media = _FakeMediaSourceProvider();

      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: '',
          danmuApiLauncherPath: '',
        ),
        playerBackend: backend,
        qualityEngine: quality,
        danmakuPipeline: danmaku,
        mediaProvider: media,
        identityResolver: media,
        historyStore: history,
      );

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));

      // 1. Empty state must keep Plan B VideoHostWindow hidden and render opaque #0D0D0D home.
      expect(find.byType(EmptyStageHome), findsOneWidget);
      expect(surfaceHost.currentWindowState.isStageVisible, isFalse);
      expect(find.text('打开本地视频'), findsOneWidget);

      // 2. Open a media item -> stage becomes visible BEFORE backend.open() runs.
      const item = MediaItem(
        id: 'ep1',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Test Anime EP01.mkv',
        locator: 'C:/videos/ep01.mkv',
      );
      await controller.openMediaItem(item);
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(EmptyStageHome), findsNothing);
      expect(surfaceHost.currentWindowState.isStageVisible, isTrue);
      expect(backend.stageVisibleAtOpen, isTrue);
      expect(find.text('Test Anime EP01.mkv'), findsAtLeastNWidgets(1));
      expect(find.byType(VelaLeftSlideToast), findsOneWidget);

      // 3. Diagnostics now lives in the control centre (the title bar icon is
      // gone): open settings, switch to the diagnostics rail section, and
      // verify Plan B telemetry fields render.
      expect(find.byIcon(Icons.analytics_outlined), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-updatesAndDiagnostics')),
      );
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('实时遥测'), findsOneWidget);
      expect(find.text('4067078'), findsOneWidget);
      expect(find.text('gpu-next / gpu-next'), findsOneWidget);

      // Close the centred overlay so the OSD (and its danmaku capsule) is
      // reachable again.
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byKey(const ValueKey<String>('control-center-overlay')),
          findsNothing);

      // 4. Send a danmaku comment via the IME capsule & verify left slide-in Toast.
      await tester.enterText(find.byType(TextField), '测试弹幕 120Hz');
      await tester.tap(find.text('发送'));
      await tester.pump(const Duration(milliseconds: 260));
      expect(danmaku.sentComments, hasLength(1));
      expect(danmaku.sentComments.single.text, '测试弹幕 120Hz');
      expect(find.byType(VelaLeftSlideToast), findsOneWidget);
      expect(find.text('已保存到本地'), findsOneWidget);
    },
  );

  void testUnmatched(String name, {required bool shortcuts}) => testWidgets(
    name,
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      http.Response jsonUtf8(String body) => http.Response.bytes(
            utf8.encode(body),
            200,
            headers: const <String, String>{
              'content-type': 'application/json; charset=utf-8',
            },
          );

      var keywordRequests = 0;
      final mockHttp = MockClient((request) async {
        if (request.url.path.endsWith('/api/v2/favorite/list')) {
          return jsonUtf8('{"success":true}');
        }
        if (request.url.path.endsWith('/api/v2/match')) {
          return jsonUtf8('{"isMatched":false,"matches":[]}');
        }
        if (request.url.path.endsWith('/api/v2/search/anime')) {
          keywordRequests++;
          return jsonUtf8(
            '{"animes":[{"bangumiId":"999","animeTitle":"BanG Dream! Ave Mujica","typeDescription":"动漫","episodeCount":13}]}',
          );
        }
        if (request.url.path.endsWith('/api/v2/bangumi/999')) {
          return jsonUtf8(
            '{"bangumi":{"episodes":[{"episodeId":10069,"episodeNumber":"4","episodeTitle":"第4话"}]}}',
          );
        }
        if (request.url.path.endsWith('/api/v2/comment/10069')) {
          return jsonUtf8(
            '{"comments":[{"p":"12.0,1,16777215","m":"Ave Mujica 启动"}]}',
          );
        }
        return http.Response('{}', 404);
      });

      final surfaceHost = _FakeSurfaceHost();
      final backend = _FakePlayerBackend(surfaceHost);
      final quality = _FakeQualityEngine();
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/87654321',
        httpClient: mockHttp,
      );
      final danmaku = VelaDanmakuPipeline(sidecarClient: client);
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final media = _FakeMediaSourceProvider();

      final controller = VelaPlayerController(
        runtimeConfig: const VelaRuntimeConfig(
          ajiRuntimeRoot: '',
          animejanaiConfPath: '',
          defaultHwdec: 'nvdec',
          defaultMediaDir: '',
          danmuApiEndpoint: 'http://127.0.0.1:9321/87654321',
          danmuApiLauncherPath: '',
        ),
        playerBackend: backend,
        qualityEngine: quality,
        danmakuPipeline: danmaku,
        mediaProvider: media,
        identityResolver: media,
        historyStore: history,
      );

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));

      const item = MediaItem(
        id: 'unmatched-1',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Unmatched Clip.mp4',
        locator: 'C:/videos/Unmatched Clip.mp4',
      );
      await tester.runAsync(() async {
        await controller.openMediaItem(item);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(DanmakuSearchDialog), findsNothing);
      expect(tester.testTextInput.isVisible, isFalse);
      expect(controller.danmakuSearchPromptVersion, 0);
      expect(keywordRequests, 0);
      expect(find.text('手动搜索'), findsOneWidget);
      if (shortcuts) {
        for (final (key, slot) in [
          (LogicalKeyboardKey.digit2, 1),
          (LogicalKeyboardKey.digit3, 2),
          (LogicalKeyboardKey.digit4, 3),
          (LogicalKeyboardKey.digit1, 0),
          (LogicalKeyboardKey.digit4, 3),
          (LogicalKeyboardKey.digit2, 1),
          (LogicalKeyboardKey.digit1, 0),
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(quality.activeSlot, slot);
        }
        expect(find.byType(DanmakuSearchDialog), findsNothing);
        expect(keywordRequests, 0);
        return;
      }

      await tester.tap(find.text('手动搜索'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(DanmakuSearchDialog), findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);
      expect(controller.lastSearchPromptAuto, isFalse);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
      expect(keywordRequests, greaterThan(0));
      await tester.tap(find.text('BanG Dream! Ave Mujica'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      await tester.tap(find.text('第4话'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('应用范围'), findsOneWidget);
      await tester.tap(find.text('确认匹配'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(DanmakuSearchDialog), findsNothing);
      expect(danmaku.totalMergedCount, 1);
      expect(danmaku.mergedComments.single.text, 'Ave Mujica 启动');
    },
  );

  testUnmatched('Unmatched sidecar keeps quality shortcuts working',
      shortcuts: true);
  testUnmatched('Unmatched sidecar offers manual search and binds on click',
      shortcuts: false);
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
    if (!_controller.isClosed) {
      _controller.add(_state);
    }
  }

  @override
  Future<bool> toggleFullscreen() async {
    _state = _state.copyWith(isFullscreen: !_state.isFullscreen);
    if (!_controller.isClosed) _controller.add(_state);
    return _state.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async {
    _state = _state.copyWith(isPip: !_state.isPip);
    if (!_controller.isClosed) _controller.add(_state);
    return _state.isPip;
  }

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

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  bool stageVisibleAtOpen = false;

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
    _telemetryController.add(
      const PlaybackTelemetry(
        vo: 'gpu-next',
        currentVo: 'gpu-next',
        gpuApi: 'vulkan',
        hwdec: 'nvdec',
        hwdecCurrent: 'nvdec',
        videoSync: 'display-resample',
        interpolation: true,
        outputWidth: 3840,
        outputHeight: 2160,
      ),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    stageVisibleAtOpen = surfaceHost.currentWindowState.isStageVisible;
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
      position: const Duration(seconds: 12),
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
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => '';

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

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
        QualitySlotSpec(
          slotIndex: 0,
          name: '直通',
          tier: QualityTier.passthrough,
          backend: QualityBackendKind.passthrough,
        ),
      ];

  @override
  int get activeSlot => _slot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 42,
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
  }) async =>
      null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();
  final List<DanmakuComment> sentComments = <DanmakuComment>[];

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
      sentComments;

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    final comment = DanmakuComment(
      id: 'self-${sentComments.length}',
      sourceId: 'user_local',
      timestamp: request.timestamp,
      text: request.text,
      mode: request.mode,
      colorArgb: request.colorArgb,
      isSelf: true,
    );
    sentComments.add(comment);
    return DanmakuSendResult(
      comment: comment,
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

class _FakeMediaSourceProvider
    implements MediaSourceProvider, MediaIdentityResolver {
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
