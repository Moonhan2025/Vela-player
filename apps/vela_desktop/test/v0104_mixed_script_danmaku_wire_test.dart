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
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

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
    test('a shared alias deadline cannot lock out the next title', () async {
      var calls = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/match')) return _jsonUtf8({});
          calls++;
          if (request.url.queryParameters['keyword'] == 'Next') {
            return _jsonUtf8({'animes': [{'animeId': 5, 'animeTitle': 'Next'}]});
          }
          throw TimeoutException('shared deadline');
        }),
      );
      addTearDown(client.dispose);
      await client.matchAndFetch(sourceId: 'qa', fileName: 'Movie Alpha.mkv',
          fallbackTitle: 'Movie Alpha', extraTitles: ['Alpha', 'Beta', 'Gamma']);
      expect(calls, greaterThanOrEqualTo(3));
      expect(await client.searchAnime('Next'), hasLength(1));
    });

    test('theatrical title search starts before the slow filename miss settles', () async {
      final gate = Completer<http.Response>();
      var started = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/match')) return gate.future;
          started = true;
          return _jsonUtf8({'animes': <Object>[]});
        }),
      );
      addTearDown(client.dispose);
      final pending = client.matchAndFetch(sourceId: 'qa', fileName: 'Gekijouban Overlord.mkv',
          fallbackTitle: '剧场版 OVERLORD 圣王国篇');
      await Future<void>.delayed(Duration.zero);
      final parallel = started;
      gate.complete(_jsonUtf8({}));
      await pending;
      expect(parallel, isTrue);
    });

    test('do not fetch a different edition or a different show just because the episode exists', () async {
      var commentCalls = 0;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/search/anime')) {
            return _jsonUtf8({'animes': [
              {'animeId': 1, 'animeTitle': 'Re：从零开始的异世界生活 新编集版(2020)【动漫】from 360'},
              {'animeId': 2, 'animeTitle': '为美好的世界献上祝福(2016)【动漫】from 360'},
              {'animeId': 3, 'animeTitle': '女子推理社 第三季(2026)【综艺】from hanjutv'},
              {'animeId': 4, 'animeTitle': '来自深渊 剧场版总集篇(2020)【动漫】from 360',
                'aliases': ['来自深渊']},
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              {'episodeId': 111, 'episodeNumber': '1'},
            ]}});
          }
          if (path.contains('/comment/')) {
            commentCalls++;
            return _jsonUtf8({'comments': [{'p': '1,1,16777215', 'm': 'wrong'}]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      for (final t in ['Re：从零开始的异世界生活 第四季 丧失篇', '为美好的世界献上祝福！第三季', '【我推的孩子】 第三季', '来自深渊']) {
        final hit = await client.matchAndFetch(sourceId: 'qa', fileName: '$t 01.mkv',
            fallbackTitle: t, fallbackEpisodeNumber: 1);
        expect(hit, isNull, reason: t);
      }
      expect(commentCalls, 0);
    });

    test('local anime feeds use one quota slot after a hit and retry empty feeds', () async {
      var emptyFirst = false;
      final requested = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          final id = request.url.pathSegments.last;
          if (path.endsWith('/search/anime')) {
            return _jsonUtf8({'animes': [
              for (final i in [1, 2])
                {'animeId': i, 'animeTitle': '彻夜之歌(2022)【TV动画】from feed$i'},
              {'animeId': 3, 'animeTitle': '夜曲(2007)【电影】from 360'},
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              {'episodeId': int.parse(id), 'episodeNumber': '1'},
            ]}});
          }
          if (path.contains('/comment/')) {
            requested.add(id);
            return _jsonUtf8({'comments': [
              if (!emptyFirst || id != '1') {'p': '1,1,16777215', 'm': 'ok'},
            ]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> load() => client.matchAndFetch(
        sourceId: 'qa', fileName: '彻夜之歌 01.mkv', fallbackTitle: '彻夜之歌',
        extraTitles: ['夜曲'], fallbackEpisodeNumber: 1, fallbackSeasonNumber: 1,
      );
      expect((await load())?.episodeId, 1);
      expect(requested, ['1']);
      emptyFirst = true;
      expect((await load())?.episodeId, 2);
      expect(requested, ['1', '1', '2']);
    });

    test('untagged filename accepts one explicit feature with tagged extras only', () async {
      var extra = '【dandan】 C1 Opening';
      const title = '赛马娘 Pretty Derby 新时代之门';
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/search/anime')) {
            return _jsonUtf8({'animes': [
              {'animeId': 1, 'animeTitle': '$title(2024)【剧场版】from dandan', 'episodeCount': 2},
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              {'episodeId': 100, 'episodeNumber': '1', 'episodeTitle': '【dandan】 剧场版'},
              {'episodeId': 101, 'episodeNumber': '2', 'episodeTitle': extra},
            ]}});
          }
          if (path.contains('/comment/')) {
            return _jsonUtf8({'comments': [{'p': '1,1,16777215', 'm': 'ok'}]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> load() => client.matchAndFetch(
        sourceId: 'qa', fileName: 'Pretty Derby Beginning of a New Era.mkv',
        fallbackTitle: title, extraTitles: [title],
      );
      expect((await load())?.episodeId, 100);
      extra = '【dandan】 下篇';
      expect(await load(), isNull);
    });

    test('a localized named season needs agreement on a specific subtitle', () async {
      var agree = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/search/anime')) {
            final keyword = request.url.queryParameters['keyword']!;
            final named = keyword.contains('Retsujitsu');
            return _jsonUtf8({'animes': [
              for (final feed in ['animeko', 'dandan'])
                if (!named || agree || feed == 'animeko')
                  {'animeId': feed == 'animeko' ? 1 : 2, 'episodeCount': 12,
                    'animeTitle': '来自深渊 烈日的黄金乡(2022)【TV动画】from $feed'},
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              {'episodeId': 10, 'episodeNumber': '1'},
            ]}});
          }
          if (path.contains('/comment/')) {
            return _jsonUtf8({'comments': [{'p': '1,1,16777215', 'm': 'ok'}]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> load(String name) => client.matchAndFetch(
        sourceId: 'qa', fileName: name, fallbackTitle: '来自深渊',
        extraTitles: ['来自深渊', 'メイドインアビス', 'Made in Abyss'],
        fallbackEpisodeNumber: 1, fallbackSeasonNumber: 2,
      );
      const file = '[Sakurato] Made in Abyss： Retsujitsu no Ougonkyou [01][1080p].mp4';
      expect(await load(file), isNull);
      agree = true;
      expect(await load('Made in Abyss 01.mkv'), isNull);
      expect((await load(file))?.episodeId, 10);
    });

    test('subtitle fallback lists seasons but only binds a verified split cour', () async {
      final keywords = <String>[];
      final comments = <String>[];
      var includePrior = true;
      var priorCount = 24;
      var numberedTitles = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          final id = request.url.pathSegments.last;
          if (path.endsWith('/search/anime')) {
            final kw = request.url.queryParameters['keyword']!;
            keywords.add(kw);
            return _jsonUtf8({'animes': [
              if (kw == '石纪元') ...[
                {'animeId': 1, 'animeTitle': '石纪元 第二季', 'episodeCount': 11},
                if (includePrior)
                  {'animeId': 2, 'animeTitle': '石纪元 第四季(2025)【日番】from a', 'episodeCount': priorCount},
                {'animeId': 3, 'animeTitle': '石纪元 第四季 Part 3(2026)【动画】from b', 'episodeCount': 13},
              ],
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              for (var i = 1; i <= (id == '2' ? priorCount : 13); i++)
                {
                  'episodeId': int.parse(id) * 100 + i,
                  'episodeNumber': '$i',
                  if (numberedTitles) 'episodeTitle': '【animeko】 第${24 + i}话',
                },
            ]}});
          }
          if (path.contains('/comment/')) {
            comments.add(id);
            return _jsonUtf8({'comments': [{'p': '1,1,16777215', 'm': 'ok'}]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      const title = '石纪元 科学与未来';
      expect(await client.searchAnime(title), hasLength(3));
      expect(keywords, [title, '石纪元']);
      keywords.clear();
      Future<DanmuMatchFetchResult?> load(List<String> aliases) => client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '[orion origin] Dr.Stone Science Future [25] [1080p] [H265 AAC] [CHS_JPN].mp4',
        fallbackTitle: title,
        fallbackEpisodeNumber: 25,
        extraTitles: aliases,
      );
      const aliases = [title, 'Dr.STONE SCIENCE FUTURE', '新石纪 科学与未来', '石纪元 第四季 第3部分'];
      expect((await load(aliases))?.episodeId, 301);
      expect(keywords.length, lessThanOrEqualTo(4));
      expect(comments, ['301']);
      expect(await load([title]), isNull);
      priorCount = 12;
      expect(await load(aliases), isNull);
      includePrior = false;
      expect(await load(aliases), isNull);
      expect(comments, ['301']);
      numberedTitles = true;
      expect((await load(aliases))?.episodeId, 301);
      expect(comments, ['301', '301']);
    });

    test('unnumbered theatrical release requires a unique episode and exact title', () async {
      const title = '来自深渊 深沉灵魂的黎明';
      var count = 1;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'http://localhost',
        httpClient: MockClient((request) async {
          final path = request.url.path;
          if (path.endsWith('/search/anime')) {
            return _jsonUtf8({'animes': [
              {'animeId': 1, 'animeTitle': '来自深渊', 'episodeCount': 1},
              {'animeId': 2, 'animeTitle': '$title(2020)【动漫】from 360', 'episodeCount': count},
            ]});
          }
          if (path.contains('/bangumi/')) {
            return _jsonUtf8({'bangumi': {'episodes': [
              for (var i = 1; i <= count; i++)
                {'episodeId': path.endsWith('/2') ? 201 : 101, 'episodeNumber': '$i'},
            ]}});
          }
          if (path.contains('/comment/')) {
            return _jsonUtf8({'comments': [{'p': '1,1,16777215', 'm': 'ok'}]});
          }
          return _jsonUtf8({});
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> load() => client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: '[SakuratoSub] Gekijouban Made in Abyss꞉ Fukaki Tamashii no Reimei.mkv',
        fallbackTitle: title,
      );
      expect((await load())?.episodeId, 201);
      count = 2;
      expect(await load(), isNull);
    });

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
      expect(danmaku.danmakuSearchTitles, contains('ぬきたし THE ANIMATION'));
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
