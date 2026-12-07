import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/danmaku_session_coordinator.dart';
import 'package:vela_desktop/src/app/display_info_coordinator.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

const _testRuntimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: 'http://127.0.0.1:9321',
  danmuApiLauncherPath: '',
);

http.Response _jsonUtf8(Object data, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(data)),
  status,
  headers: const <String, String>{
    'content-type': 'application/json; charset=utf-8',
  },
);

class _FakePlayerBackend implements PlayerBackend {
  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();
  final _host = _FakeSurfaceHost();

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => const PlaybackState(
    status: PlaybackStatus.playing,
    duration: Duration(minutes: 24),
  );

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
  Future<String?> getEngineProperty(String name) async => null;

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
    await _host.dispose();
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

class _SlowSidecarMediaProvider extends LocalFileMediaSourceProvider {
  _SlowSidecarMediaProvider({
    required super.historyStore,
    this.sidecarGate,
  });

  final Completer<String?>? sidecarGate;

  @override
  Future<String?> findSiblingDanmakuSidecar(String videoPath) async {
    if (sidecarGate != null) {
      return sidecarGate!.future;
    }
    return null;
  }
}

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela_v0104_w2c_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('Filename claims & mixed-script parsing', () {
    test('parses Nukitashi, MyGO, and Frieren mixed filenames cleanly without bracket/month leakage', () {
      final nukitashi = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】',
      );
      expect(nukitashi.episodeNumber, 3);
      expect(nukitashi.seasonNumber, isNull);
      expect(nukitashi.title, 'NUKITASHI住在拔作岛上的我该如何是好？');
      expect(
        MediaTitleSanitizer.parseFilename(
          '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
        ).isSpecialOrExtra,
        isFalse,
      );

      final mygo = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        'MyGO!!!!!迷途之子 07',
      );
      expect(mygo.episodeNumber, 7);
      expect(mygo.title, 'MyGO!!!!!迷途之子');

      final frieren = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        'Frieren葬送的芙莉莲 01',
      );
      expect(frieren.episodeNumber, 1);
      expect(frieren.title, 'Frieren葬送的芙莉莲');
    });
  });

  group('DanmuApiSidecarClient two-tier mixed-script search & queryAliases scoring', () {
    test('Tier 1 queries CJK/Bangumi titles first, passes queryAliases to scorer, and skips Tier 2 on high-confidence hit', () async {
      final searchKeywords = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/search/anime')) {
            final kw = request.url.queryParameters['keyword'] ?? '';
            searchKeywords.add(kw);
            if (kw == '住在拔作岛上的我该如何是好' || kw == 'ぬきたし THE ANIMATION') {
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '476926',
                    'animeTitle': 'ぬきたし THE ANIMATION',
                    'episodeCount': 11,
                  },
                ],
              });
            }
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/bangumi/476926')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 3001, 'episodeNumber': '1', 'episodeTitle': '第1话'},
                  {'episodeId': 3003, 'episodeNumber': '3', 'episodeTitle': '第3话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/3003')) {
            return _jsonUtf8({
              'comments': [
                {'p': '12.0,1,16777215', 'm': '青蓝岛开幕'},
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'comments': const <Object?>[]});
        }),
      );
      addTearDown(client.dispose);

      // Even when the sidecar only returns the Japanese title `ぬきたし THE ANIMATION`
      // without aliases, Bangumi official titles in `extraTitles` must score
      // it as high confidence in Tier 1 and skip Tier 2 completely.
      final res = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
        fallbackTitle: 'NUKITASHI住在拔作岛上的我该如何是好？',
        fallbackEpisodeNumber: 3,
        extraTitles: const <String>[
          '住在拔作岛上的我该如何是好',
          'ぬきたし THE ANIMATION',
          'Nukitashi the Animation',
        ],
      );

      expect(res, isNotNull);
      expect(res!.episodeId, 3003);
      expect(res.comments.single.text, '青蓝岛开幕');
      expect(searchKeywords, <String>[
        '住在拔作岛上的我该如何是好',
        'ぬきたし THE ANIMATION',
        'Nukitashi the Animation',
      ]);
      expect(searchKeywords.length, lessThanOrEqualTo(4));
      expect(searchKeywords, isNot(contains('NUKITASHI 住在拔作岛上的我该如何是好')));
      expect(searchKeywords, isNot(contains('NUKITASHI')));
    });

    test('caps total unique search keywords at 4 even when extraTitles has many aliases', () async {
      final searchKeywords = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            searchKeywords.add(request.url.queryParameters['keyword'] ?? '');
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (request.url.path.endsWith('/api/v2/match')) {
            return _jsonUtf8(<String, Object?>{
              'isMatched': false,
              'matches': const <Object?>[],
            });
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);

      await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4',
        fallbackTitle: 'NUKITASHI住在拔作岛上的我该如何是好？',
        fallbackEpisodeNumber: 3,
        extraTitles: const <String>[
          '住在拔作岛上的我该如何是好',
          'ぬきたし THE ANIMATION',
          'Alias 3',
          'Alias 4',
          'Alias 5',
          'Alias 6',
        ],
      );

      expect(searchKeywords.length, lessThanOrEqualTo(4));
      expect(searchKeywords.toSet().length, searchKeywords.length);
    });

    test('Tier 2 sequential fallback succeeds when Tier 1 misses or returns only low-confidence noise', () async {
      final searchKeywords = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/search/anime')) {
            final kw = request.url.queryParameters['keyword'] ?? '';
            searchKeywords.add(kw);
            if (kw == '迷途之子') {
              // False-positive low-confidence noise in Tier 1.
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '999',
                    'animeTitle': '迷途猫 Overrun',
                    'episodeCount': 12,
                  },
                ],
              });
            }
            if (kw == 'MyGO') {
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '428735',
                    'animeTitle': "BanG Dream! It's MyGO!!!!!",
                    'aliases': ['迷途之子'],
                    'episodeCount': 13,
                  },
                ],
              });
            }
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/bangumi/999')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 9907, 'episodeNumber': '7', 'episodeTitle': '第7话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/bangumi/428735')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 4207, 'episodeNumber': '7', 'episodeTitle': '第7话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/9907')) {
            return _jsonUtf8({
              'comments': [
                {'p': '1.0,1,16777215', 'm': 'wrong-noise'},
              ],
            });
          }
          if (path.endsWith('/api/v2/comment/4207')) {
            return _jsonUtf8({
              'comments': [
                {'p': '1.0,1,16777215', 'm': '为什么要演奏春日影'},
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'comments': const <Object?>[]});
        }),
      );
      addTearDown(client.dispose);

      final res = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: 'MyGO!!!!!迷途之子 07.mkv',
        fallbackTitle: 'MyGO!!!!!迷途之子',
        fallbackEpisodeNumber: 7,
      );

      expect(res, isNotNull);
      expect(res!.episodeId, 4207);
      expect(res.comments.single.text, '为什么要演奏春日影');
      // Tier 1 tried '迷途之子' first, got low-confidence '迷途猫 Overrun',
      // fell back to 'MyGO!!!!! 迷途之子' (empty), then 'MyGO' (high confidence),
      // and stopped before trying raw 'MyGO!!!!!迷途之子'.
      expect(searchKeywords, <String>['迷途之子', 'MyGO!!!!! 迷途之子', 'MyGO']);
    });

    test('Dead Angle 1: Tier 2 short-circuits with zero extra requests when discovery deadline is exhausted', () async {
      final now = DateTime.utc(2026, 1, 1, 12);
      var clockNow = now;
      final searchKeywords = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        matchDeadline: const Duration(milliseconds: 400),
        clock: () => clockNow,
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            searchKeywords.add(request.url.queryParameters['keyword'] ?? '');
            // Tier 1 consumes the entire discovery budget (300ms of 400ms).
            clockNow = clockNow.add(const Duration(milliseconds: 350));
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);

      final res = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: 'Frieren葬送的芙莉莲 01.mkv',
        fallbackTitle: 'Frieren葬送的芙莉莲',
        fallbackEpisodeNumber: 1,
      );

      expect(res, isNull);
      expect(searchKeywords, <String>['葬送的芙莉莲']);
    });

    test('Dead Angle 3: season conflict protection holds even when seasonless Bangumi aliases are passed', () async {
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/search/anime')) {
            return _jsonUtf8({
              'animes': [
                {
                  'bangumiId': '300',
                  'animeTitle': '彻夜之歌 第三季',
                  'episodeCount': 12,
                },
                {
                  'bangumiId': '200',
                  'animeTitle': '彻夜之歌 第二季',
                  'episodeCount': 12,
                },
              ],
            });
          }
          if (path.endsWith('/api/v2/bangumi/300')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 3010, 'episodeNumber': '10', 'episodeTitle': '第10话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/bangumi/200')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 2010, 'episodeNumber': '10', 'episodeTitle': '第10话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/3010')) {
            return _jsonUtf8({
              'comments': [
                for (var i = 0; i < 30; i++)
                  {'p': '$i.0,1,16777215', 'm': 'wrong-season-$i'},
              ],
            });
          }
          if (path.endsWith('/api/v2/comment/2010')) {
            return _jsonUtf8({
              'comments': [
                {'p': '1.0,1,16777215', 'm': 'season-2-match'},
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'comments': const <Object?>[]});
        }),
      );
      addTearDown(client.dispose);

      // Note `[XKsub][Yofukashi no Uta S2][10].mp4` strips `S2` from
      // `cleanSeriesTitle` (`Yofukashi no Uta`) and keeps `seasonNumber: 2`.
      // Passing ONLY seasonless alias `彻夜之歌` must NOT let Season 3 get
      // high confidence or beat Season 2.
      final res = await client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '[XKsub][Yofukashi no Uta S2][10][CHS_JAP][1080P].mp4',
        fallbackTitle: 'Yofukashi no Uta',
        fallbackEpisodeNumber: 10,
        extraTitles: const <String>['彻夜之歌'],
      );

      expect(res, isNotNull);
      expect(res!.episodeId, 2010);
      expect(res.comments.single.text, 'season-2-match');
    });
  });

  group('End-to-end Bangumi -> DisplayInfo -> DanmakuSessionCoordinator wiring', () {
    test('end-to-end Nukitashi late Bangumi backfill triggers retryWithDisplayInfo even when backfill lands during local discovery', () async {
      // Dead Angle 2: Bangumi resolves while `_loadDanmakuForCurrent` is still
      // awaiting `findSiblingDanmakuSidecar` (before `_danmakuAutoLoad.startLoad`
      // increments its generation), and the initial load only hits an empty
      // sidecar because sidecar only knows the Japanese Bangumi title.
      final bangumiClient = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          if (kw.contains('住在拔作岛上的我该如何是好')) {
            return _jsonUtf8({
              'data': [
                {
                  'id': 476926,
                  'type': 2,
                  'name': 'ぬきたし THE ANIMATION',
                  'name_cn': '住在拔作岛上的我该如何是好？',
                  'infobox': [
                    {
                      'key': '别名',
                      'value': [
                        {'v': 'NUKITASHI THE ANIMATION'},
                      ],
                    },
                  ],
                },
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'data': const <Object?>[]});
        }),
      );

      final sidecarQueries = <String>[];
      final sidecarClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8(<String, Object?>{'favorites': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/search/anime')) {
            final kw = request.url.queryParameters['keyword'] ?? '';
            sidecarQueries.add(kw);
            // Sidecar only matches the Japanese official title from Bangumi!
            if (kw == 'ぬきたし THE ANIMATION') {
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '476926',
                    'animeTitle': 'ぬきたし THE ANIMATION',
                    'episodeCount': 11,
                  },
                ],
              });
            }
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/bangumi/476926')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 47603, 'episodeNumber': '3', 'episodeTitle': '第3话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/47603')) {
            return _jsonUtf8({
              'comments': [
                {'p': '5.0,1,16777215', 'm': '官名反哺命中第3话'},
              ],
            });
          }
          if (path.endsWith('/api/v2/match')) {
            return _jsonUtf8(<String, Object?>{
              'isMatched': false,
              'matches': const <Object?>[],
            });
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(sidecarClient.dispose);

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final sidecarGate = Completer<String?>();
      final mediaProvider = _SlowSidecarMediaProvider(
        historyStore: history,
        sidecarGate: sidecarGate,
      );
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: sidecarClient,
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      final backend = _FakePlayerBackend();
      addTearDown(backend.dispose);

      const filePath =
          '/media/【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4';
      final item = mediaProvider.createLocalPlaybackItem(filePath);
      const identity = MediaEpisodeIdentity(
        episodeKey: 'nukitashi-ep3',
        series: MediaIdentity(
          canonicalId: 'nukitashi',
          title: 'NUKITASHI住在拔作岛上的我该如何是好？',
        ),
        episodeIndex: 3,
        episodeNumber: 3,
      );

      late final DisplayInfoCoordinator displayInfo;
      late final DanmakuSessionCoordinator danmaku;
      final sessionGen = 1;

      displayInfo = DisplayInfoCoordinator(
        historyStore: history,
        readMedia: () => (item: item, identity: identity),
        searchClient: bangumiClient,
        titleMatcher: BangumiTitleMatcher(
          client: bangumiClient,
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
        onBackfill: (info, rawPath) {
          unawaited(danmaku.retryWithDisplayInfo(info: info, rawPath: rawPath));
        },
      );
      addTearDown(displayInfo.dispose);

      danmaku = DanmakuSessionCoordinator(
        runtimeConfig: _testRuntimeConfig,
        playerBackend: backend,
        danmakuPipeline: pipeline,
        mediaProvider: mediaProvider,
        readSession: () => (
          generation: sessionGen,
          item: item,
          identity: identity,
          playback: backend.currentState,
          visible: true,
        ),
        readDisplayInfo: displayInfo.infoForItem,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onConfirmedBangumi: (_) {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(danmaku.dispose);
      danmaku.attach();
      danmaku.onMediaOpening();

      // 1. Start danmaku load BEFORE Bangumi finishes; local sidecar lookup is paused.
      danmaku.loadForCurrent(item, sessionGen);
      await Future<void>.delayed(Duration.zero);

      // 2. While local sidecar is paused, prime Bangumi and wait for backfill
      //    so `retryWithDisplayInfo` enters BEFORE `_danmakuAutoLoad.startLoad`
      //    increments its generation. Wait: make sure initial load also runs
      //    before Bangumi cache affects initial extraTitles by clearing info
      //    or releasing sidecarGate right after backfill starts awaiting.
      displayInfo.prime(filePath, identity: identity);
      await _waitUntil(
        () =>
            displayInfo.infoForItem(item, identity)?.source ==
            DisplayTitleSource.bangumiMatched,
      );

      // Release local sidecar lookup so initial load proceeds and retry settles.
      sidecarGate.complete(null);
      await _waitUntil(() => pipeline.totalMergedCount > 0);

      expect(pipeline.lastMatchedEpisodeId, 47603);
      expect(pipeline.mergedComments.single.text, '官名反哺命中第3话');
      expect(sidecarQueries, contains('ぬきたし THE ANIMATION'));

      // Manual search dialog must pre-fill Bangumi official title.
      danmaku.openManualDanmakuSearch();
      expect(danmaku.suggestedSearchKeyword, '住在拔作岛上的我该如何是好？');
    });

    test('openManualDanmakuSearch falls back to buildSearchCandidates.first for mixed titles when Bangumi has not matched', () async {
      final history = LocalWatchHistoryStore(persistToDisk: false);
      final mediaProvider = LocalFileMediaSourceProvider(historyStore: history);
      final pipeline = VelaDanmakuPipeline(
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      final backend = _FakePlayerBackend();
      addTearDown(backend.dispose);

      const filePath =
          '/media/【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4';
      final item = mediaProvider.createLocalPlaybackItem(filePath);
      final danmaku = DanmakuSessionCoordinator(
        runtimeConfig: _testRuntimeConfig,
        playerBackend: backend,
        danmakuPipeline: pipeline,
        mediaProvider: mediaProvider,
        readSession: () => (
          generation: 1,
          item: item,
          identity: null,
          playback: backend.currentState,
          visible: true,
        ),
        readDisplayInfo: (_, _) => MediaDisplayInfo.filenameFallback(
          identityKey: filePath,
          rawPathOrFileName: filePath,
        ),
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onConfirmedBangumi: (_) {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(danmaku.dispose);

      danmaku.openManualDanmakuSearch();
      expect(danmaku.suggestedSearchKeyword, '住在拔作岛上的我该如何是好');
    });

    test('Frieren mixed filename end-to-end resolves Bangumi + Chinese danmaku via Tier 1', () async {
      final bangumiClient = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          if (kw.contains('葬送的芙莉莲')) {
            return _jsonUtf8({
              'data': [
                {
                  'id': 400602,
                  'type': 2,
                  'name': '葬送のフリーレン',
                  'name_cn': '葬送的芙莉莲',
                  'infobox': [
                    {
                      'key': '别名',
                      'value': [
                        {'v': 'Sousou no Frieren'},
                      ],
                    },
                  ],
                },
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'data': const <Object?>[]});
        }),
      );

      final sidecarQueries = <String>[];
      final sidecarClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8(<String, Object?>{'favorites': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/search/anime')) {
            final kw = request.url.queryParameters['keyword'] ?? '';
            sidecarQueries.add(kw);
            if (kw == '葬送的芙莉莲') {
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '400602',
                    'animeTitle': '葬送的芙莉莲',
                    'episodeCount': 28,
                  },
                ],
              });
            }
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/bangumi/400602')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 4001, 'episodeNumber': '1', 'episodeTitle': '第1话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/4001')) {
            return _jsonUtf8({
              'comments': [
                {'p': '10.0,1,16777215', 'm': '勇者辛美尔'},
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'comments': const <Object?>[]});
        }),
      );
      addTearDown(sidecarClient.dispose);

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final mediaProvider = LocalFileMediaSourceProvider(historyStore: history);
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: sidecarClient,
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      final backend = _FakePlayerBackend();
      addTearDown(backend.dispose);

      const filePath = '/media/Frieren葬送的芙莉莲 01.mkv';
      final item = mediaProvider.createLocalPlaybackItem(filePath);
      const identity = MediaEpisodeIdentity(
        episodeKey: 'frieren-ep1',
        series: MediaIdentity(canonicalId: 'frieren', title: 'Frieren葬送的芙莉莲'),
        episodeIndex: 1,
        episodeNumber: 1,
      );

      late final DisplayInfoCoordinator displayInfo;
      late final DanmakuSessionCoordinator danmaku;

      displayInfo = DisplayInfoCoordinator(
        historyStore: history,
        readMedia: () => (item: item, identity: identity),
        searchClient: bangumiClient,
        titleMatcher: BangumiTitleMatcher(
          client: bangumiClient,
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
        onBackfill: (info, rawPath) {
          unawaited(danmaku.retryWithDisplayInfo(info: info, rawPath: rawPath));
        },
      );
      addTearDown(displayInfo.dispose);

      danmaku = DanmakuSessionCoordinator(
        runtimeConfig: _testRuntimeConfig,
        playerBackend: backend,
        danmakuPipeline: pipeline,
        mediaProvider: mediaProvider,
        readSession: () => (
          generation: 1,
          item: item,
          identity: identity,
          playback: backend.currentState,
          visible: true,
        ),
        readDisplayInfo: displayInfo.infoForItem,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onConfirmedBangumi: (_) {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(danmaku.dispose);
      danmaku.attach();
      danmaku.onMediaOpening();

      displayInfo.prime(filePath, identity: identity);
      await _waitUntil(
        () =>
            displayInfo.infoForItem(item, identity)?.source ==
            DisplayTitleSource.bangumiMatched,
      );
      danmaku.loadForCurrent(item, 1);
      await _waitUntil(() => pipeline.totalMergedCount > 0);

      expect(pipeline.lastMatchedEpisodeId, 4001);
      expect(pipeline.mergedComments.single.text, '勇者辛美尔');
      expect(sidecarQueries, contains('葬送的芙莉莲'));
      expect(sidecarQueries, isNot(contains('Frieren 葬送的芙莉莲')));
      expect(sidecarQueries, isNot(contains('Frieren')));
    });

    test('retryWithDisplayInfo respects manual binding and never overwrites it', () async {
      final sidecarQueries = <String>[];
      final sidecarClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8(<String, Object?>{'favorites': const <Object?>[]});
          }
          if (request.url.path.endsWith('/api/v2/comment/8888')) {
            return _jsonUtf8({
              'comments': [
                {'p': '2.0,1,16777215', 'm': '手动绑定弹幕'},
              ],
            });
          }
          if (request.url.path.endsWith('/api/v2/search/anime')) {
            sidecarQueries.add(request.url.queryParameters['keyword'] ?? '');
          }
          return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
        }),
      );
      addTearDown(sidecarClient.dispose);

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final mediaProvider = LocalFileMediaSourceProvider(historyStore: history);
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: sidecarClient,
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      final backend = _FakePlayerBackend();
      addTearDown(backend.dispose);

      final bindingCache = InMemoryDanmakuBindingCacheStore();
      await bindingCache.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'nukitashi',
          episodeKey: 'nukitashi-ep3',
          episodeId: 8888,
          label: '手动绑定',
          serverUrl: 'http://127.0.0.1:9321',
          serverLabel: 'danmu_api',
          updatedAt: DateTime.now(),
          isManual: true,
        ),
      );

      const filePath =
          '/media/【7月】NUKITASHI住在拔作岛上的我该如何是好？ 03【青蓝岛 ver.】.mp4';
      final item = mediaProvider.createLocalPlaybackItem(filePath);
      const identity = MediaEpisodeIdentity(
        episodeKey: 'nukitashi-ep3',
        series: MediaIdentity(canonicalId: 'nukitashi', title: 'NUKITASHI住在拔作岛上的我该如何是好？'),
        episodeIndex: 3,
        episodeNumber: 3,
      );

      final danmaku = DanmakuSessionCoordinator(
        runtimeConfig: _testRuntimeConfig,
        playerBackend: backend,
        danmakuPipeline: pipeline,
        mediaProvider: mediaProvider,
        bindingCache: bindingCache,
        readSession: () => (
          generation: 1,
          item: item,
          identity: identity,
          playback: backend.currentState,
          visible: true,
        ),
        readDisplayInfo: (_, _) => null,
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onConfirmedBangumi: (_) {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(danmaku.dispose);
      danmaku.attach();
      danmaku.onMediaOpening();

      danmaku.loadForCurrent(item, 1);
      await pumpEventQueue();
      await danmaku.retryWithDisplayInfo(
        info: const MediaDisplayInfo(
          identityKey: 'nukitashi-ep3',
          primaryTitle: '住在拔作岛上的我该如何是好？',
          originalFileName: filePath,
          source: DisplayTitleSource.bangumiMatched,
          originalTitle: 'ぬきたし THE ANIMATION',
        ),
        rawPath: filePath,
      );

      expect(sidecarQueries, isEmpty);
      expect(bindingCache.get(const DanmakuBindingKey(
        mediaCanonicalId: 'nukitashi',
        episodeKey: 'nukitashi-ep3',
      ))?.episodeId, 8888);
    });

    test('MyGO!!!!!迷途之子 07.mkv end-to-end + Dead Angle 2b pre-startLoad retryWithDisplayInfo race', () async {
      final bangumiClient = HttpBangumiSearchClient(
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          final kw = body['keyword'] as String;
          if (kw.contains('迷途之子') || kw.contains('MyGO')) {
            return _jsonUtf8({
              'data': [
                {
                  'id': 428735,
                  'type': 2,
                  'name': "BanG Dream! It's MyGO!!!!!",
                  'name_cn': 'BanG Dream! It’s MyGO!!!!!',
                  'infobox': [
                    {
                      'key': '别名',
                      'value': [
                        {'v': '迷途之子'},
                      ],
                    },
                  ],
                },
              ],
            });
          }
          return _jsonUtf8(<String, Object?>{'data': const <Object?>[]});
        }),
      );

      final sidecarQueries = <String>[];
      final sidecarClient = DanmuApiSidecarClient(
        baseEndpoint: 'http://127.0.0.1:9321',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/api/v2/favorite/list')) {
            return _jsonUtf8(<String, Object?>{'favorites': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/search/anime')) {
            final kw = request.url.queryParameters['keyword'] ?? '';
            sidecarQueries.add(kw);
            if (kw == "BanG Dream! It's MyGO!!!!!") {
              return _jsonUtf8({
                'animes': [
                  {
                    'bangumiId': '428735',
                    'animeTitle': "BanG Dream! It's MyGO!!!!!",
                    'episodeCount': 13,
                  },
                ],
              });
            }
            return _jsonUtf8(<String, Object?>{'animes': const <Object?>[]});
          }
          if (path.endsWith('/api/v2/bangumi/428735')) {
            return _jsonUtf8({
              'bangumi': {
                'episodes': [
                  {'episodeId': 4207, 'episodeNumber': '7', 'episodeTitle': '第7话'},
                ],
              },
            });
          }
          if (path.endsWith('/api/v2/comment/4207')) {
            return _jsonUtf8({
              'comments': [
                {'p': '10.0,1,16777215', 'm': 'MyGO第7话弹幕'},
              ],
            });
          }
          if (path.endsWith('/api/v2/match')) {
            return _jsonUtf8(<String, Object?>{
              'isMatched': false,
              'matches': const <Object?>[],
            });
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(sidecarClient.dispose);

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final sidecarGate = Completer<String?>();
      final mediaProvider = _SlowSidecarMediaProvider(
        historyStore: history,
        sidecarGate: sidecarGate,
      );
      final pipeline = VelaDanmakuPipeline(
        sidecarClient: sidecarClient,
        userDanmakuDir: p.join(tempDir.path, 'user-danmaku'),
      );
      addTearDown(pipeline.dispose);
      final backend = _FakePlayerBackend();
      addTearDown(backend.dispose);

      const filePath = '/media/MyGO!!!!!迷途之子 07.mkv';
      final item = mediaProvider.createLocalPlaybackItem(filePath);
      const identity = MediaEpisodeIdentity(
        episodeKey: 'mygo-ep7',
        series: MediaIdentity(canonicalId: 'mygo', title: 'MyGO!!!!!迷途之子'),
        episodeIndex: 7,
        episodeNumber: 7,
      );

      var hideDisplayInfoForInitialLoad = true;
      late final DisplayInfoCoordinator displayInfo;
      late final DanmakuSessionCoordinator danmaku;

      displayInfo = DisplayInfoCoordinator(
        historyStore: history,
        readMedia: () => (item: item, identity: identity),
        searchClient: bangumiClient,
        titleMatcher: BangumiTitleMatcher(
          client: bangumiClient,
          overrideStore: history,
          minRequestInterval: Duration.zero,
        ),
        onBackfill: (info, rawPath) {
          unawaited(danmaku.retryWithDisplayInfo(info: info, rawPath: rawPath));
        },
      );
      addTearDown(displayInfo.dispose);

      danmaku = DanmakuSessionCoordinator(
        runtimeConfig: _testRuntimeConfig,
        playerBackend: backend,
        danmakuPipeline: pipeline,
        mediaProvider: mediaProvider,
        readSession: () => (
          generation: 1,
          item: item,
          identity: identity,
          playback: backend.currentState,
          visible: true,
        ),
        readDisplayInfo: (it, id) => hideDisplayInfoForInitialLoad
            ? null
            : displayInfo.infoForItem(it, id),
        readInterpolatedPosition: () => Duration.zero,
        seekTo: (_) async {},
        onConfirmedBangumi: (_) {},
        publishToast: (_, {subtitle, kind = VelaToastKind.info}) {},
        onChanged: () {},
        persistToDisk: false,
      );
      addTearDown(danmaku.dispose);
      danmaku.attach();
      danmaku.onMediaOpening();

      // Start load; paused on `sidecarGate` BEFORE `startLoad` bumps generation.
      danmaku.loadForCurrent(item, 1);
      await Future<void>.delayed(Duration.zero);

      // Bangumi resolves while `sidecarGate` is STILL paused -> `retryWithDisplayInfo`
      // enters and awaits `_pendingDanmakuLoad` BEFORE `startLoad` runs!
      displayInfo.prime(filePath, identity: identity);
      await _waitUntil(
        () =>
            displayInfo.infoForItem(item, identity)?.source ==
            DisplayTitleSource.bangumiMatched,
      );

      // Release `sidecarGate`; initial load runs WITHOUT Bangumi info (misses
      // because sidecar only knows `"BanG Dream! It's MyGO!!!!!"`), then
      // `retryWithDisplayInfo` must resume and succeed!
      sidecarGate.complete(null);
      await _waitUntil(() => pipeline.totalMergedCount > 0);
      hideDisplayInfoForInitialLoad = false;

      expect(pipeline.lastMatchedEpisodeId, 4207);
      expect(pipeline.mergedComments.single.text, 'MyGO第7话弹幕');
      expect(sidecarQueries, contains("BanG Dream! It's MyGO!!!!!"));
    });
  });
}
