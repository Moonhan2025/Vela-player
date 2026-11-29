import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/playback_end_overlay.dart';

void main() {
  testWidgets(
    'episode drawer reuses sibling queue order, current index and progress',
    (WidgetTester tester) async {
      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_queue_drawer_',
        );
        for (final name in <String>[
          'Show EP01.mkv',
          'Show EP02.mkv',
          'Show EP03.mkv',
        ]) {
          await File(p.join(created.path, name))
              .writeAsBytes(const <int>[0, 1, 2]);
        }
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final paths = <String>[
        for (final name in <String>[
          'Show EP01.mkv',
          'Show EP02.mkv',
          'Show EP03.mkv',
        ])
          p.join(dir.path, name).replaceAll('\\', '/'),
      ];

      final history = LocalWatchHistoryStore(persistToDisk: false);

      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      // initialize() reloads history from disk, so seed progress afterwards.
      await tester.runAsync(() async {
        await controller.initialize();
        await history.upsert(
          RecentWatchEntry(
            locator: paths[0],
            displayTitle: 'Show EP01.mkv',
            episodeKey: 'ep1',
            lastPosition: const Duration(minutes: 7),
            duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.now(),
          ),
        );
        await history.upsert(
          RecentWatchEntry(
            locator: paths[2],
            displayTitle: 'Show EP03.mkv',
            episodeKey: 'ep3',
            lastPosition: const Duration(minutes: 24),
            duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.now(),
          ),
        );
        final item = await provider.createMediaItemFromPath(paths[1]);
        await controller.openMediaItem(item);
      });

      final queue = controller.localQueueSnapshot();
      expect(queue.length, 3);
      expect(queue.currentIndex, 1);
      expect(queue.current?.item.displayTitle, 'Show EP02.mkv');
      expect(queue.hasNext, isTrue);
      expect(queue.next?.localPath, paths[2]);
      expect(
        controller.recentEntryForLocator(paths[0])?.progress,
        closeTo(7 / 24, 0.001),
      );
      expect(controller.playbackEndState, isNull);

      var closed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: controller,
                    onClose: () => closed = true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));

      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      expect(find.text('选集'), findsOneWidget);
      expect(find.textContaining('共 3 个视频'), findsOneWidget);
      expect(find.text('Show EP02'), findsOneWidget);
      expect(find.textContaining('正在播放'), findsOneWidget);
      expect(find.textContaining('29%'), findsOneWidget);
      expect(find.textContaining('已看完 · 100%'), findsOneWidget);

      // Clicking the scrim only closes the drawer (no media action at all).
      await tester.tapAt(const Offset(20, 300));
      await tester.pump();
      expect(closed, isTrue);

      // Esc is handled by the drawer's own focus scope as well.
      closed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: controller,
                    onClose: () => closed = true,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(closed, isTrue);
    },
  );

  testWidgets(
    'completed state survives a trailing buffering/paused event',
    (WidgetTester tester) async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = _FakeMediaSourceProvider();
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.runAsync(() async {
        await controller.initialize();
        await controller.openMediaItem(
          const MediaItem(
            id: 'latch-ep',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'Latch Episode.mkv',
            locator: 'C:/videos/Latch Episode.mkv',
          ),
        );
      });

      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 20));
      expect(controller.playbackEndState, isNotNull);

      // media_kit follows completed=true with buffering=false; the backend
      // maps that to paused. The end page/card must not disappear.
      backend.emitStatus(PlaybackStatus.paused);
      await tester.pump(const Duration(milliseconds: 20));
      expect(
        controller.playbackEndState,
        isNotNull,
        reason: 'terminal completed state must be latched',
      );

      backend.emitStatus(PlaybackStatus.playing);
      await tester.pump(const Duration(milliseconds: 20));
      expect(controller.playbackEndState, isNull);
    },
  );

  test('auto-next preference persists in a separate settings JSON', () async {
    final dir = await Directory.systemTemp.createTemp('vela_settings_');
    addTearDown(() => dir.delete(recursive: true));
    final path = p.join(dir.path, 'vela_settings.json');

    final first = AppSettingsStore(stateFilePath: path);
    await first.load();
    expect(first.autoNextEpisode, isTrue);
    await first.setAutoNextEpisode(false);

    final second = AppSettingsStore(stateFilePath: path);
    await second.load();
    expect(second.autoNextEpisode, isFalse);

    final decoded =
        jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
    expect(decoded['version'], 1);
    expect(
      (decoded['playback']! as Map<String, Object?>)['autoNextEpisode'],
      isFalse,
    );
    // The watch-history file must not be touched by settings writes.
    expect(File(p.join(dir.path, 'vela_state.json')).existsSync(), isFalse);
  });

  testWidgets(
    'end page shows without stopping the host and replay/queue keep it alive',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: _FakeMediaSourceProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));

      const item = MediaItem(
        id: 'only-ep',
        providerId: 'fake',
        kind: MediaSourceKind.localFile,
        displayTitle: 'Only Episode.mkv',
        locator: 'C:/videos/Only Episode.mkv',
      );
      await controller.openMediaItem(item);
      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 80));

      // Merely showing the end page must not stop playback or hide the stage.
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsOneWidget,
      );
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);
      expect(
        find.byKey(const ValueKey<String>('auto-next-card')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey<String>('end-queue')));
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsOneWidget,
      );
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(milliseconds: 260));
      expect(
        find.byKey(const ValueKey<String>('episode-queue-drawer')),
        findsNothing,
      );

      await tester.tap(find.byKey(const ValueKey<String>('end-replay')));
      await tester.pump();
      expect(backend.seekCalls.last, Duration.zero);
      expect(backend.playCount, 1);
      expect(backend.stopCount, 0);
      expect(controller.mediaVisible, isTrue);

      // Returning home is an explicit user action and may stop the backend.
      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tap(find.byKey(const ValueKey<String>('end-home')));
      await tester.pump(const Duration(milliseconds: 80));
      expect(backend.stopCount, 1);
      expect(controller.mediaVisible, isFalse);
    },
  );

  testWidgets('auto-next card counts down, toggles and cancels', (
    WidgetTester tester,
  ) async {
    var played = 0;
    var cancelled = 0;
    bool? toggled;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: AutoNextEpisodeCard(
              nextTitle: 'Show EP02',
              autoNextEnabled: true,
              countdownSeconds: 3,
              onToggleAutoNext: (value) => toggled = value,
              onPlayNext: () => played++,
              onCancel: () => cancelled++,
            ),
          ),
        ),
      ),
    );
    expect(find.text('Show EP02'), findsOneWidget);
    expect(find.text('3 秒后自动播放'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('auto-next-switch')));
    await tester.pump();
    expect(toggled, isFalse);

    await tester.tap(find.byKey(const ValueKey<String>('auto-next-cancel')));
    await tester.pump();
    expect(cancelled, 1);

    await tester.pump(const Duration(seconds: 1));
    expect(find.text('2 秒后自动播放'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(played, 1);
  });

  testWidgets('auto-next card stays idle when the switch is off', (
    WidgetTester tester,
  ) async {
    var played = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: AutoNextEpisodeCard(
              nextTitle: 'Show EP02',
              autoNextEnabled: false,
              countdownSeconds: 2,
              onToggleAutoNext: (_) {},
              onPlayNext: () => played++,
              onCancel: () {},
            ),
          ),
        ),
      ),
    );

    expect(find.text('自动下一集已关闭，等待手动操作'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(played, 0);
    expect(find.text('自动下一集已关闭，等待手动操作'), findsOneWidget);
  });

  testWidgets(
    'auto-next card only appears when a same-folder next episode exists',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final createdDir = await tester.runAsync<Directory>(() async {
        final created = await Directory.systemTemp.createTemp(
          'vela_auto_next_',
        );
        await File(p.join(created.path, 'Show EP01.mkv'))
            .writeAsBytes(const <int>[0]);
        await File(p.join(created.path, 'Show EP02.mkv'))
            .writeAsBytes(const <int>[0]);
        return created;
      });
      final dir = createdDir!;
      addTearDown(() => dir.deleteSync(recursive: true));
      final ep1 = p.join(dir.path, 'Show EP01.mkv').replaceAll('\\', '/');

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final provider = LocalFileMediaSourceProvider(historyStore: history);
      final backend = _FakePlayerBackend();
      final controller = _buildController(
        backend: backend,
        mediaProvider: provider,
        historyStore: history,
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() async {
        final item = await provider.createMediaItemFromPath(ep1);
        await controller.openMediaItem(item);
      });
      await tester.pump(const Duration(milliseconds: 100));
      expect(controller.hasNextLocalEpisode, isTrue);

      backend.emitCompleted();
      await tester.pump(const Duration(milliseconds: 80));

      expect(
        find.byKey(const ValueKey<String>('auto-next-card')),
        findsOneWidget,
      );
      expect(find.text('Show EP02'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey<String>('auto-next-cancel')));
      await tester.pump(const Duration(milliseconds: 80));
      expect(
        find.byKey(const ValueKey<String>('auto-next-card')),
        findsNothing,
      );
      // Cancel only hides the card; the lightweight end page stays and the
      // Plan B host keeps playing the last frame.
      expect(
        find.byKey(const ValueKey<String>('playback-end-overlay')),
        findsOneWidget,
      );
      expect(controller.mediaVisible, isTrue);
      expect(backend.stopCount, 0);
    },
  );

  testWidgets(
    'danmaku search guides romaji/English aliases when Chinese misses',
    (WidgetTester tester) async {
      final controller = _buildSearchController(
        MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            return _jsonUtf8('{"animes":[]}');
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: '',
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '孤独摇滚');
      await tester.tap(find.text('搜索'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();

      expect(find.textContaining('未搜到相关番剧'), findsOneWidget);
      expect(find.textContaining('中文关键词无结果时可尝试罗马音或英文别名'), findsOneWidget);
      expect(find.textContaining('Bocchi the Rock'), findsOneWidget);
    },
  );

  testWidgets(
    'danmaku search calibrates episode numbers against episodeCount',
    (WidgetTester tester) async {
      final controller = _buildSearchController(
        MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8('{"success":true}');
          }
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            return _jsonUtf8(
              '{"animes":[{"bangumiId":"999","animeTitle":"Bocchi the Rock!",'
              '"typeDescription":"动漫","episodeCount":13}]}',
            );
          }
          if (request.url.path.endsWith('/api/v2/bangumi/999')) {
            return _jsonUtf8(
              '{"bangumi":{"episodes":[{"episodeId":10069,"episodeNumber":"4",'
              '"episodeTitle":"第4话"}]}}',
            );
          }
          return http.Response('{}', 404);
        }),
      );
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuSearchDialog(
              controller: controller,
              initialKeyword: 'Bocchi the Rock',
              guessedEpisodeNumber: 14,
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      await tester.tap(find.text('Bocchi the Rock!'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(
        find.byKey(const ValueKey<String>('danmaku-episode-calibration')),
        findsOneWidget,
      );
      expect(find.textContaining('官方共 13 集'), findsOneWidget);
      expect(find.textContaining('当前片源识别为第 14 集'), findsOneWidget);
      expect(find.textContaining('SP/OVA'), findsOneWidget);
      expect(find.textContaining('集号可能错位'), findsOneWidget);
    },
  );
}

VelaPlayerController _buildController({
  required _FakePlayerBackend backend,
  required MediaSourceProvider mediaProvider,
  required LocalWatchHistoryStore historyStore,
}) {
  return VelaPlayerController(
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
    mediaProvider: mediaProvider,
    identityResolver: mediaProvider is MediaIdentityResolver
        ? mediaProvider as MediaIdentityResolver
        : _FakeMediaSourceProvider(),
    historyStore: historyStore,
  );
}

VelaPlayerController _buildSearchController(MockClient client) {
  final history = LocalWatchHistoryStore(persistToDisk: false);
  return VelaPlayerController(
    runtimeConfig: const VelaRuntimeConfig(
      ajiRuntimeRoot: '',
      animejanaiConfPath: '',
      defaultHwdec: 'nvdec',
      defaultMediaDir: '',
      danmuApiEndpoint: 'http://127.0.0.1:9321/87654321',
      danmuApiLauncherPath: '',
    ),
    playerBackend: _FakePlayerBackend(),
    qualityEngine: _FakeQualityEngine(),
    danmakuPipeline: VelaDanmakuPipeline(
      sidecarClient: DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321/87654321',
        httpClient: client,
      ),
    ),
    mediaProvider: _FakeMediaSourceProvider(),
    identityResolver: _FakeMediaSourceProvider(),
    historyStore: history,
  );
}

http.Response _jsonUtf8(String body) {
  return http.Response.bytes(
    utf8.encode(body),
    200,
    headers: const <String, String>{
      'content-type': 'application/json; charset=utf-8',
    },
  );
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
    if (!_controller.isClosed) _controller.add(_state);
  }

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
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend() : surfaceHost = _FakeSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  final List<String> openedUris = <String>[];
  final List<Duration> seekCalls = <Duration>[];
  int playCount = 0;
  int stopCount = 0;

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
      const PlaybackTelemetry(vo: 'gpu-next', currentVo: 'gpu-next'),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openedUris.add(request.uri);
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: const Duration(minutes: 24),
      position: const Duration(seconds: 12),
    );
    _stateController.add(_state);
  }

  void emitCompleted() {
    _state = _state.copyWith(
      status: PlaybackStatus.completed,
      position: _state.duration,
    );
    _stateController.add(_state);
  }

  void emitStatus(PlaybackStatus status) {
    _state = _state.copyWith(status: status);
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {
    playCount++;
    _state = _state.copyWith(status: PlaybackStatus.playing);
    _stateController.add(_state);
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    seekCalls.add(position);
    _state = _state.copyWith(position: position);
    _stateController.add(_state);
  }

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
    stopCount++;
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
  Future<List<QualitySlotSpec>> loadProfile(
    QualityRuntimeConfig config,
  ) async => availableSlots;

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
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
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
  }) => const <DanmakuComment>[];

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
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
