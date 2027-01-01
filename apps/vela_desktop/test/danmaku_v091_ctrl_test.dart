import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

void main() {
  group('VelaPlayerController ValueNotifier split & PLL clock', () {
    late _FakeBackend backend;
    late LocalWatchHistoryStore history;
    late VelaPlayerController controller;

    setUp(() async {
      backend = _FakeBackend();
      history = LocalWatchHistoryStore(persistToDisk: false);
      controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: backend,
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: _FakePipeline(),
        mediaProvider: _IdentityProvider(),
        identityResolver: _IdentityProvider(),
        historyStore: history,
      );
      await controller.initialize();
    });

    tearDown(() {
      controller.dispose();
    });

    test('position-only, buffered-only, and telemetry ticks do not call notifyListeners',
        () async {
      backend.emitState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: 'ep01.mkv',
          position: Duration(seconds: 1),
          duration: Duration(minutes: 24),
          buffered: Duration(seconds: 5),
        ),
      );
      await pumpEventQueue();

      var controllerNotifications = 0;
      var positionNotifications = 0;
      var telemetryNotifications = 0;
      controller.addListener(() => controllerNotifications++);
      controller.playbackPositionListenable.addListener(
        () => positionNotifications++,
      );
      controller.telemetryListenable.addListener(
        () => telemetryNotifications++,
      );

      // 1. Position-only tick: updates playbackPositionListenable only.
      backend.emitState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: 'ep01.mkv',
          position: Duration(seconds: 2),
          duration: Duration(minutes: 24),
          buffered: Duration(seconds: 5),
        ),
      );
      // 2. Buffered-only tick: updates playbackPositionListenable only.
      backend.emitState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: 'ep01.mkv',
          position: Duration(seconds: 2),
          duration: Duration(minutes: 24),
          buffered: Duration(seconds: 12),
        ),
      );
      // 3. Telemetry tick: updates telemetryListenable only.
      backend.emitTelemetry(
        const PlaybackTelemetry(
          vo: 'gpu-next',
          currentVo: 'gpu-next',
          estimatedVfFps: 47.952,
          outputWidth: 3840,
          outputHeight: 2160,
        ),
      );
      await pumpEventQueue();

      expect(positionNotifications, 2);
      expect(telemetryNotifications, 1);
      expect(controllerNotifications, 0);
      expect(
        controller.playbackPositionListenable.value.buffered,
        const Duration(seconds: 12),
      );
      expect(controller.telemetryListenable.value.outputWidth, 3840);

      // 4. Structural state change (status flip) DOES notify controller.
      backend.emitState(
        const PlaybackState(
          status: PlaybackStatus.paused,
          currentUri: 'ep01.mkv',
          position: Duration(seconds: 2),
          duration: Duration(minutes: 24),
          buffered: Duration(seconds: 12),
        ),
      );
      await pumpEventQueue();

      expect(positionNotifications, 3);
      expect(controllerNotifications, 1);
    });

    test('PLL clock is monotonic under small jitter and hard-syncs on seek/rate',
        () async {
      backend.emitState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: 'ep01.mkv',
          position: Duration(seconds: 10),
          duration: Duration(minutes: 24),
          rate: 1.0,
        ),
      );
      await pumpEventQueue();

      await Future<void>.delayed(const Duration(milliseconds: 25));
      final beforeJitter = controller.interpolatedPosition;

      // Sample slightly behind interpolated position (<120ms) must not jump back.
      backend.emitState(
        PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: 'ep01.mkv',
          position: beforeJitter - const Duration(milliseconds: 30),
          duration: const Duration(minutes: 24),
          rate: 1.0,
        ),
      );
      await pumpEventQueue();
      expect(
        controller.interpolatedPosition,
        greaterThanOrEqualTo(beforeJitter),
      );

      // Explicit seek hard-syncs immediately.
      await controller.seekTo(const Duration(minutes: 5));
      expect(
        (controller.interpolatedPosition - const Duration(minutes: 5)).abs(),
        lessThan(const Duration(milliseconds: 80)),
      );

      // Rate change hard-syncs cleanly.
      await controller.setRate(2.0);
      expect(backend.lastRate, 2.0);
    });

    test('danmaku defaults enable scaleWithScreen and reset preserves it', () {
      expect(controller.danmakuScaleWithScreen, isTrue);
      expect(controller.danmakuFontFamily, 'Microsoft YaHei');

      controller.setDanmakuScaleWithScreen(false);
      expect(controller.danmakuScaleWithScreen, isFalse);

      controller.resetDanmakuStyleDefaults();
      expect(controller.danmakuScaleWithScreen, isTrue);
      expect(controller.danmakuFontFamily, 'Microsoft YaHei');
    });
  });

  group('DanmuApiSidecarClient v0.9.1 precision matching', () {
    test('extraTitles searches Chinese titles, parseEpisodeNumberFromLabel handles 中文/rejects SP, and fetchEpisodeByBangumiId skips search',
        () async {
      const server = 'http://127.0.0.1:9321';
      final requestedPaths = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: server,
        httpClient: MockClient((request) async {
          requestedPaths.add(request.url.toString());
          if (request.url.path == '/api/v2/search/anime') {
            final kw = request.url.queryParameters['keyword'] ?? '';
            if (kw == '葬送的芙莉莲') {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode(<String, Object?>{
                    'animes': <Object?>[
                      <String, Object?>{
                        'bangumiId': 400602,
                        'animeTitle': '葬送的芙莉莲',
                        'episodeCount': 28,
                      },
                    ],
                  }),
                ),
                200,
              );
            }
            return http.Response('{"animes":[]}', 200);
          }
          if (request.url.path == '/api/v2/bangumi/400602') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(<String, Object?>{
                  'bangumi': <String, Object?>{
                    'episodes': <Object?>[
                      <String, Object?>{
                        'episodeId': 40060200,
                        'episodeNumber': 'SP1',
                        'episodeTitle': '特别篇',
                      },
                      <String, Object?>{
                        'episodeId': 400602125,
                        'episodeNumber': '12.5',
                        'episodeTitle': '总集篇',
                      },
                      <String, Object?>{
                        'episodeId': 40060212,
                        'episodeNumber': '第十二话',
                        'episodeTitle': '真正的勇者',
                      },
                    ],
                  },
                }),
              ),
              200,
            );
          }
          if (request.url.path == '/api/v2/comment/40060212') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(<String, Object?>{
                  'comments': <Object?>[
                    <String, Object?>{'p': '5.0,1,16777215', 'm': '好听'},
                  ],
                }),
              ),
              200,
            );
          }
          return http.Response('{"comments":[]}', 200);
        }),
      );
      addTearDown(client.dispose);

      // 1. `extraTitles` brings in Chinese title when filename is romaji.
      final matched = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '[ANi] Sousou no Frieren - 12 [1080p].mkv',
        fallbackTitle: 'Sousou no Frieren',
        fallbackEpisodeNumber: 12,
        extraTitles: const <String>['葬送的芙莉莲'],
      );
      expect(matched, isNotNull);
      expect(matched!.episodeId, 40060212);
      expect(matched.bangumiId, 400602);
      expect(matched.bangumiTitle, '葬送的芙莉莲');

      // 2. Direct series-bound fetch skips `/api/v2/search/anime` completely.
      requestedPaths.clear();
      final direct = await client.fetchEpisodeByBangumiId(
        sourceId: 'danmu_api',
        bangumiId: 400602,
        episodeNumber: 12,
        bangumiTitle: '葬送的芙莉莲',
        serverUrl: server,
      );
      expect(direct, isNotNull);
      expect(direct!.episodeId, 40060212);
      expect(
        requestedPaths.any((url) => url.contains('/api/v2/search/anime')),
        isFalse,
      );

      // 3. SP1 and 12.5 are rejected (do not falsely match ep 1 or ep 12).
      final episodes = await client.fetchBangumiEpisodes('400602');
      expect(episodes[0].parsedEpisodeNumber, isNull);
      expect(episodes[1].parsedEpisodeNumber, isNull);
      expect(episodes[2].parsedEpisodeNumber, 12);
    });
  });

  group('VelaPlayerController Bangumi silent retry & series propagation', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_v091_ctrl_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('Bangumi late backfill runs ONE generation-fenced silent retry without double toast',
        () async {
      final bangumiGate = Completer<List<BangumiSubjectCandidate>>();
      final pipeline = _RecordingDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        onMatch: (extraTitles) async {
          if (extraTitles.contains('葬送的芙莉莲')) {
            return _sampleMatch(episodeId: 7701, label: '葬送的芙莉莲 · 第1话');
          }
          return null;
        },
      );
      addTearDown(pipeline.dispose);

      const item = MediaItem(
        id: 'ep1',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: '[ANi] Sousou no Frieren - 01 [1080p].mkv',
        locator: '[ANi] Sousou no Frieren - 01 [1080p].mkv',
      );
      const identity = MediaEpisodeIdentity(
        episodeKey: 'key-ep1',
        series: MediaIdentity(
          canonicalId: 'sousou no frieren',
          title: 'Sousou no Frieren',
        ),
        episodeIndex: 1,
      );

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: _FakeBackend(),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: _IdentityProvider(identity: identity),
        identityResolver: _IdentityProvider(identity: identity),
        historyStore: history,
        titleMatcher: BangumiTitleMatcher(
          client: _ControlledBangumiClient((_) => bangumiGate.future),
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      final toasts = <int>[];
      controller.toastListenable.addListener(() {
        final toast = controller.activeToast;
        if (toast != null && toast.title.startsWith('弹幕加载成功')) {
          if (!toasts.contains(toast.id)) {
            toasts.add(toast.id);
          }
        }
      });

      await controller.openMediaItem(item, showToast: false);
      await _waitFor(() => pipeline.matchCalls.length == 1);
      // Initial auto-match missed using only romaji title.
      expect(pipeline.matchCalls.single, isEmpty);
      expect(pipeline.totalMergedCount, 0);

      // Now Bangumi resolves Chinese title `葬送的芙莉莲`.
      bangumiGate.complete(const <BangumiSubjectCandidate>[
        BangumiSubjectCandidate(
          id: 400602,
          name: 'Sousou no Frieren',
          nameCn: '葬送的芙莉莲',
        ),
      ]);
      await _waitFor(() => pipeline.totalMergedCount == 1);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 40));

      // Exactly ONE silent retry (second match call), ONE remote apply, ONE toast.
      expect(pipeline.matchCalls, hasLength(2));
      expect(pipeline.matchCalls.last, contains('葬送的芙莉莲'));
      expect(pipeline.applyRemoteCount, 1);
      expect(toasts, hasLength(1));
    });

    test('manual bind saves series binding and propagates to sibling episode without title search',
        () async {
      final bindingStore = InMemoryDanmakuBindingCacheStore();
      final pipeline = _RecordingDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        onFetchSeriesBound: (bangumiId, episodeNumber) async {
          if (bangumiId == 400602 && episodeNumber == 2) {
            return _sampleMatch(
              episodeId: 7702,
              label: '葬送的芙莉莲 · 第2话',
              bangumiId: 400602,
              bangumiTitle: '葬送的芙莉莲',
            );
          }
          return null;
        },
      );
      addTearDown(pipeline.dispose);

      const ep1 = MediaItem(
        id: 'ep1',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Frieren - 01.mkv',
        locator: 'Frieren - 01.mkv',
      );
      const ep2 = MediaItem(
        id: 'ep2',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Frieren - 02.mkv',
        locator: 'Frieren - 02.mkv',
      );
      final provider = _MappingIdentityProvider(<String, MediaEpisodeIdentity>{
        'Frieren - 01.mkv': const MediaEpisodeIdentity(
          episodeKey: 'key-ep1',
          series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren'),
          episodeIndex: 1,
        ),
        'Frieren - 02.mkv': const MediaEpisodeIdentity(
          episodeKey: 'key-ep2',
          series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren'),
          episodeIndex: 2,
        ),
      });

      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: _FakeBackend(),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: provider,
        identityResolver: provider,
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        danmakuBindingCache: bindingStore,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(ep1, showToast: false);
      await pumpEventQueue();

      final bound = await controller.bindDanmakuEpisode(
        episodeId: 7701,
        label: '葬送的芙莉莲 · 第1话',
        serverUrl: 'http://127.0.0.1:9321',
        serverLabel: 'danmu_api',
        bangumiId: 400602,
        bangumiTitle: '葬送的芙莉莲',
      );
      expect(bound, isTrue);
      await pumpEventQueue();

      final seriesBinding = bindingStore.getSeries('frieren');
      expect(seriesBinding, isNotNull);
      expect(seriesBinding!.bangumiId, 400602);
      expect(seriesBinding.isManual, isTrue);

      pipeline.matchCalls.clear();
      pipeline.seriesBoundCalls.clear();

      await controller.openMediaItem(ep2, showToast: false);
      await _waitFor(() => pipeline.lastMatchedEpisodeId == 7702);
      await pumpEventQueue();

      expect(
        pipeline.seriesBoundCalls,
        equals(<(int, int)>[(400602, 2)]),
      );
      expect(pipeline.matchCalls, isEmpty);
    });

    test('cold-start warmup timeout triggers post-warmup recovery instead of silently failing',
        () async {
      var warmupCalls = 0;
      final warmupCompleter = Completer<bool>();
      final pipeline = _RecordingDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
        onEnsureSidecar: () {
          warmupCalls++;
          return warmupCompleter.future;
        },
        onMatch: (_) async => _sampleMatch(
          episodeId: 8801,
          label: '冷启动恢复 · 第1话',
        ),
      );
      addTearDown(pipeline.dispose);

      late DanmakuAutoLoadCoordinator coordinator;
      coordinator = DanmakuAutoLoadCoordinator(
        budgets: const DanmakuLoadBudgetConfig(
          localSidecarBudget: Duration(milliseconds: 20),
          totalRemoteBudget: Duration(milliseconds: 40),
        ),
      );

      const item = MediaItem(
        id: 'ep1',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Frieren - 01.mkv',
        locator: 'Frieren - 01.mkv',
      );
      final controller = VelaPlayerController(
        runtimeConfig: _runtimeConfig,
        playerBackend: _FakeBackend(),
        qualityEngine: _FakeQualityEngine(),
        danmakuPipeline: pipeline,
        mediaProvider: _IdentityProvider(),
        identityResolver: _IdentityProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
        danmakuAutoLoad: coordinator,
      );
      addTearDown(controller.dispose);
      await controller.initialize();

      await controller.openMediaItem(item, showToast: false);
      // Let the 40ms remote budget expire while warmup is still pending.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(warmupCalls, greaterThan(0));
      expect(pipeline.matchCalls, isEmpty);
      expect(controller.danmakuSearchPromptVersion, 0);

      // Now sidecar finishes cold-starting.
      warmupCompleter.complete(true);
      await _waitFor(() => pipeline.totalMergedCount == 1);
      await pumpEventQueue();

      expect(pipeline.lastMatchedEpisodeId, 8801);
      expect(controller.danmakuSearchPromptVersion, 0);
    });
  });

  group('DanmakuCanvasOverlay LRU cache, saveLayer removal & dynamic look-behind',
      () {
    testWidgets(
        'defaults use Microsoft YaHei UI + scaleWithScreen and widget opacity retains sprites',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final comments = <DanmakuComment>[
        // One persistent fixed comment visible across both frames.
        const DanmakuComment(
          id: 'active-fixed',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 1),
          text: '常驻置顶弹幕',
          mode: DanmakuMode.topFixed,
          colorArgb: 0xFFFFFFFF,
        ),
        // 350 unique scrolling comments appearing in a dense burst.
        for (var i = 0; i < 350; i++)
          DanmakuComment(
            id: 'c-$i',
            sourceId: 'danmu_api',
            timestamp: Duration(milliseconds: 1000 + i * 10),
            text: '弹幕内容_$i',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
      ];

      final pipeline = _OverlayPipeline(comments);
      addTearDown(pipeline.dispose);

      final position = ValueNotifier<Duration>(const Duration(seconds: 5));
      addTearDown(position.dispose);

      var opacity = 0.38;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              return SizedBox(
                width: 1280,
                height: 720,
                child: DanmakuCanvasOverlay(
                  repaintListenable: position,
                  pipeline: pipeline,
                  positionProvider: () => position.value,
                  visible: true,
                  opacity: opacity,
                  displayAreaFraction: 1.0,
                  maxVisibleLanes: 24,
                  maxScreenDanmaku: 400,
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();

      final overlayWidget = tester.widget<DanmakuCanvasOverlay>(
        find.byType(DanmakuCanvasOverlay),
      );
      expect(overlayWidget.fontFamily, 'Microsoft YaHei UI');
      expect(overlayWidget.scaleWithScreen, isTrue);

      final debugHandle = tester.state(find.byType(DanmakuCanvasOverlay))
          as DanmakuCanvasOverlayDebugHandle;

      // Dynamic look-behind should be tightly bounded well below 120s.
      expect(debugHandle.maxItemLifetimeSec, greaterThanOrEqualTo(8.0));
      expect(debugHandle.maxItemLifetimeSec, lessThan(40.0));

      final initialCount = debugHandle.spriteCacheLength;
      expect(initialCount, greaterThan(0));
      final initialKeys = debugHandle.spriteCacheKeys;
      expect(
        initialKeys.any((k) => k.startsWith('常驻置顶弹幕|')),
        isTrue,
      );

      // Opacity change must NOT wipe cached sprites.
      setHostState(() => opacity = 0.85);
      await tester.pump();
      expect(debugHandle.spriteCacheLength, greaterThanOrEqualTo(initialCount));
      expect(debugHandle.spriteCacheKeys, containsAll(initialKeys));

      // Replace the timeline at t=5s and verify the fixed comment is redrawn.
      final extraComments = <DanmakuComment>[
        const DanmakuComment(
          id: 'active-fixed',
          sourceId: 'danmu_api',
          timestamp: Duration(seconds: 5),
          text: '常驻置顶弹幕',
          mode: DanmakuMode.topFixed,
          colorArgb: 0xFFFFFFFF,
        ),
        for (var i = 0; i < 360; i++)
          DanmakuComment(
            id: 'burst-$i',
            sourceId: 'danmu_api',
            timestamp: Duration(milliseconds: 5000 + i),
            text: '新弹幕_$i',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
      ];
      pipeline.setComments(extraComments);
      position.value = const Duration(seconds: 6);
      await tester.pump();

      expect(debugHandle.rasterCacheBytes, lessThanOrEqualTo(24 * 1024 * 1024));
      expect(
        debugHandle.spriteCacheKeys.any((k) => k.startsWith('常驻置顶弹幕|')),
        isTrue,
      );
    });
  });
}

DanmuMatchFetchResult _sampleMatch({
  required int episodeId,
  required String label,
  int? bangumiId,
  String? bangumiTitle,
}) {
  return DanmuMatchFetchResult(
    label: label,
    episodeId: episodeId,
    comments: const <DanmakuComment>[
      DanmakuComment(
        id: 'm-1',
        sourceId: 'danmu_api',
        timestamp: Duration(seconds: 3),
        text: '测试弹幕',
        mode: DanmakuMode.scrollRtl,
        colorArgb: 0xFFFFFFFF,
      ),
    ],
    serverUrl: 'http://127.0.0.1:9321',
    serverLabel: 'danmu_api',
    bangumiId: bangumiId,
    bangumiTitle: bangumiTitle,
  );
}

Future<void> _waitFor(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within 5s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _ControlledBangumiClient implements BangumiSearchClient {
  _ControlledBangumiClient(this._handler);

  final Future<List<BangumiSubjectCandidate>> Function(String) _handler;

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword) =>
      _handler(cleanKeyword);
}

class _RecordingDanmakuPipeline extends VelaDanmakuPipeline {
  _RecordingDanmakuPipeline({
    required super.userDanmakuDir,
    this.onEnsureSidecar,
    this.onMatch,
    this.onFetchSeriesBound,
  });

  final Future<bool> Function()? onEnsureSidecar;
  final Future<DanmuMatchFetchResult?> Function(List<String> extraTitles)?
      onMatch;
  final Future<DanmuMatchFetchResult?> Function(int bangumiId, int ep)?
      onFetchSeriesBound;

  final List<List<String>> matchCalls = <List<String>>[];
  final List<(int, int)> seriesBoundCalls = <(int, int)>[];
  int applyRemoteCount = 0;

  @override
  bool get canQuerySidecar => true;

  @override
  Future<bool> ensureSidecarAvailable() async {
    final handler = onEnsureSidecar;
    if (handler != null) return handler();
    return true;
  }

  @override
  Future<List<DanmakuComment>> fetchSidecarComments(
    int episodeId, {
    DanmuMatchRun? execution,
    String? serverUrl,
    Duration? timeoutOverride,
  }) async =>
      const <DanmakuComment>[];

  @override
  Future<DanmuMatchFetchResult?> fetchSeriesBoundSidecarEpisode({
    DanmuMatchRun? execution,
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    seriesBoundCalls.add((bangumiId, episodeNumber));
    final handler = onFetchSeriesBound;
    if (handler != null) return handler(bangumiId, episodeNumber);
    return null;
  }

  @override
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) async {
    final extraTitles = context?.aliases ?? const <String>[];
    matchCalls.add(List<String>.of(extraTitles));
    final handler = onMatch;
    if (handler != null) return handler(extraTitles);
    return null;
  }

  @override
  Future<DanmakuLoadResult> bindSidecarEpisode({
    DanmuMatchRun? execution,
    required String episodeKey,
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
    Duration? mediaDuration,
  }) {
    return applyRemoteComments(
      episodeKey: episodeKey,
      comments: _sampleMatch(
        episodeId: episodeId,
        label: label,
        bangumiId: bangumiId,
        bangumiTitle: bangumiTitle,
      ).comments,
      label: label,
      serverUrl: serverUrl ?? '',
      serverLabel: serverLabel ?? '',
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
    );
  }

  @override
  Future<DanmakuLoadResult> applyRemoteArchiveComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
    String? mediaCanonicalId,
    DanmakuVersionFence? expectedFence,
    String? platformId,
    String? canonicalTargetKey,
    bool persistToArchive = true,
    bool manualBinding = false,
  }) {
    applyRemoteCount++;
    return super.applyRemoteArchiveComments(
      mediaCanonicalId: mediaCanonicalId,
      expectedFence: expectedFence,
      platformId: platformId,
      canonicalTargetKey: canonicalTargetKey,
      persistToArchive: persistToArchive,
      manualBinding: manualBinding,
      episodeKey: episodeKey,
      comments: comments,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      sourceId: sourceId,
    );
  }
}

class _OverlayPipeline extends VelaDanmakuPipeline {
  _OverlayPipeline(List<DanmakuComment> initial) {
    setComments(initial);
  }

  void setComments(List<DanmakuComment> comments) {
    unawaited(
      applyRemoteComments(
        episodeKey: 'overlay-test',
        comments: comments,
        label: 'test',
        serverUrl: '',
        serverLabel: '',
      ),
    );
  }
}

class _FakeBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final _host = _FakeSurfaceHost();
  double? lastRate;

  void emitState(PlaybackState state) {
    if (!_stateController.isClosed) _stateController.add(state);
  }

  void emitTelemetry(PlaybackTelemetry telemetry) {
    if (!_telemetryController.isClosed) _telemetryController.add(telemetry);
  }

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
  Future<void> setRate(double rate) async {
    lastRate = rate;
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
  }) async =>
      null;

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

class _IdentityProvider implements MediaSourceProvider, MediaIdentityResolver {
  _IdentityProvider({this.identity});

  final MediaEpisodeIdentity? identity;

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
      identity;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      identity;
}

class _MappingIdentityProvider extends _IdentityProvider {
  _MappingIdentityProvider(this._map);

  final Map<String, MediaEpisodeIdentity> _map;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async =>
      _map[item.locator];
}
