import 'dart:convert';
import 'dart:io';

import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/playback.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/episodes.dart';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

const root = BangumiSubjectCandidate(id: 1, name: 'Alpha', nameCn: '');
Map<String, Object> edge(int id, [String relation = '续集']) =>
    {'id': id, 'name': 'Alpha $id', 'type': 2, 'relation': relation};
http.Response reply(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
int parent(http.Request r) => int.parse(r.url.pathSegments[2]);

void main() {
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
}
