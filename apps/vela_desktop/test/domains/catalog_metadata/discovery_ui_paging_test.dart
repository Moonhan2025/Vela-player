import 'dart:async';
import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';

import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

Widget _host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
    child: Scaffold(body: child),
  ),
);

void main() {
  test('ranked feeds and known schedules share evidence without per-card requests', () async {
    final paths = <String>[];
    final store = BangumiDiscoveryStore(
      client: HttpBangumiSearchClient(
        client: MockClient((request) async {
          paths.add(request.url.path);
          final season = request.method == 'POST' && request.body.contains('air_date');
          final data = request.method == 'GET'
              ? [
                  for (final i in [1, 2, 3])
                    {
                      'id': i,
                      'subjectID': 41,
                      'sort': i,
                      'name': 'Ep',
                      'type': 0,
                      if (i != 3) 'airdate': i == 1 ? '2027-01-01' : '2027-01-05',
                    },
                ]
              : season
              ? [
                  {'id': 77, 'name': 'New', 'eps': 12},
                ]
              : [
                  {'id': 40, 'name': 'Unknown', 'date': '2026-12-01', 'eps': 52},
                  {
                    'id': 41,
                    'name': 'Ongoing',
                    'rank': 9,
                    'date': '2026-12-01',
                    'end_date': '2027-01-01',
                  },
                  {
                    'id': 42,
                    'name': 'Ended',
                    'rank': 4,
                    'date': '2026-10-01',
                    'end_date': '2026-12-31',
                  },
                ];
          return http.Response(jsonEncode({'total': data.length, 'data': data}), 200);
        }),
      ),
    );
    addTearDown(store.client.close);
    StreamDiscoveryPageRequest request(
      StreamDiscoverySection section, {
      List<BangumiSubjectCandidate> known = const [],
    }) => StreamDiscoveryPageRequest(
      section: section,
      page: 0,
      pageSize: 20,
      query: '',
      refresh: false,
      abortTrigger: Completer<void>().future,
      knownSubjects: known,
      anchor: DateTime.utc(2027),
      filters: (
        sort: 'rank',
        tagGroups: const <List<String>>[],
        from: null,
        until: null,
        minScore: null,
        platform: null,
      ),
    );
    final popular = await store.popularLoader()(request(StreamDiscoverySection.popular));
    expect(popular.items.map((e) => e.discoveryRank), [4, 9, null]);
    final known = mergeSearchResults(popular.items);
    final season = await store.currentSeasonLoader()(
      request(StreamDiscoverySection.currentSeason, known: known),
    );
    expect(season.items.map((e) => e.id), [77, 41]);
    expect(season.hasMore, isFalse);
    final week = request(StreamDiscoverySection.calendar, known: known);
    expect((await store.calendarLoader()(week)).calendarDays, isEmpty);
    expect((await store.refreshEpisodeCatalog(41)).isComplete, isTrue);
    final day = (await store.calendarLoader()(week)).calendarDays.single;
    expect(day.label, '星期五');
    expect(day.items.single.id, 41);
    expect(paths, ['/v0/search/subjects', '/v0/search/subjects', '/p1/subjects/41/episodes']);
  });

  test('season advances by raw rows only, including cleaned first/middle/tail pages', () async {
    final offsets = <int>[];
    final store = BangumiDiscoveryStore(
      client: HttpBangumiSearchClient(
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['offset']!);
          offsets.add(offset);
          return http.Response(
            jsonEncode({
              'data': [
                if (offset != 8)
                  for (var id = offset + 1; id <= offset + 2; id++)
                    {
                      'id': id,
                      'type': 2,
                      'name': 'T$id',
                      'eps': [3, 4, 7].contains(id) ? 12 : 0,
                    },
              ],
              'total': offset == 8 ? 30 : 8,
            }),
            200,
          );
        }),
      ),
    );
    addTearDown(store.client.close);
    for (var i = 0; i <= 4; i++) {
      final result = await store.currentSeasonLoader()(
        StreamDiscoveryPageRequest(
          section: StreamDiscoverySection.currentSeason,
          page: i,
          pageSize: 2,
          query: '',
          refresh: false,
          abortTrigger: Completer<void>().future,
        ),
      );
      expect(result.status, StreamDiscoveryPageStatus.complete);
      expect(result.hasMore, i < 3);
      expect(
        result.items.map((s) => s.id),
        <List<int>>[
          [],
          [3, 4],
          [],
          [7],
          [],
        ][i],
      );
    }
    expect(offsets, [0, 2, 4, 6, 8]);
  });

  testWidgets('all filtered page can advance and zero-keyword clearing cancels old search', (
    tester,
  ) async {
    final requests = <StreamDiscoveryPageRequest>[];
    final latePage = Completer<StreamDiscoveryPageResult>();
    const search = StreamDiscoverySection.search;
    await tester.pumpWidget(
      _host(
        StreamDiscoveryView(
          initialSection: search,
          onOpenSubject: (_) {},
          onManageSources: () {},
          loadSearch: (request) async {
            requests.add(request);
            if (request.query.isNotEmpty) return latePage.future;
            return StreamDiscoveryPageResult(
              items: request.page == 0
                  ? []
                  : [const BangumiSubjectCandidate(id: 7, name: 'Seven', nameCn: '')],
              status: StreamDiscoveryPageStatus.complete,
              hasMore: request.page == 0,
            );
          },
        ),
      ),
    );
    final state = tester.state<DiscoveryRequestState>(find.byType(StreamDiscoveryView));
    await tester.enterText(find.byType(TextField), 'old');
    state.submitSearch();
    await tester.enterText(find.byType(TextField), '');
    state.submitSearch();
    await tester.pumpAndSettle();
    latePage.complete(
      const StreamDiscoveryPageResult(items: [], status: StreamDiscoveryPageStatus.complete),
    );
    await tester.pumpAndSettle();
    expect(requests.map((q) => (q.query, q.page)), [('old', 0), ('', 0), ('', 1)]);
    expect(state.sections[search]!.items.single.id, 7);
    expect(state.sections[search]!.hasMore, isFalse);
  });
}
