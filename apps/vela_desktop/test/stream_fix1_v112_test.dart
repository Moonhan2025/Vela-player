import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_discovery/history_titles.dart' as history;
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

const _final = '进击的巨人 最终季 Part.2';
const _original = '進撃の巨人 The Final Season Part 2';
const _query = StreamEpisodeQuery(
  aliases: [_final, _original],
  episodeNumber: 76,
  seasonEpisodeNumber: 1,
);
StreamRoadMatchResult _road(
  StreamEpisodeQuery query,
  List<String> names, {
  String road = '线路',
  int? season,
}) => matchStreamChapterRoads(
  work: query,
  confirmedSeasonNumber: season,
  roads: [StreamChapterRoad(roadIndex: 0, roadNumber: 1, roadName: road, chapterNames: names)],
).single;
StreamMatchTier _tier(
  StreamEpisodeQuery query,
  String name, {
  List<String> other = const [],
  int? year,
}) => matchStreamSearchResults(
  work: query,
  candidates: [StreamSearchCandidate(title: name, alternateTitles: other, year: year)],
).tier;
http.Response _json(Object body) => http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
const _root = 'https://example.invalid';
const _row = {'id': 525565, 'type': 2, 'name': '相反的你和我'};
void main() {
  test('Helium history coalesces only requests with the same projection', () async {
    final gate = Completer<void>();
    var calls = 0;
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient((r) async {
        calls++;
        await gate.future;
        return _json({..._row, 'summary': '完整详情'});
      }),
    );
    final light = history.streamSubjectDetail(client, 525565, titleOnly: true);
    final rich = history.streamSubjectDetail(client, 525565);
    final alsoRich = history.streamSubjectDetail(client, 525565);
    gate.complete();
    expect((await light)?.name, '相反的你和我');
    expect((await rich)?.summary, '完整详情');
    expect((await alsoRich)?.summary, '完整详情');
    expect(calls, 2);
  });
  test('A17 only identical chapter targets collapse at equal strength', () {
    for (final duplicate in [true, false]) {
      final road = matchStreamChapterRoads(
        work: const StreamEpisodeQuery(aliases: ['星海'], episodeNumber: 1),
        roads: [
          StreamChapterRoad(
            roadIndex: 0,
            roadNumber: 1,
            roadName: '线路',
            chapterNames: const ['第1集', '第1集'],
            chapterTargets: ['a', duplicate ? 'a' : 'b'],
          ),
        ],
      ).single;
      expect(road.uniqueAllowedChapterIndex, duplicate ? 0 : null);
    }
  });

  test('A06 merge evidence takes precedence over an unscoped local number', () {
    const local = StreamEpisodeQuery(aliases: [_final], episodeNumber: 1, mergedEpisodeNumber: 17);
    expect(_road(local, ['第1集', '第17集']).uniqueAllowedChapterIndex, 1);
  });

  testWidgets('Discovery search loader shows linked second season in series gateway', (
    tester,
  ) async {
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient(
        (r) async => r.method == 'POST'
            ? _json({
                'data': [_row],
                'total': 1,
              })
            : _json([
                {'id': 7, 'type': 2, 'relation': '续集', 'name': '相反的你和我 第二季'},
              ]),
      ),
    );
    final store = BangumiDiscoveryStore(client: client);
    final opened = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
          child: Scaffold(
            body: StreamDiscoveryView(
              initialSection: StreamDiscoverySection.search,
              onOpenSubject: (e) => opened.add(e.id),
              onManageSources: () {},
              onBack: () {},
              loadSearch: store.searchLoader(),
            ),
          ),
        ),
      ),
    );
    await tester.enterText(find.byKey(const ValueKey('stream-discovery-search-field')), '相反');
    await tester.tap(find.byKey(const ValueKey('stream-discovery-search-submit')));
    await tester.pumpAndSettle();
    expect(find.text('系列入口 · 相反的你和我'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('stream-discovery-subject-search-7')));
    await tester.pump();
    expect(opened, [7]);
  });

  test('A03 title lookup may join a rich flight but never the reverse', () async {
    for (final richFirst in [false, true]) {
      var calls = 0;
      final gate = Completer<void>();
      final client = HttpBangumiSearchClient(
        baseUrl: _root,
        client: MockClient((r) async {
          calls++;
          await gate.future;
          return _json({..._row, 'summary': '完整详情', 'date': '2026-01-01'});
        }),
      );
      Future<BangumiSubjectDetail?> light() =>
          history.streamSubjectDetail(client, 525565, titleOnly: true);
      Future<BangumiSubjectDetail?> rich() => client.streamSubjectDetail(525565);
      final first = richFirst ? rich() : light();
      final second = richFirst ? light() : rich();
      final third = rich();
      gate.complete();
      final results = await Future.wait([first, second, third]);
      expect(results[richFirst ? 0 : 1]?.summary, '完整详情');
      expect(results.last?.date, '2026-01-01');
      expect(results[richFirst ? 1 : 0]?.name, '相反的你和我');
      expect(calls, richFirst ? 1 : 2);
    }
  });
  test('A04 late detail cannot overwrite a successful refresh', () async {
    final gate = Completer<void>();
    var calls = 0;
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient((r) async {
        final n = ++calls;
        if (n == 1) await gate.future;
        return _json({..._row, 'summary': 'v$n'});
      }),
    );
    final pending = client.streamSubjectDetail(525565);
    await Future<void>.delayed(Duration.zero);
    expect((await client.streamSubjectDetail(525565, bypassCache: true))?.summary, 'v2');
    gate.complete();
    await pending;
    expect((await client.streamSubjectDetail(525565))?.summary, 'v2');
  });
  test('Discovery failed enrichment leaves primary page usable', () async {
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient(
        (r) async => r.method == 'POST'
            ? _json({
                'data': [_row],
                'total': 1,
              })
            : http.Response('', 503),
      ),
    );
    final page = await client.searchAnimePage('相反');
    expect(page.isComplete, isTrue);
    expect(page.items.single.id, 525565);
  });
  test('A06 76, 17 and 1 require independent evidence', () {
    const merged = StreamEpisodeQuery(
      aliases: [_final],
      episodeNumber: 76,
      seasonEpisodeNumber: 1,
      mergedEpisodeNumber: 17,
    );
    const anchored = StreamEpisodeQuery(
      aliases: [_final],
      episodeNumber: 76,
      seasonEpisodeNumber: 1,
      episodeTitle: '断罪',
    );
    expect(_road(merged, ['第1集', '第17集']).uniqueAllowedChapterIndex, 1);
    expect(_road(anchored, ['第1集', '第17集 断罪']).uniqueAllowedChapterIndex, 1);
    expect(_road(anchored, ['第1集', '第17集 断罪', '第18集 断罪']).uniqueAllowedChapterIndex, isNull);
    expect(_road(_query, ['第1集'], road: 'Part.2').uniqueAllowedChapterIndex, 0);
    expect(_road(_query, ['第76集']).uniqueAllowedChapterIndex, 0);
    expect(_road(_query, ['第1集']).uniqueAllowedChapterIndex, isNull);
    expect(_road(_query, ['第1集'], road: 'Part.1').uniqueAllowedChapterIndex, isNull);
  });
  test('A06 part-local sort one cannot open a merged first episode', () {
    const local = StreamEpisodeQuery(aliases: [_final], episodeNumber: 1);
    expect(_road(local, ['第1集', '第17集']).numberingConflict, isTrue);
    expect(_road(local, ['第1集'], road: 'Part.2').uniqueAllowedChapterIndex, 0);
  });
  test('A15 episode one single feature accepts positive labels only', () {
    const one = StreamEpisodeQuery(aliases: ['天气之子'], episodeNumber: 1, singleFeature: true);
    for (final label in ['正片', 'HD中字', 'BD', '1080P', '全集']) {
      expect(_road(one, [label]).uniqueAllowedChapterIndex, 0, reason: label);
    }
    expect(_road(one, ['PV 正片']).uniqueAllowedChapterIndex, isNull);
  });
  test('A08 missing alias arc cannot rescue a conflicting primary', () {
    const work = StreamEpisodeQuery(aliases: ['星海 最终季', 'Star Ocean']);
    expect(_tier(work, 'Star Ocean'), StreamMatchTier.exactAllowed);
    expect(_tier(work, '星海 完结篇', other: ['Star Ocean']), StreamMatchTier.rejected);
  });
  test('A11 alternate cannot silently supply missing sequel evidence', () {
    const work = StreamEpisodeQuery(aliases: ['星海 S2', 'Star Ocean S2']);
    expect(_tier(work, '星海', other: ['Star Ocean S2']), isNot(StreamMatchTier.exactAllowed));
  });
  test('A13 standalone part marker is never a chapter number', () {
    expect(_road(_query, ['Part.2']).matches.single.parsedEpisodeNumber, isNull);
  });
  test('A02 scoped season allows a labelled chapter but rejects conflicts', () {
    const q = StreamEpisodeQuery(aliases: ['CLANNAD 〜AFTER STORY〜'], episodeNumber: 1);
    expect(_road(q, ['S02E01'], season: 2).uniqueAllowedChapterIndex, 0);
    expect(_road(q, ['S01E01'], season: 2).uniqueAllowedChapterIndex, isNull);
  });

  test('Cover exact fake ranges and private controls', () {
    const policy = StreamAddressPolicy.artwork();
    for (final ip in ['198.18.0.1', '198.19.255.254', 'fdfe:dcba:9876::1']) {
      expect(policy.allowsAddress(InternetAddress(ip)), isTrue);
      expect(const StreamAddressPolicy.production().allowsAddress(InternetAddress(ip)), isFalse);
    }
    for (final ip in ['127.0.0.1', '10.0.0.1', 'fdfe:dcba:9877::1', 'fc00::1']) {
      expect(policy.allowsAddress(InternetAddress(ip)), isFalse);
    }
  });
  test('B10 disk cover upgrade and A01 snapshot alias union', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final cache = BangumiDiscoveryCache(directory: dir);
    for (final a in ['a', 'b']) {
      await cache.writeSubjectPage(
        a,
        BangumiSubjectPage(
          items: [
            BangumiSubjectCandidate(
              id: 7,
              name: 'a',
              nameCn: '',
              aliases: [a],
              coverUrl: 'http://lain.bgm.tv/a',
            ),
          ],
          total: 1,
          offset: 0,
          limit: 1,
          status: BangumiFetchStatus.complete,
          issue: null,
        ),
      );
    }
    final cold = BangumiDiscoveryCache(directory: dir);
    expect((await cold.readSubjectPage('a'))!.value.items.single.coverUrl, 'https://lain.bgm.tv/a');
    for (final a in ['c', 'd']) {
      cold.rememberSubjects([
        BangumiSubjectCandidate(id: 7, name: 'a', nameCn: '', aliases: [a]),
      ]);
    }
    expect((await cold.offlineSubjects())[7]!.aliases, unorderedEquals(['a', 'b', 'c', 'd']));
  });
  test('A04 detail endpoint isolation, TTL and bypass', () async {
    var now = DateTime.utc(2026);
    var n = 0;
    HttpBangumiSearchClient client(String url) => HttpBangumiSearchClient(
      baseUrl: url,
      clock: () => now,
      client: MockClient((r) async => _json({..._row, 'summary': 'v${++n}'})),
    );
    final a = client(_root), b = client('$_root/alt');
    Future<String?> read(HttpBangumiSearchClient c, {bool bypass = false}) async =>
        (await c.fetchSubjectDetail(525565, bypassCache: bypass))?.summary;
    expect(await read(a), 'v1');
    expect(await read(b), 'v2');
    expect(await read(a), 'v1');
    now = now.add(const Duration(days: 1));
    expect(await read(a), 'v3');
    expect(await read(a, bypass: true), 'v4');
  });
  test('Discovery first anime only, typed relations, pagination and cache', () async {
    final paths = <String>[];
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient((r) async {
        paths.add(r.url.path);
        if (r.method == 'POST') {
          return _json({
            'data': [
              _row,
              {'id': 9, 'name': '另一部'},
            ],
            'total': 3,
          });
        }
        return _json([
          for (final (id, type, relation) in [
            (7, 2, '续集'),
            (7, 2, '续集'),
            (8, 2, '前传'),
            (9, 2, '续集'),
            (10, 1, '续集'),
            (11, 2, '改编'),
            (525565, 2, '前传'),
          ])
            {'id': id, 'type': type, 'relation': relation, 'name': '相反的你和我 第$id季'},
        ]);
      }),
    );
    for (var i = 0; i < 2; i++) {
      final page = await client.searchAnimePage('正相反的你和我', limit: 2);
      expect(page.items.map((e) => e.id), [525565, 9, 7, 8]);
    }
    await client.searchAnimePage('正相反的你和我', offset: 2, limit: 2);
    expect(paths, ['/v0/search/subjects', '/v0/subjects/525565/subjects', '/v0/search/subjects']);
  });
  test('Discovery cancellation interrupts enrichment without poisoning cache', () async {
    final abort = Completer<void>();
    var count = 0;
    final client = HttpBangumiSearchClient(
      baseUrl: _root,
      client: MockClient((r) async {
        if (r.method == 'POST') {
          return _json({
            'data': [_row],
            'total': 1,
          });
        }
        count++;
        if (!abort.isCompleted) {
          abort.complete();
          return Completer<http.Response>().future;
        }
        return _json([]);
      }),
    );
    await client
        .searchAnimePage('相反', abortTrigger: abort.future)
        .timeout(const Duration(seconds: 1));
    await client.searchAnimePage('相反');
    expect(count, 2);
  });
  test('A05 planner wave dash, dotted forms and Chinese priority', () {
    expect(StreamSearchQueryPlanner.sanitize('CLANNAD 〜AFTER STORY〜'), 'CLANNAD AFTER STORY');
    final plan = StreamSearchQueryPlanner.fromAliases(
      expandStreamSearchAliases([_final, _original]),
    );
    expect(plan.first, _final);
    expect(plan, containsAll(['进击的巨人 最终季 Part 2', '进击的巨人 最终季 Part2', '进击的巨人 最终季']));
    for (final word in ['Vol', 'Cour', 'Part']) {
      expect(
        StreamSearchQueryPlanner.plan(title: '星海 $word.1'),
        containsAll(['星海 $word 1', '星海 ${word}1']),
      );
    }
  });
  test('A07 A09 seasonal hints independent of part and ordering', () {
    expect(
      streamSubjectSeason(const BangumiSubjectCandidate(id: 1, name: _final, nameCn: '')),
      isNull,
    );
    for (final names in [
      [_final, '进击的巨人 第四季'],
      ['进击的巨人 第四季', _final],
    ]) {
      expect(StreamEpisodeQuery(aliases: names).inferredSeason, 4);
    }
    expect(const StreamEpisodeQuery(aliases: ['星海 S2', '星海 S3']).inferredSeason, isNull);
  });
  test('A08 original final season with alternate arc markers', () {
    expect(_tier(_query, _original), StreamMatchTier.exactAllowed);
    expect(_tier(_query, '进击的巨人 最终季 Part.1'), StreamMatchTier.rejected);
    expect(_tier(_query, '进击的巨人 最终季'), StreamMatchTier.ambiguousConfirm);
  });
  test('A11 primary season cannot be poisoned or rescued by alternate', () {
    const work = StreamEpisodeQuery(aliases: ['星海 第二季']);
    expect(_tier(work, '星海 S2', other: ['星海 S1']), StreamMatchTier.exactAllowed);
    expect(_tier(work, '星海 S1', other: ['星海 S2']), StreamMatchTier.rejected);
  });
  test('A12 extras disallowed even as only match', () {
    for (final label in ['预告', 'PV', '真人', '剪辑']) {
      expect(
        _tier(const StreamEpisodeQuery(aliases: ['星海']), '星海 $label'),
        StreamMatchTier.rejected,
      );
      expect(
        _road(const StreamEpisodeQuery(aliases: ['星海'], episodeNumber: 1), [
          '第1集 $label',
        ]).uniqueAllowedChapterIndex,
        isNull,
      );
    }
  });
  test('A13 S02E01 parses both numbers', () {
    final match = _road(const StreamEpisodeQuery(aliases: ['星海 S2'], episodeNumber: 1), ['S02E01']);
    expect(match.matches.single.parsedEpisodeNumber, 1);
    expect(match.uniqueAllowedChapterIndex, 0);
  });
  test('A14 chapter part conflict and scoped part', () {
    expect(_road(_query, ['Part.1 第1集']).matches.single.reason, StreamMatchReason.segmentMismatch);
    expect(_road(_query, ['Part.2 第1集']).uniqueAllowedChapterIndex, 0);
  });
  test('A06 merged numbering requires anchor, never assumes offset', () {
    expect(_road(_query, ['第1集', '第17集']).numberingConflict, isTrue);
    expect(
      _road(_query, ['第1集', '第17集 开始', '第18集'], road: '最终季').uniqueAllowedChapterIndex,
      isNull,
    );
    expect(_road(_query, ['第1集', '第17集 开始', '第18集']).uniqueAllowedChapterIndex, isNull);
    expect(_road(_query, ['第76集']).uniqueAllowedChapterIndex, 0);
  });
  test('A15 confirmed TV special with explicit high sort only', () {
    const special = StreamEpisodeQuery(
      aliases: ['星海'],
      kind: StreamEpisodeKind.special,
      episodeNumber: 23,
      confirmedSpecialSort: true,
    );
    expect(_road(special, ['第22集', '第23集'], season: 1).uniqueAllowedChapterIndex, 1);
    expect(_road(special, ['第23集']).uniqueAllowedChapterIndex, isNull);
    const unknown = StreamEpisodeQuery(
      aliases: ['星海'],
      kind: StreamEpisodeKind.special,
      episodeNumber: 2,
    );
    expect(_road(unknown, ['第1集', '第2集'], season: 1).uniqueAllowedChapterIndex, isNull);
  });
  test('A17 equal chapter scores require selection', () {
    expect(
      _road(const StreamEpisodeQuery(aliases: ['星海'], episodeNumber: 1), [
        '第1集',
        '第1集',
      ]).uniqueAllowedChapterIndex,
      isNull,
    );
  });
  test('cross season and year never auto-open', () {
    const work = StreamEpisodeQuery(aliases: ['赛博朋克：边缘行者 2'], year: 2026);
    for (final title in ['赛博朋克：边缘行者', '赛博朋克：边缘行者 第一季']) {
      expect(_tier(work, title), isNot(StreamMatchTier.exactAllowed));
    }
    expect(_tier(work, work.aliases.single, year: 2024), StreamMatchTier.rejected);
  });
  test('movie labels match single feature, reject preview', () {
    const movie = StreamEpisodeQuery(aliases: ['天气之子'], kind: StreamEpisodeKind.movie);
    for (final label in ['正片', 'HD', 'BD', '1080P', '全集', 'HD中字']) {
      expect(_road(movie, [label]).uniqueAllowedChapterIndex, 0, reason: label);
    }
    expect(_road(movie, ['预告 HD']).uniqueAllowedChapterIndex, isNull);
  });
}
