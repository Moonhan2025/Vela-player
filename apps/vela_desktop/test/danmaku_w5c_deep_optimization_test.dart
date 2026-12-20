import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/desktop_player_factory.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/danmaku/danmaku_parser.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';

DanmakuComment comment(String text, int ms) => DanmakuComment(
  id: '$ms',
  sourceId: 'remote',
  timestamp: Duration(milliseconds: ms),
  text: text,
  mode: DanmakuMode.scrollRtl,
  colorArgb: 0xFFFFFFFF,
);

void main() {
  const ep = 's01e01';
  const request = DanmakuSendRequest(
    episodeKey: ep,
    timestamp: Duration(seconds: 2),
    text: '只属于 A',
  );
  test('D10 same episode number never shares personal comments', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final pipeline = VelaDanmakuPipeline(userDanmakuDir: dir.path);
    addTearDown(pipeline.dispose);
    Future<void> load(String id) async {
      await pipeline.loadLocalWithArchive(episodeKey: ep, mediaCanonicalId: id);
    }

    await load('A');
    expect((await pipeline.sendComment(request)).persistedLocally, isTrue);
    await load('B');
    expect(pipeline.mergedComments, isEmpty);
    await load('A');
    expect(pipeline.mergedComments.single.text, request.text);
  });
  test('D14 script variants deduplicate without rewriting representative', () {
    final result = DanmakuDeduplicator.deduplicate([
      comment('臺灣', 1),
      comment('台湾', 2),
    ]);
    expect(result.comments.map((c) => c.text), ['臺灣']);
  });
  test('D18 ignore out of range points', () {
    final buckets = DanmakuParser.computeHeatmapBuckets(
      [comment('a', -1), comment('b', 1), comment('c', 1001)],
      duration: const Duration(seconds: 1),
      segments: 1,
    );
    expect(buckets.single.count, 1);
  });

  test('D10 unknown legacy owner is preserved and cannot be claimed', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final old = File('${dir.path}/$ep.json');
    const raw = '[{"timestampMs":5,"text":"unknown"}]';
    await old.writeAsString(raw);
    final pipeline = VelaDanmakuPipeline(userDanmakuDir: dir.path);
    addTearDown(pipeline.dispose);
    for (final id in ['A', 'B']) {
      await pipeline.loadLocalWithArchive(episodeKey: ep, mediaCanonicalId: id);
      expect(pipeline.mergedComments, isEmpty);
    }
    expect(await old.readAsString(), raw);
    expect(dir.listSync(), hasLength(1));
    final blocked = VelaDanmakuPipeline(userDanmakuDir: old.path);
    addTearDown(blocked.dispose);
    await blocked.loadLocalWithArchive(episodeKey: ep, mediaCanonicalId: 'B');
    expect((await blocked.sendComment(request)).persistedLocally, isFalse);
    expect(blocked.mergedComments, isEmpty);
  });

  test('D25 production lazy archive delegates bounds, gzip and validated body reuse', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final library = DesktopLibrary(
      VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
      recorder: StartupTimingRecorder()..markAppFirstFrame(),
      endOfFrame: () async {},
    );
    addTearDown(library.close);
    final archive = DesktopPlayerFactory.createOfflineArchive(library);
    expect(await archive.isWithinCommentBatchLimits(['a' * 4097]), isFalse);
    expect(
      await archive.isWithinCommentBatchLimits(List.filled(200001, 'ok')),
      isFalse,
    );
    final pipe = VelaDanmakuPipeline(
      offlineArchive: archive,
      userDanmakuDir: dir.path,
    );
    addTearDown(pipe.dispose);
    const key = DanmakuBindingKey(mediaCanonicalId: 'A', episodeKey: ep);
    await pipe.applyRemoteArchiveComments(
      episodeKey: ep,
      mediaCanonicalId: 'A',
      comments: [comment('archived', 5)],
      label: 'test',
      serverUrl: '',
      serverLabel: '',
      episodeId: 1,
    );
    final index = (await archive.list(key)).single;
    expect(index.encoding, OfflineDanmakuBodyEncoding.gzip);
    var reads = 0;
    await IOOverrides.runZoned(
      () async {
        expect(await pipe.prepareArchiveBody(index, () => true), isTrue);
        await pipe.loadLocalWithArchive(episodeKey: ep, mediaCanonicalId: 'A');
      },
      createFile: (path) {
        if (path.endsWith('.bin')) reads++;
        return Zone.root.run(() => File(path));
      },
    );
    expect(reads, 1);
    expect(pipe.mergedComments.single.text, 'archived');
  });
  test('30k comments coalesce offsets and drop late isolate output', () async {
    final pipe = VelaDanmakuPipeline();
    addTearDown(pipe.dispose);
    final comments = List.generate(30000, (i) => comment('line $i', i * 5000));
    Future<void> load() => pipe.applyRemoteArchiveComments(
      episodeKey: ep,
      comments: comments,
      label: 'test',
      serverUrl: '',
      serverLabel: '',
      persistToArchive: false,
    );
    await load();
    expect(pipe.mergedComments, hasLength(30000));
    final builds = pipe.debugTimelineRebuildCount;
    await Future.wait([
      for (var i = 1; i <= 16; i++)
        pipe.setSourceOffset('danmu_api', Duration(milliseconds: i)),
    ]);
    expect(pipe.debugTimelineRebuildCount, builds + 1);
    expect(pipe.mergedComments.first.timestamp.inMilliseconds, 16);
    expect(() => pipe.mergedComments.clear(), throwsUnsupportedError);
    final pending = load();
    pipe.advanceSessionGeneration();
    await pending;
    expect(pipe.mergedComments, isEmpty);
  });
  test('heat contribution caps at five', () {
    final result = DanmakuParser.computeHeatmapBuckets(
      [comment('a', 1), comment('b', 2)],
      duration: const Duration(seconds: 1),
      segments: 1,
      burstCounts: {'1': 4, '2': 4096},
    );
    expect(result.single.count, 8);
  });
  test('4+2 reserves native and romanized titles', () {
    final plan = DanmuSearchTerms.buildSearchPlan(
      '蓝箱',
      '蓝箱',
      const [],
      DanmuSearchContext([
        '蓝箱',
        '青之箱',
        '中文别名',
        '别名二',
        '别名三',
        'アオのハコ',
        'Ao no Hako',
      ]),
    );
    expect(plan.tier1, hasLength(4));
    expect(plan.tier1, containsAll(['アオのハコ', 'Ao no Hako']));
    expect(plan.tier2, hasLength(2));
    expect({...plan.tier1, ...plan.tier2}, hasLength(6));
  });
  test(
    'dual ordinals require evidence and permit only unique series mapping',
    () async {
      var duplicate = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://mock.invalid',
        httpClient: MockClient((req) async {
          final path = req.url.path;
          Object body = {};
          if (path.contains('/search/')) {
            body = {
              'animes': [
                for (var i = 1; i <= (duplicate ? 2 : 1); i++)
                  {'animeId': i, 'animeTitle': 'Orbit S2', 'episodeCount': 1},
              ],
            };
          } else if (path.contains('/bangumi/')) {
            body = {
              'bangumi': {
                'episodes': [
                  {
                    'episodeId': int.parse(req.url.pathSegments.last) * 100 + 1,
                    'episodeNumber': '1',
                    'episodeTitle': '第1话',
                  },
                ],
              },
            };
          } else if (path.contains('/comment/')) {
            body = [
              {'timestampMs': 1, 'text': 'hello'},
            ];
          }
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> match(bool complete) =>
          client.matchAndFetch(
            sourceId: 'danmu_api',
            fileName: 'Orbit',
            fallbackTitle: 'Orbit S2',
            fallbackEpisodeNumber: 26,
            context: DanmuSearchContext(
              ['Orbit S2'],
              absolute: 26,
              season: 2,
              seasonEpisode: 1,
              complete: complete,
            ),
          );
      expect(await match(false), isNull);
      final single = await match(true);
      expect(single, isA<VerifiedSeriesMatch>());
      expect((single as VerifiedSeriesMatch).offset, -25);
      duplicate = true;
      final tie = await match(true);
      expect(tie, isNotNull);
      expect(tie, isNot(isA<VerifiedSeriesMatch>()));
      expect(tie!.trusted, isFalse);
    },
  );
  for (final tag in ['OVA', 'OAD', 'SP']) {
    test('$tag requires exact type and unique episode', () async {
      var other = false;
      final client = DanmuApiSidecarClient(
        baseEndpoint: 'https://mock.invalid',
        httpClient: MockClient((req) async {
          final path = req.url.path;
          final body = path.contains('/search/')
              ? {
                  'animes': [
                    {'animeId': 3, 'animeTitle': 'Orbit'},
                  ],
                }
              : path.contains('/bangumi/')
              ? {
                  'bangumi': {
                    'episodes': [
                      {
                        'episodeId': 31,
                        'episodeNumber': '1',
                        'episodeTitle': '第1话',
                      },
                      {
                        'episodeId': 32,
                        'episodeNumber': '1',
                        'episodeTitle': '$tag 1',
                      },
                      if (other)
                        {
                          'episodeId': 33,
                          'episodeNumber': '1',
                          'episodeTitle': '$tag 1',
                        },
                    ],
                  },
                }
              : [
                  {'timestampMs': 5, 'text': 'ok'},
                ];
          return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        }),
      );
      addTearDown(client.dispose);
      Future<DanmuMatchFetchResult?> match() => client.matchAndFetch(
        sourceId: 'danmu_api',
        fileName: 'Orbit $tag 1',
        fallbackTitle: 'Orbit',
        fallbackEpisodeNumber: 1,
      );
      expect((await match())?.episodeId, 32);
      other = true;
      expect(await match(), isNull);
    });
  }
}
