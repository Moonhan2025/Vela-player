import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_open_budget.dart';
import 'package:vela_desktop/src/app/stream_play/probe_coordinator.dart';
import 'package:vela_desktop/src/app/stream_play_request.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_cdn_header_policy_cache.dart';
import 'package:vela_desktop/src/media/stream_catalog_cache.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_source_health_store.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import 'stream_play_request_test.dart' hide main;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

HttpBangumiSearchClient bangumi(Object Function(http.Request) reply) =>
    HttpBangumiSearchClient(
      client: MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(jsonEncode(reply(request))),
          200,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );

CompiledStreamRule source(String name, {bool web = false, bool api = false}) => fixtureCompile(
  fixtureRulePayload(
    name: name,
    baseUrl: 'https://$name.example.invalid',
    extra: {'useWebview': web, if (api) ...{'playMode': 'api', 'playApiConfig': {'url': '/api', 'urlPath': 'data.url'}}},
  ),
);

StreamRuleHttpResult respond(StreamRuleTransportRequest r) => switch (r.stage) {
  StreamRuleStageKind.search => fixtureOk(
    fixtureSearchBody('Target Work S2', '/work'),
  ),
  StreamRuleStageKind.chapter => fixtureOk(fixturePlainSeasonChapterBody()),
  _ when r.uri.path == '/api' => fixtureOk('{"data":{"url":"/real.mp4"}}'),
  _ => fixtureOk('<video src="/real.mp4"></video>'),
};

void main() {
  test('directory TTL is absolute, LRU touches hits, rule refresh fences in-flight writes', () async {
    var now = DateTime.utc(2026);
    final cache = StreamCatalogCache(capacity: 2, clock: () => now)
      ..syncRules('v1');
    final rule = source('ttl');
    Future<void> load(String key) async {
      final client = StreamCatalogClient(cache, key, (_) => key, (r, _) async => respond(r));
      const adapter = StreamRuleAdapter();
      final request = adapter.buildSearchRequest(rule, keyword: key, page: 1);
      final result = await client.send(request, cancellation: StreamRequestCancellation());
      final item = adapter.parseSearchResponse(rule, result.response!).single;
      client.confirm(rule, item, const StreamRuleChapterSelection(roadIndex: 0, episodeIndex: 0),
        const StreamRuleChapter(name: '第1集'));
    }

    await load('A');
    await load('B');
    now = now.add(const Duration(minutes: 14));
    expect(cache.read('A')?.response?.bodyText, contains('Target Work'));
    await load('C');
    expect(cache.read('B'), isNull);
    now = now.add(const Duration(minutes: 1));
    expect(cache.read('A'), isNull);
    expect(cache.read('C'), isNotNull);
    final pending = Completer<StreamRuleHttpResult>();
    final result = cache.load(
      'D',
      StreamRequestCancellation(),
      (_) => pending.future,
    );
    cache.syncRules('v2');
    pending.complete(fixtureOk('late'));
    expect((await result).ok, isFalse);
    expect(cache.read('C'), isNull);
    expect(cache.read('D'), isNull);
  });

  testWidgets(
    '150ms top two warm only search and chapters, foreground joins, page switch cancels',
    (tester) async {
      final rules = [source('one'), source('two', web: true), source('three')];
      final health = StreamSourceHealthStore()
        ..record(rules.last.document.id, succeeded: true, elapsedMs: 5);
      final gate = Completer<void>();
      final client = FakeRuleHttpClient((r) async {
        await gate.future;
        return respond(r);
      });
      final warm = StreamCatalogPreheat();
      final input = StreamEpisodeProbeInput(
        rules: rules,
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
      );
      warm.schedule(() async => input, health: health);
      await tester.pump(const Duration(milliseconds: 149));
      expect(client.requests, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(client.requests.map((r) => r.uri.host), [
        'three.example.invalid',
        'one.example.invalid',
      ]);
      final foreground = discoverCatalog(
        StreamEpisodeProbe(input, null),
        rules.last,
        StreamRequestCancellation(),
        catalogFor(input),
      );
      await tester.pump();
      expect(client.requests, hasLength(2));
      gate.complete();
      await tester.pump();
      expect((await foreground).match, isNotNull);
      expect(client.requests.map((r) => r.stage), [
        StreamRuleStageKind.search,
        StreamRuleStageKind.search,
        StreamRuleStageKind.chapter,
        StreamRuleStageKind.chapter,
      ]);
      final stalled = FakeRuleHttpClient(
        (_) => Completer<StreamRuleHttpResult>().future,
      );
      warm.schedule(
        () async => StreamEpisodeProbeInput(
          rules: rules,
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: stalled,
        ),
      );
      await tester.pump(const Duration(milliseconds: 150));
      warm.cancel();
      await tester.pump();
      expect(stalled.cancellations, hasLength(2));
      expect(stalled.cancellations.every((c) => c.isCancelled), isTrue);
    },
  );

  test(
    'same work reuses successful directory even after health order reverses',
    () async {
      final rules = [source('first'), source('winner')];
      final client = FakeRuleHttpClient(respond);
      final leases = FakeLeaseFactory();
      final health = StreamSourceHealthStore();
      final attempts = <String>[];
      final handed = <StreamPlayOpenHandoff>[];
      for (final episode in [1, 2]) {
        attempts.clear();
        final result = await openStreamPlayRequest(
          StreamPlayRequest(
            lifecycle: StreamOpenLifecycle(),
            rules: rules,
            work: fixtureWork(episode: episode),
            episode: LogicalEpisodeKey('series-target', 's02e0$episode'),
            manualRuleId: episode == 1 ? rules.last.document.id : null,
            healthStore: health,
            httpClient: client,
            leaseFactory: leases.open,
            onSourceAttempt: (name, i, total) => attempts.add(name),
            open: (h) async {
              handed.add(h);
              return true;
            },
          ),
        );
        expect(result.opened, isTrue);
        expect(attempts.first, startsWith('winner'));
        health.record(
          rules.last.document.id,
          succeeded: false,
          elapsedMs: 20000,
        );
        await handed.last.release();
      }
      expect(client.requests.map((r) => r.uri.path), [
        '/r1/search',
        '/work',
        '/r1/play/1',
        '/r1/play/2',
      ]);
    },
  );

  test('sticky road survives a new play while manual choice stays authoritative', () async {
    final rule = source('roads');
    final client = FakeRuleHttpClient((r) {
      if (r.stage == StreamRuleStageKind.chapter) {
        return fixtureOk(fixtureChapterBody());
      }
      return respond(r);
    });
    final timings = <StreamStartupTimingRecord>[];
    final prefetcher = StreamNextEpisodePrefetcher();
    addTearDown(prefetcher.dispose);
    for (final index in <int?>[1, null, 0]) {
      if (index == null) {
        prefetcher.arm(
          StreamEpisodeProbeInput(
            rules: [rule],
            work: fixtureWork(episode: 2),
            episode: LogicalEpisodeKey('series-target', 's02e02'),
            next: (episode: fixtureEpisode, work: fixtureWork()),
            httpClient: client,
          ),
          rule,
        );
        await prefetcher.prefetch();
        expect(client.requests.last.uri.path, '/r1/play/1');
      }
      final result = await openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [rule],
          work: fixtureWork(),
          episode: fixtureEpisode,
          manualRoadIndex: index,
          prefetcher: prefetcher,
          httpClient: client,
          leaseFactory: FakeLeaseFactory().open,
          onStartupTiming: timings.add,
          open: (h) async {
            await h.release();
            return true;
          },
        ),
      );
      expect(result.opened, isTrue);
      expect(result.stats.directoryRequests, index == 1 ? 2 : 0);
    }
    expect(timings.last.preloadedHit, isTrue);
    expect(timings.last.chapterMs, 0);
    expect(client.requests.map((r) => r.uri.path), [
      '/r1/search', '/work', '/r1/play/2',
      '/r1/search',
      '/work',
      '/r1/play/1', // Speculative grant belongs to road one.
      '/r1/play/2', // Keep the directory but resolve the last successful road.
      '/r1/play/1', // Explicit choice.
    ]);
  });

  testWidgets(
    'WebView hedge at 1200ms, sole open cancels slow lease before acceptance',
    (tester) async {
      final pending = Completer<void>(), accepted = Completer<bool>();
      final leases = FakeLeaseFactory();
      final tokens = <StreamRequestCancellation>[];
      final opened = <StreamPlayOpenHandoff>[];
      final future = openStreamPlayRequest(
        StreamPlayRequest(
          lifecycle: StreamOpenLifecycle(),
          rules: [source('slow'), source('second', web: true)],
          work: fixtureWork(),
          episode: fixtureEpisode,
          httpClient: FakeRuleHttpClient(respond),
          leaseFactory:
              (
                grant, {
                required transport,
                required addressPolicy,
                required cancellation,
              }) async {
                tokens.add(cancellation);
                if (tokens.length == 1) await pending.future;
                return leases.open(
                  grant,
                  transport: transport,
                  addressPolicy: addressPolicy,
                  cancellation: cancellation,
                );
              },
          open: (h) {
            opened.add(h);
            return accepted.future;
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1199));
      expect(tokens, hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(opened, hasLength(1));
      expect(tokens.first.isCancelled, isTrue);
      accepted.complete(true);
      await tester.pump();
      expect((await future).opened, isTrue);
      pending.complete();
      await tester.pump();
      expect(leases.releaseCalls, 1);
      await opened.single.release();
      expect(leases.releaseCalls, 2);
    },
  );

  testWidgets('validated API rules race on the first turn', (tester) async {
    final client = FakeRuleHttpClient(respond);
    final opened = <StreamPlayOpenHandoff>[];
    final leases = FakeLeaseFactory();
    final future = openStreamPlayRequest(
      StreamPlayRequest(
        lifecycle: StreamOpenLifecycle(),
        rules: [source('web', web: true), source('api', api: true), source('json', api: true)],
        work: fixtureWork(),
        episode: fixtureEpisode,
        httpClient: client,
        leaseFactory: leases.open,
        open: (h) async {
          opened.add(h);
          return true;
        },
      ),
    );
    await tester.pump();
    expect(client.requests.take(2).map((r) => r.uri.host), [
      'api.example.invalid',
      'json.example.invalid',
    ]);
    expect(opened, hasLength(1));
    expect((await future).opened, isTrue);
    await opened.single.release();
    expect(leases.releaseCalls, leases.issued);
  });

  test(
    'CDN remembers only host policy, uses fresh headers and evicts on failure',
    () async {
      final cache = StreamCdnHeaderPolicyCache();
      final seen = <Map<String, String>>[];
      final a = Uri.parse('https://CDN.example.invalid/a?token=secret');
      final b = Uri.parse('https://cdn.example.invalid/b');
      Future<void> attempt(Uri uri, String cookie, {bool fail = false}) async {
        await cache.negotiate(
          uri,
          {
            'Origin': 'https://example.invalid',
            'Referer': 'https://example.invalid/',
            'Cookie': cookie,
          },
          (headers) async {
            seen.add(headers);
            if (fail || headers.containsKey('Origin')) throw 403;
            return true;
          },
          (e) => e == 403,
        );
      }

      await attempt(a, 'first');
      expect(cache.lookup(b), StreamCdnHeaderPolicy.noOrigin);
      await attempt(b, 'second');
      expect(seen, hasLength(3));
      expect(seen.last['Cookie'], 'second');
      expect(seen.last.containsKey('Origin'), isFalse);
      await expectLater(attempt(b, 'third', fail: true), throwsA(403));
      expect(cache.lookup(a), isNull);
      expect(seen, hasLength(6));
    },
  );

  testWidgets(
    'online error stays top right and chapter loading has only one label',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final model = WorkDetailViewModel(
        workId: 'test',
        title: 'Work',
        seasons: [
          WorkSeasonViewData(
            seasonKey: 's',
            label: 'S',
            chapters: [
              WorkChapterViewData(
                chapterKey: 'ep',
                episodeNumber: 1,
                title: 'Title',
                sources: const [
                  WorkPlaySourceViewData(
                    sourceId: 'id',
                    displayName: 'Source',
                    routes: [
                      WorkPlayRouteViewData(routeId: 'auto', label: '自动线路'),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              WorkDetailView(
                model: model,
                onBack: () {},
                playPhase: StreamPlayPhaseState(
                  workId: 'test',
                  chapterKey: 'ep',
                  phase: StreamPlayPhase.sniffingStream,
                  startedAt: DateTime.now(),
                ),
              ),
              const VelaLeftSlideToast(
                positionInShell: true,
                toast: VelaToastMessage(
                  id: 1,
                  title: '在线播放失败',
                  kind: VelaToastKind.error,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final card = tester.getRect(
        find
            .descendant(
              of: find.byType(VelaLeftSlideToast),
              matching: find.byType(ClipRRect),
            )
            .first,
      );
      expect(card.top, 44);
      expect(card.right, 976);
      expect(
        card.overlaps(
          tester.getRect(
            find.byKey(const ValueKey('stream-workspace-back-work')),
          ),
        ),
        isFalse,
      );
      expect(find.textContaining('来源：'), findsNothing);
      expect(find.textContaining('嗅探视频流'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test(
    'calendar candidate upgrades only the Bangumi image authority',
    () async {
      final api = bangumi((request) {
        expect(request.url.path, '/calendar');
        return [
          for (final day in [1, 2])
            {
              'weekday': {'id': day},
              'items': [
                {
                  'id': day,
                  'name': 'Anime',
                  'images': {'large': 'http://lain.bgm.tv/a.jpg?q=1'},
                },
                {
                  'id': 43,
                  'name': 'Control',
                  'images': {
                    'large': 'http://lain.bgm.tv.example.invalid/a.jpg',
                  },
                },
              ],
            },
        ];
      });
      final days = (await api.fetchCalendar()).days;
      expect(days, hasLength(2));
      for (final day in days) {
        expect(day.items.first.coverUrl, 'https://lain.bgm.tv/a.jpg?q=1');
        expect(
          day.items.last.coverUrl,
          'http://lain.bgm.tv.example.invalid/a.jpg',
        );
      }
    },
  );

  test('decorated sequel never searches for the first season', () async {
    final queries = <String>[];
    final api = bangumi((request) {
      queries.add(jsonDecode(request.body)['variables']['title'] as String);
      return {
        'data': {
          'Page': {'media': <Object>[]},
        },
      };
    });
    await api.fetchEpisodeStills(811, name: 'CLANNAD ～AFTER STORY～');
    expect(queries, contains('CLANNAD AFTER STORY'));
    expect(queries, isNot(contains('CLANNAD')));
  });

  test('linked MAL id bypasses title resolution', () async {
    final urls = <Uri>[];
    final api = bangumi((request) {
      urls.add(request.url);
      return urls.length == 1
          ? {
              'id': 812,
              'type': 2,
              'name': 'Anime',
              'infobox': [
                {'key': 'MAL', 'value': 'https://myanimelist.net/anime/321'},
              ],
            }
          : {
              'mappings': {'mal_id': 321},
              'episodes': <String, Object>{},
            };
    });
    await api.fetchSubjectDetail(812, bypassCache: true);
    await api.fetchEpisodeStills(812, name: 'Anime');
    expect(urls[1].toString(), 'https://api.ani.zip/mappings?mal_id=321');
  });
}
