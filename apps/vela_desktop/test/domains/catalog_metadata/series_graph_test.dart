import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/episodes.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';

import 'fixtures/series_graph_response.dart' show reply, root;

Map<String, Object> edge(int id, [String relation = '续集']) =>
    {'id': id, 'name': 'Alpha $id', 'type': 2, 'relation': relation};
int parent(http.Request r) => int.parse(r.url.pathSegments[2]);

// MockClient recreates http.Request and loses the transport abort signal.
class _Transport extends http.BaseClient {
  _Transport(this.handle);
  final Future<http.Response> Function(http.AbortableRequest) handle;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await handle(request as http.AbortableRequest);
    return http.StreamedResponse(Stream.value(response.bodyBytes), response.statusCode);
  }
}

void main() {
  group('bangumi series graph', () {
    test('B09 prequel edge survives shorter main story path', () async {
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'POST') return reply({'total': 0, 'data': <Object>[]});
        return reply(switch (parent(r)) {
          1 => [edge(2, '前传'), edge(3, '主线故事')],
          2 => [edge(3, '前传')],
          _ => <Object>[],
        });
      }));
      final graph = (await client.fetchSeriesGraph(root))!;
      expect(graph.complete, isTrue);
      expect(subtitleSequelQueries(graph, 'TV', {}), isEmpty);
    });
    testWidgets('B08 cameo stays visible outside graph group', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'GET') {
          return reply([if (parent(r) == 1) ...[
            {...edge(2), 'name': '星海 第二季'}, edge(9, '角色出演'),
          ]]);
        }
        return reply({'total': 2, 'data': [
          {...edge(1), 'name': '星海'}, {...edge(9), 'name': '星海：联动篇'},
        ]});
      }));
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StreamDiscoveryView(
          initialSection: StreamDiscoverySection.search,
          loadSearch: BangumiDiscoveryStore(client: client).searchLoader(),
          onOpenSubject: (_) {}, onManageSources: () {},
        )),
      )));
      final state = tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
      state.searchController.text = '星海';
      state.submitSearch();
      await tester.pumpAndSettle();
      expect(find.textContaining('系列入口'), findsOneWidget);
      expect(find.text('星海：联动篇'), findsOneWidget);
      expect(find.text('独立作品'), findsOneWidget);
    });
    testWidgets('production search commits clickable base, preserves page two and fences late graphs', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const search = StreamDiscoverySection.search;
      final offsets = <int>[];
      final gates = {1: Completer<void>(), 5: Completer<void>()};
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'GET') {
          final id = parent(r);
          await gates[id]?.future;
          return reply([if (id == 1) edge(2), if (id == 5) edge(6)]);
        }
        final body = jsonDecode(r.body);
        if (body['sort'] == 'heat') return reply({'data': <Object>[], 'total': 0});
        final offset = int.parse(r.url.queryParameters['offset']!);
        offsets.add(offset);
        final id = switch (body['keyword']) {'Alpha' => 1, 'Beta' => 5, _ => 7};
        return reply({'total': 3, 'data': offset == 0 ? [edge(id)] : [edge(2), edge(3)]});
      }));
      var opened = 0;
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StreamDiscoveryView(
          initialSection: search, pageSize: 1,
          loadSearch: BangumiDiscoveryStore(client: client).searchLoader(),
          onOpenSubject: (item) => opened = item.id,
          onManageSources: () {},
        )),
      )));
      final state = tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
      final page = state.sections[search]!;
      Future<void> submit(String query) async {
        state.searchController.text = query;
        state.submitSearch();
        await tester.pumpAndSettle();
      }
      await submit('Alpha');
      expect(page.items.single.id, 1);
      expect(page.hasMore, isTrue);
      expect(page.busy, isFalse);
      expect(page.graphAbort, isNotNull);
      await tester.tap(find.text('Alpha 1'));
      await tester.pump();
      expect(opened, 1);
      state.loadMore(search);
      await tester.pumpAndSettle();
      gates[1]!.complete();
      await tester.pumpAndSettle();
      expect(page.items.map((item) => item.id), [1,2,3]);
      expect(page.hasMore, isFalse);
      expect(page.nextPage, 2);
      expect(offsets, [0,1]);
      expect(find.textContaining('系列入口'), findsOneWidget);
      await submit('Beta');
      final token = page.graphAbort!;
      await submit('Gamma');
      gates[5]!.complete();
      await tester.pumpAndSettle();
      expect(token.isCompleted, isTrue);
      expect(page.items.single.id, 7);
      expect(client.cachedSeriesGraph(5), isNull);
      await tester.tap(find.text('Alpha 7'));
      await tester.pump();
      expect(opened, 7);
    });

    test('shared graph and still completion keep independent cache entries', () async {
      final gate = Completer<void>();
      var zip = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.url.host == 'graphql.anilist.co') {
          return reply({'data': {'Page': {'media': [
            {'id': 1, 'title': {'native': 'Alpha'}},
          ]}}});
        }
        if (r.url.host == 'api.ani.zip') {
          zip++;
          return reply({'episodes': {'1': {'image': 'https://example.invalid/1'}}});
        }
        if (r.method == 'POST') return reply({'total': 0, 'data': <Object>[]});
        await gate.future;
        return reply(<Object>[]);
      }));
      final graph = client.fetchSeriesGraph(root);
      final rows = await client.fetchEpisodeStills(1, name: 'Alpha');
      expect(rows, isNotEmpty);
      gate.complete();
      expect((await graph)!.complete, isTrue);
      expect(client.cachedSeriesGraph(1), isNotNull);
      expect(await client.fetchEpisodeStills(1, name: 'Alpha'), rows);
      expect(zip, 1);
    });

    test('timeline and multi-parent main path independent of response order', () async {
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'POST') {
          return reply({'total': 3, 'data': [
            {...edge(1), 'date':'2025-01-01'},
            {...edge(8), 'name':'Alpha S3', 'date':'2026-01-01'},
            {...edge(9), 'name':'Alpha', 'date':'2020-01-01'},
            {...edge(10), 'name':'Alpha S4'},
          ]});
        }
        return reply(switch (parent(r)) {
          1 => [edge(10, '角色出演'), edge(2), {...edge(3), 'date':'2024-01-01'}],
          2 => [edge(4,'番外篇')],
          3 => [edge(4,'main story')],
          _ => <Object>[],
        });
      }));
      final graph = (await client.fetchSeriesGraph(root))!;
      expect(graph.nodes.map((n) => n.subject.id), [3,1,8,2,4]);
      expect(graph.nodes.last.parentId, 3);
      expect(graph.nodes.last.depth, 2);
    });

    test('base page commits before relations, independent compatibility cache', () async {
      final gate = Completer<void>();
      var gets = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'POST') return reply({'total': 3, 'data': [edge(1)]});
        gets++;
        await gate.future;
        return reply([edge(2)]);
      }));
      final store = BangumiDiscoveryStore(client: client);
      final page = await store.refreshSearchPage('Alpha', limit: 1);
      expect(page.attemptedValue!.items.single.id, 1);
      expect(gets, 0);
      gate.complete();
      expect((await client.searchAnimePage('Alpha', limit: 1)).items.length, 2);
      expect((await client.searchAnimeBasePage('Alpha', limit: 1)).items.length, 1);
    });

    test('bounded BFS rejects bridges, cycles and unrelated heat, expires exactly', () async {
      var now = DateTime.utc(2026);
      final calls = <int>[];
      var heat = 0;
      final client = HttpBangumiSearchClient(clock: () => now, client: MockClient((r) async {
        if (r.method == 'POST') {
          heat++;
          expect(jsonDecode(r.body)['sort'], 'heat');
          return reply({'total': 1, 'data': [edge(77)]});
        }
        final id = parent(r);
        calls.add(id);
        return reply([
          edge(1), edge(id + 1, '續集'), edge(id + 1),
          for (final bad in ['角色出演','角色客串','联动','共同角色','合作企划','改编','原作','音乐','游戏','漫画','小说',''])
            edge(90, bad),
          {...edge(91), 'type': 1},
          if (id == 1) edge(88, '衍生'),
        ]);
      }));
      final graph = (await client.fetchSeriesGraph(root))!;
      expect(graph.nodes.map((n) => n.subject.id), [1,2,88,3,4,5]);
      expect(calls, [1,2,3,4]);
      expect(heat, 1);
      expect(() => graph.nodes.clear(), throwsUnsupportedError);
      now = now.add(const Duration(minutes: 9, seconds: 59));
      expect(await client.fetchSeriesGraph(root), same(graph));
      expect(heat, 1);
      now = now.add(const Duration(seconds: 1));
      expect(client.cachedSeriesGraph(1), isNull);
    });

    test('stable parent order, shared budget and admission cap', () async {
      var active = 0;
      var peak = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        final id = parent(r);
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(Duration(milliseconds: id == 2 ? 10 : 1));
        active--;
        return reply(id == 1 ? [edge(2),edge(3),edge(4)] :
            [for (var i = 0; i < 100; i++) edge(id * 100 + i)]);
      }));
      final graph = (await client.fetchSeriesGraph(root))!;
      expect(graph.nodes.length, 40);
      expect(graph.nodes.last.subject.id, 235);
      expect(graph.truncated, isTrue);
      expect(peak, inInclusiveRange(1, 2));
      expect(client.cachedSeriesGraph(1), isNull);
    });

    test('last subscriber stops the actual request and failed refresh preserves cache', () async {
      final started = Completer<void>();
      final released = Completer<void>();
      final stop = Completer<void>();
      var fail = false;
      final client = HttpBangumiSearchClient(client: _Transport((request) async {
        if (!started.isCompleted) {
          started.complete();
          await request.abortTrigger;
          released.complete();
        }
        if (fail) return http.Response('', 500);
        return reply(request.method == 'POST'
            ? {'total': 0, 'data': <Object>[]} : <Object>[]);
      }));
      final pending = client.fetchSeriesGraph(root, abortTrigger: stop.future);
      await started.future;
      stop.complete();
      expect(await pending, isNull);
      await released.future.timeout(const Duration(seconds: 1));
      expect(client.cachedSeriesGraph(1), isNull);
      final cached = await client.fetchSeriesGraph(root);
      fail = true;
      final partial = await client.fetchSeriesGraph(root, bypassCache:true);
      expect(partial!.complete, isFalse);
      expect(client.cachedSeriesGraph(1), same(cached));
    });

    test('only 64 complete root snapshots are retained', () async {
      final client = HttpBangumiSearchClient(client: MockClient((r) async =>
          reply(r.method == 'POST' ? {'total':0, 'data': <Object>[]} : <Object>[])));
      for (var id = 1; id <= 65; id++) {
        await client.fetchSeriesGraph(BangumiSubjectCandidate(id:id,name:'X',nameCn:''));
      }
      expect(client.cachedSeriesGraph(1), isNull);
      expect(client.cachedSeriesGraph(2), isNotNull);
      expect(client.cachedSeriesGraph(65), isNotNull);
    });

    test('shared observers detach independently and last cancellation fences cache', () async {
      final gate = Completer<void>();
      var gets = 0;
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'POST') return reply({'total': 0, 'data': <Object>[]});
        gets++;
        await gate.future;
        return reply([]);
      }));
      final stop = Completer<void>();
      final first = client.fetchSeriesGraph(root, abortTrigger: stop.future);
      final second = client.fetchSeriesGraph(root);
      await Future<void>.delayed(Duration.zero);
      stop.complete();
      expect(await first, isNull);
      gate.complete();
      expect(await second, isNotNull);
      expect(gets, 1);
      final old = client.cachedSeriesGraph(1);
      expect(await client.fetchSeriesGraph(root, bypassCache: true, abortTrigger: stop.future), isNull);
      expect(client.cachedSeriesGraph(1), same(old));
    });
  });

  group('series graph edge cases', () {
    test('B09 inverse sequel edge survives shorter main story path', () async {
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'POST') return reply({'total': 0, 'data': <Object>[]});
        return reply(switch (parent(r)) {
          1 => [edge(2, '前传'), edge(3, '主线故事')],
          3 => [edge(2, '续集')],
          _ => <Object>[],
        });
      }));
      final graph = (await client.fetchSeriesGraph(root))!;
      expect(graph.complete, isTrue);
      expect(subtitleSequelQueries(graph, 'TV', {}), isEmpty);
    });
    testWidgets('B08 overflow cameo stays visible outside graph group', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 1500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = HttpBangumiSearchClient(client: MockClient((r) async {
        if (r.method == 'GET') {
          return reply([if (parent(r) == 1) ...[
            {...edge(2), 'name': '星海 第二季'}, for (var id = 10; id <= 51; id++) edge(id, '角色出演'),
          ]]);
        }
        return reply({'total': 3, 'data': [
          {...edge(1), 'name': '星海'}, {...edge(50), 'name': '星海：联动篇'}, {...edge(51), 'name': '星海：客串篇'},
        ]});
      }));
      await tester.pumpWidget(MaterialApp(home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
        child: Scaffold(body: StreamDiscoveryView(
          initialSection: StreamDiscoverySection.search,
          loadSearch: BangumiDiscoveryStore(client: client).searchLoader(),
          onOpenSubject: (_) {}, onManageSources: () {},
        )),
      )));
      final state = tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
      state.searchController.text = '星海';
      state.submitSearch();
      await tester.pumpAndSettle();
      expect(find.textContaining('系列入口'), findsOneWidget);
      expect(find.text('星海：联动篇'), findsOneWidget);
      expect(find.text('独立作品'), findsOneWidget);
    });

    test('cached 25..27 cannot fill aligned 13..15, even on date hits', () async {
      final dir = Directory.systemTemp.createTempSync();
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File.fromUri(dir.uri.resolve('data.json'))
        ..writeAsStringSync(jsonEncode({'items': [
          {'type':'tv', 'title':'Alpha', 'sites': [
            {'site':'bangumi','id':2}, {'site':'mal','id':'290'},
          ]},
        ]}));
      var calls = 0;
      final client = HttpBangumiSearchClient(fallback: BangumiDataFallbackClient(cache: file),
          client: MockClient((r) async {
        calls++;
        return reply({'mappings': {'mal_id':290}, 'episodes': {
          for (var n = 1; n <= 3; n++) '$n': {
            'image': 'https://images.example/$n', 'seasonNumber': 2,
            'absoluteEpisodeNumber': 24+n, 'airDate': '2026-01-0$n',
          },
        }});
      }));
      for (final offset in [24, 12]) {
        final alignment = EpisodeAlignment(isCatalogComplete: true, targetSeasonNumber: 2,
            catalog: [for (var n=1; n<=3; n++) (externalEpisodeId:n, rawSort:n+offset, kind:0)]);
        final rows = await client.fetchEpisodeStills(2, seasonNumber: 2, episodeCount: 3,
            catalogComplete: true, airDates: episodeStillTargets([
              for (var n = 1; n <= 3; n++)
                BangumiEpisodeEntry(externalId: n, type: 0, rawSort: (n+offset).toDouble(),
                    displayNumber: '$n', order: n, title: '', airDate: n == 1 ? DateTime.utc(2026) : null),
            ], alignment));
        expect(rows.length, offset == 24 ? 3 : 0);
      }
      expect(calls, 1);
    });
    for (final reverse in [true, false]) {
      for (final id in [1, 2, 3]) {
        test('B10 raw direct id $id reverse=$reverse', () async {
          final dir = Directory.systemTemp.createTempSync();
          addTearDown(() => dir.deleteSync(recursive: true));
          final file = File.fromUri(dir.uri.resolve('data.json'))
            ..writeAsStringSync(jsonEncode({'items': [
              {'type': 'tv', 'title': 'Alpha', 'sites': [
                {'site':'bangumi','id':id}, {'site':id == 2 ? 'mal' : 'anidb','id':'290'},
              ]},
            ]}));
          var calls = 0;
          final count = reverse ? 3 : 12;
          final client = HttpBangumiSearchClient(fallback: id == 1 ? null : BangumiDataFallbackClient(cache: file),
              client: MockClient((r) async {
            if (r.url.path == '/v0/subjects/1') {
              return reply({'id': 1, 'infobox': [
                {'key':'MyAnimeList', 'value':'https://myanimelist.net/anime/290'},
              ]});
            }
            expect(r.url.queryParameters[id == 3 ? 'anidb_id' : 'mal_id'], '290');
            calls++;
            return reply({'mappings': {'mal_id':290, 'anidb_id':290}, 'episodes': {
              for (var n = 1; n <= count; n++) '$n': {
                'image': 'https://images.example/$n', 'seasonNumber': 2,
                if (reverse) 'absoluteEpisodeNumber': 16-n,
                if (n == 1) 'airDate': '2026-01-01',
              },
            }});
          }));
          if (id == 1) await client.fetchSubjectDetail(id);
          await client.fetchEpisodeStills(id, episodeCount: count);
          final total = reverse ? 3 : 13;
          final rows = await client.fetchEpisodeStills(id, seasonNumber: 2,
              episodeCount: total, catalogComplete: true, airDates: {
                for (var n = 1; n <= total; n++) n: n == 1 ? DateTime.utc(2026) : null,
              });
          expect(calls, 1);
          expect(rows.keys, reverse ? isEmpty : equals([1]));
        });
      }
    }
  });
}
