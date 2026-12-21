import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';

http.Response json(Object data) =>
    http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
const endpoint = 'https://example.invalid';

class _Child implements Process {
  @override
  final stdout = const Stream<List<int>>.empty();
  @override
  final stderr = const Stream<List<int>>.empty();
  @override
  final stdin = IOSink(_Sink());
  @override
  Future<int> get exitCode => stdin.done.then((_) => 0);
  @override
  int get pid => 1;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}

class _Sink implements StreamConsumer<List<int>> {
  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();
  @override
  Future<void> close() async {}
}

void main() {
  for (final proxyTest in [false, true]) {
    test(
      proxyTest
          ? 'system proxy change restarts owned child once'
          : 'missing admin does not imply missing deadline',
      () async {
        final dir = await Directory.systemTemp.createTemp('fix4-');
        addTearDown(() => dir.delete(recursive: true));
        for (final marker in {
          'start.ps1': '',
          'danmu_api/server.js': 'process.env.DANMU_API_ENABLE_PROXY',
          'danmu_api/apis/dandan-api.js': 'pipeline-deadline-v2',
          'danmu_api/utils/http-util.js': 'process.env.VELA_OUTBOUND_PROXY_URL',
          'danmu_api/utils/server-listen-util.js':
              "process.env.DANMU_API_HOST || '127.0.0.1'",
        }.entries) {
          final file = File('${dir.path}/${marker.key}');
          await file.parent.create(recursive: true);
          await file.writeAsString(marker.value);
        }
        final urls = <String?>[];
        final ttl = <String?>[];
        var proxy = 'http://example.invalid:1010';
        const config = DanmakuOutboundProxyConfig(
          mode: DanmakuOutboundProxyMode.system,
        );
        final client = DanmuApiSidecarClient(
          baseEndpoint: endpoint,
          launcherPath: '${dir.path}/start.ps1',
          initialOutboundProxy: config,
          resolveSystemProxy: () async =>
              DanmuResolvedOutboundProxy(proxyUrl: proxy),
          httpClient: MockClient(
            (r) async => r.url.path.endsWith('/search/anime')
                ? json({'animes': <Object>[]})
                : http.Response('', 503),
          ),
          portOccupied: (_, _) async => false,
          probePort: () async => true,
          logSinkFactory: (_) => IOSink(_Sink()),
          processStarter:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
              }) async {
                urls.add(environment?['VELA_OUTBOUND_PROXY_URL']);
                ttl.add(environment?['SEARCH_CACHE_MINUTES']);
                return _Child();
              },
        );
        final pipeline = VelaDanmakuPipeline(sidecarClient: client);
        addTearDown(pipeline.dispose);
        final run = DanmuManualQuery();
        await pipeline.searchSidecarAnime('Orbit', query: run);
        expect(urls, [proxy]);
        expect(ttl, ['1']);
        if (proxyTest) {
          expect((await client.applyOutboundProxy(config)).restarted, isFalse);
          proxy = 'http://example.invalid:2020';
          expect((await client.applyOutboundProxy(config)).restarted, isTrue);
          expect(urls, hasLength(2));
          expect(urls.last, proxy);
        } else {
          expect(run.notice(hasResults: false), contains('来源管理'));
          expect(run.notice(hasResults: false), isNot(contains('超时保护')));
          expect(client.lastProxyWarningCode, isNull);
        }
      },
    );
  }
  test(
    'catalogue choice retires direct identity and pending series is readable',
    () async {
      final store = DiskDanmakuBindingStore(persistToDisk: false);
      final now = DateTime.now();
      final direct = DanmakuDirectTargetBinding(
        mediaCanonicalId: 'orbit',
        episodeKey: 'ep1',
        platformId: 'fixture',
        canonicalTargetKey: 'fixture:key',
        updatedAt: now,
      );
      await store.putDirectTarget(direct);
      final save = store.putSeries(
        DanmakuSeriesBinding(
          seriesKey: 'orbit',
          bangumiId: 2,
          bangumiTitle: 'Orbit',
          serverUrl: endpoint,
          serverLabel: 'source',
          updatedAt: now,
        ),
      );
      final pending = store.getSeries('orbit');
      await save;
      await store.put(
        DanmakuEpisodeBinding(
          mediaCanonicalId: 'orbit',
          episodeKey: 'ep1',
          episodeId: 1,
          label: 'Orbit',
          serverUrl: endpoint,
          serverLabel: 'source',
          updatedAt: now,
        ),
      );
      expect(store.getDirectTarget(direct.key), isNull);
      expect(pending?.bangumiId, 2);
    },
  );

  test('dotted part survives provider decoration and does not become S02', () {
    const title = '作品 最终季 Part.2';
    final edition = DanmuSearchTerms.edition('作品（最终季 Part.2）【TV动画】from x');
    expect(edition.part, 2);
    expect(edition.base, '作品 最终季');
    expect(DanmuSearchTerms.edition('作品 (Part.1)').part, 1);
    expect(DanmuSearchTerms.edition('作品【第二季】').season, 2);
    final plan = DanmuSearchTerms.buildSearchPlan(title, '$title - 13.mkv');
    expect(plan.scoringQueryTitle, title);
    expect([
      ...plan.tier1,
      ...plan.tier2,
    ], containsAll(['作品 最终季 Part 2', '作品 最终季 Part2', '作品 最终季']));
  });
  test('wrong Part cannot be promoted by a hash or alias', () {
    final score = DanmakuMatchScorer.score(
      const DanmakuMatchScoreInput(
        queryTitle: '作品 最终季 Part.2',
        candidateTitle: '作品 最终季 Part.1',
        queryEpisode: 1,
        candidateEpisode: 1,
        hasHashMatch: true,
        queryAliases: ['作品 最终季 Part.1'],
      ),
    );
    expect(score.isHighConfidence, isFalse);
    expect(score.totalScore, lessThan(.7));
  });
  test('opaque catalogue id survives round trip', () {
    final binding = DanmakuSeriesBinding.fromJson({
      'seriesKey': 'orbit',
      'bangumiId': 'ss42',
      'updatedAt': DateTime.now().toIso8601String(),
    });
    expect(binding?.toJson()['bangumiId'], 'ss42');
  });
  testWidgets('movie scope defaults to this episode', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: DanmakuScopeDialog(title: '作品【电影】', special: false),
      ),
    );
    expect(
      tester
          .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '仅这一集'))
          .selected,
      isTrue,
    );
  });
  test('movie-only response falls through until the correct TV part', () async {
    final calls = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      httpClient: MockClient((r) async {
        final kw = r.url.queryParameters['keyword']!;
        calls.add(kw);
        return json({
          'animes': [
            if (kw.endsWith('Part2'))
              {'animeId': 'ss22', 'animeTitle': '作品 最终季 Part 2【TV动画】'}
            else
              {'animeId': 'film', 'animeTitle': '作品【电影】'},
          ],
        });
      }),
    );
    addTearDown(client.dispose);
    final hits = await client.searchAnime(
      '作品 最终季 Part.2',
      query: DanmuManualQuery(),
    );
    expect(calls, ['作品 最终季 Part.2', '作品 最终季 Part 2', '作品 最终季 Part2']);
    expect(hits.map((h) => h.bangumiId), contains('ss22'));
  });
  test('manual malformed search is a failure and can be retried', () async {
    var calls = 0;
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      httpClient: MockClient((r) async {
        calls++;
        return json({'success': false});
      }),
    );
    addTearDown(client.dispose);
    final run = DanmuManualQuery();
    await client.searchAnime('Orbit', query: run);
    await client.searchAnime('Orbit', query: DanmuManualQuery());
    expect(calls, 2);
    expect(run.failed, isTrue);
  });
  test('late automatic failure leaves the endpoint healthy', () async {
    final gate = Completer<http.Response>();
    var active = true;
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      circuitFailureThreshold: 1,
      httpClient: MockClient((_) => gate.future),
    );
    addTearDown(client.dispose);
    final work = client.fetchCommentsByEpisodeId(
      7,
      sourceId: 'danmu_api',
      execution: DanmuMatchRun(isCurrent: () => active),
    );
    await pumpEventQueue();
    active = false;
    gate.complete(http.Response('', 503));
    await work;
    expect(client.isServerCircuitOpen(endpoint), isFalse);
  });
  test('named final season maps E13 to verified Part.2 E01', () async {
    final calls = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      httpClient: MockClient((r) async {
        final path = r.url.path;
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              for (final part in [1, 2])
                {
                  'animeId': 'ss$part',
                  'animeTitle': '作品 最终季 Part.$part【TV动画】from alpha',
                  'episodeCount': 12,
                },
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          final part = path.endsWith('ss1') ? 1 : 2;
          return json({
            'bangumi': {
              'episodes': [
                for (var i = 1; i <= 12; i++)
                  {
                    'episodeId': part * 100 + i,
                    'episodeNumber': '$i',
                    'episodeTitle': '第$i话',
                  },
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          calls.add(path);
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': 'ok'},
            ],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
    final result = await client.matchAndFetch(
      sourceId: 'danmu_api',
      fileName: '作品 最终季 Part.2 - 13.mkv',
      fallbackTitle: '作品 最终季 Part.2',
      fallbackEpisodeNumber: 13,
    );
    expect(calls, ['/api/v2/comment/201']);
    expect(result?.catalogId, 'ss2');
    expect(result?.trusted, isTrue);
  });

  test(
    'partial search retains results and signals incomplete processing',
    () async {
      final client = DanmuApiSidecarClient(
        baseEndpoint: endpoint,
        httpClient: MockClient(
          (r) async => json({
            'partial': true,
            'timedOutSources': ['alpha'],
            'animes': [
              {'animeId': 'ss2', 'animeTitle': 'Orbit'},
            ],
          }),
        ),
      );
      addTearDown(client.dispose);
      final run = DanmuManualQuery();
      expect(await client.searchAnime('Orbit', query: run), hasLength(1));
      expect(run.timedOut, isTrue);
    },
  );

  test(
    'a restart rejects the old id and a recycled catalogue for another work',
    () async {
      final paths = <String>[];
      final client = DanmuApiSidecarClient(
        baseEndpoint: endpoint,
        httpClient: MockClient((r) async {
          paths.add(r.url.path);
          if (r.url.path.endsWith('/search/anime')) {
            return json({
              'animes': [
                {'animeId': 'ss2', 'animeTitle': 'Orbit【TV动画】from beta'},
              ],
            });
          }
          if (r.url.path.contains('/bangumi/')) {
            return json({
              'bangumi': {
                'animeTitle': 'Other【TV动画】from alpha',
                'episodes': [
                  {
                    'episodeId': 1001,
                    'episodeNumber': '1',
                    'episodeTitle': '第1话',
                  },
                ],
              },
            });
          }
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': 'wrong'},
            ],
          });
        }),
      );
      addTearDown(client.dispose);
      final binding = DanmakuEpisodeBinding(
        mediaCanonicalId: 'orbit',
        episodeKey: 'ep1',
        episodeId: 1001,
        sidecarSessionId: client.sidecarSessionId,
        catalogId: 'ss1',
        providerEpisodeNumber: 1,
        bangumiTitle: 'Orbit【TV动画】from alpha',
        label: 'Orbit · 第1话',
        serverUrl: endpoint,
        serverLabel: 'fixture',
        updatedAt: DateTime.now(),
        isManual: true,
      );
      await client.stop();
      expect(
        identical(binding.sidecarSessionId, client.sidecarSessionId),
        isFalse,
      );
      expect(
        DanmakuEpisodeBinding.fromJson(binding.toJson())!.sidecarSessionId,
        isNull,
      );
      expect(
        await client.fetchBinding(binding, execution: DanmuMatchRun()),
        isNull,
      );
      expect(paths, isNot(contains('/api/v2/comment/1001')));
    },
  );

  test('same endpoint recovers expired catalogue via exact title', () async {
    final paths = <String>[];
    final client = DanmuApiSidecarClient(
      baseEndpoint: endpoint,
      httpClient: MockClient((r) async {
        paths.add(r.url.path);
        if (r.url.path.endsWith('/search/anime')) {
          return json({
            'animes': [
              {'animeId': 'ss42', 'animeTitle': 'Orbit【TV动画】from alpha'},
            ],
          });
        }
        if (r.url.path.endsWith('/ss42')) {
          return json({
            'bangumi': {
              'episodes': [
                {'episodeNumber': '2', 'episodeTitle': '第2话', 'episodeId': 902},
              ],
            },
          });
        }
        if (r.url.path.endsWith('/902')) {
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': 'current'},
            ],
          });
        }
        return json({
          'bangumi': {'episodes': <Object>[]},
        });
      }),
    );
    addTearDown(client.dispose);
    final hit = await client.fetchEpisodeByBangumiId(
      sourceId: 'danmu_api',
      bangumiId: 91,
      bangumiTitle: 'Orbit【TV动画】from alpha',
      episodeNumber: 2,
    );
    expect(hit?.episodeId, 902, reason: paths.toString());
  });
}
