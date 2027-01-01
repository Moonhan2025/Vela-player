import 'dart:convert';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_directory_discovery.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/remote/auth/stream_transport.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/media/stream_rule_adapter.dart';
import 'package:vela_desktop/src/media/stream_rule_import.dart';
import 'package:vela_desktop/src/media/stream_rule_resolution.dart';
import 'package:vela_desktop/src/media/stream_search_query_planner.dart';
import 'package:vela_desktop/src/media/stream_source_probe_pool.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';

const _after = 'CLANNAD 〜AFTER STORY〜';
const _sequel = '团子大家族 第二季';
const _film = '剧场版 链锯人 蕾塞篇';
const _youth = '青春猪头少年不会梦到';
const _friend = '$_youth亲爱好朋友';
const _work = StreamEpisodeQuery(aliases: [_after], seasonNumber: 2, episodeNumber: 1);

final _rule = const StreamRuleImporter()
    .importPayload({
      'name': '测试来源',
      'version': '1',
      'enabled': true,
      'baseUrl': 'https://example.invalid',
      'searchMode': 'xpath',
      'searchURL': '/search?q=@keyword',
      'searchList': '//li',
      'searchName': './a/text()',
      'searchResult': './a/@href',
      'chapterMode': 'xpath',
      'chapterRoads': '//div',
      'chapterResult': './a',
    })
    .entries
    .single
    .compiled!;

final class _Fixture implements StreamRuleHttpClient {
  _Fixture(this.names, {this.requiredQuery});
  final List<String> names;
  final String? requiredQuery;
  final queries = <String>[];

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) async {
    final keyword = request.uri.queryParameters['q'];
    if (keyword != null) queries.add(keyword);
    final rows = [
      if (requiredQuery == null || keyword == requiredQuery)
        for (final (i, name) in names.indexed) '<li><a href="/work/$i">$name</a></li>',
    ];
    return StreamRuleHttpResult.success(
      StreamRuleTransportResponse(
        statusCode: 200,
        finalUri: request.uri,
        bodyText: request.uri.path == '/search'
            ? '<root>${rows.join()}</root>'
            : '<root><div><a href="/episode">第1集</a></div></root>',
      ),
    );
  }
}

final class _Store extends Fake implements StreamWorkspaceStore {
  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async => [];

  @override
  Future<String?> readRuleSnapshot() async => StreamRuleBindingSnapshot(
    autoSelectSource: true,
    rules: [StreamRuleStoredRule(document: _rule.document, enabled: true, compiled: _rule)],
  ).toJsonString();
}

Widget _host(Widget child) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(const AppearancePreferences(reduceMotion: true)),
    child: Scaffold(body: child),
  ),
);

HttpBangumiSearchClient _client(List<Map<String, Object>> rows) => HttpBangumiSearchClient(
  baseUrl: 'https://example.invalid',
  client: MockClient((r) async {
    final Object payload = switch (r.url.path) {
      '/v0/search/subjects' => {'data': rows, 'total': rows.length},
      '/v0/episodes' => {
        'data': [
          {'id': 801, 'type': 0, 'sort': 1, 'name': '第一话'},
        ],
        'total': 1,
      },
      '/v0/subjects/8' => rows.first,
      '/v0/subjects/7/subjects' => [
        {'id': 8, 'type': 2, 'name': '青春甲', 'relation': '续集'},
      ],
      _ => [],
    };
    return http.Response.bytes(utf8.encode(jsonEncode(payload)), 200);
  }),
);

Future<void> _search(
  WidgetTester tester,
  String query,
  List<String> names, {
  List<Map<String, Object>>? data,
}) async {
  await tester.binding.setSurfaceSize(const Size(1400, 1700));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final client = _client(
    data ??
        [
          for (final (i, name) in names.indexed)
            {'id': i + 1, 'type': 2, 'name': 'Original $i', 'name_cn': name},
        ],
  );
  await tester.pumpWidget(
    _host(
      StreamDiscoveryView(
        initialSection: StreamDiscoverySection.search,
        onOpenSubject: (_) {},
        onManageSources: () {},
        onBack: () {},
        loadSearch: (r) async {
          final page = await client.searchAnimePage(query);
          return StreamDiscoveryPageResult(items: page.items, status: StreamDiscoveryPageStatus.complete);
        },
      ),
    ),
  );
  await tester.enterText(find.byKey(const ValueKey('stream-discovery-search-field')), query);
  await tester.tap(find.byKey(const ValueKey('stream-discovery-search-submit')));
  await tester.pumpAndSettle();
}

StreamSearchMatchResult _match(StreamEpisodeQuery work, List<String> titles) => matchStreamSearchResults(
  work: work,
  candidates: [for (final t in titles) StreamSearchCandidate(title: t)],
);

int? _chapter(StreamEpisodeQuery q, List<String> labels) => matchStreamChapterRoads(
  work: q,
  roads: [StreamChapterRoad(roadIndex: 0, roadNumber: 1, roadName: '线路', chapterNames: labels)],
).single.uniqueAllowedChapterIndex;

void main() {
  test('named sequel and numeric season agree without authorizing S1 or movies', () {
    final titles = [
      _sequel,
      'CLANNAD 第二季',
      '团子大家族 2',
      'CLANNAD AFTER STORY',
      '团子大家族 第一季',
      '团子大家族',
      '团子大家族 剧场版',
      'CLANNAD',
      '团子大家族Clannad',
    ];
    for (final work in [
      _work,
      const StreamEpisodeQuery(aliases: [_after]),
    ]) {
      expect(_match(work, titles).allowedIndexes, [0, 1, 2, 3]);
    }
    expect(_match(const StreamEpisodeQuery(aliases: ['CLANNAD']), [_after, _sequel]).allowedIndexes, isEmpty);
    expect(StreamSearchQueryPlanner.plan(title: _after), containsAll([_sequel, 'CLANNAD 第二季']));
    expect(
      _match(const StreamEpisodeQuery(aliases: [_after], seasonNumber: 1), [
        'CLANNAD 第一季',
        _after,
      ]).allowedIndexes,
      isEmpty,
    );
    expect(expandStreamWorkAliases(['甲 S2', '乙 S3', '丙'], seasonNumber: 2), ['甲 S2', '乙 S3', '丙']);
  });

  test('automatic directory probe opens the scoped first episode of the second season', () async {
    final fixture = _Fixture(['团子大家族Clannad', '团子大家族 剧场版', _sequel], requiredQuery: _sequel);
    final aliases = expandStreamWorkAliases([_after, '另一译名'], seasonNumber: 2);
    final input = StreamEpisodeProbeInput(
      rules: [_rule],
      work: StreamEpisodeQuery(aliases: aliases, seasonNumber: 2, primaryTitle: _after, episodeNumber: 1),
      episode: LogicalEpisodeKey('work', 'ep:1'),
      httpClient: fixture,
    );
    final source = StreamProbeSource(input, _rule);
    addTearDown(source.session.closeOwnedOnce);
    final result = await StreamEpisodeProbe(input, null).runProbe(source, StreamRequestCancellation());
    expect(result.match?.selectedItem.name, _sequel);
    expect(result.match?.chapterSelection.episodeIndex, 0);
    expect(fixture.queries, ['CLANNAD AFTER STORY', _sequel]);
    expect(aliases, contains('另一译名 第二季'));
  });

  test('implicit named season scopes the chapter only after a sequel match', () async {
    const work = StreamEpisodeQuery(aliases: [_after], episodeNumber: 1);
    for (final name in [_sequel, '团子大家族', '团子大家族 第一季']) {
      final input = StreamEpisodeProbeInput(
        rules: [_rule],
        work: work,
        episode: LogicalEpisodeKey('work', 'ep:1'),
        httpClient: _Fixture([name]),
      );
      final source = StreamProbeSource(input, _rule);
      addTearDown(source.session.closeOwnedOnce);
      final result = await StreamEpisodeProbe(input, null).runProbe(source, StreamRequestCancellation());
      expect(result.match?.selectedItem.name, name == _sequel ? name : null, reason: name);
    }
  });

  testWidgets('sheet ranks the sequel first and keeps the original source item index', (tester) async {
    WorkSourceProbePlaySelection? played;
    await tester.pumpWidget(
      _host(
        WorkSourceProbeSheet(
          workTitle: _after,
          keywords: const [_after, '独立别名 第二季'],
          rules: [_rule],
          target: _work,
          onPlayItem: (s) => played = s,
          probePool: StreamSourceProbePool(httpClient: _Fixture(['团子大家族 剧场版', _sequel, '独立别名 第二季'])),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('仅无关结果'), findsNothing);
    expect(find.text('团子大家族 剧场版'), findsNothing);
    expect(find.text(_sequel), findsOneWidget);
    expect(find.text('独立别名 第二季'), findsOneWidget);
    expect(tester.getTopLeft(find.text(_sequel)).dy, lessThan(tester.getTopLeft(find.text('独立别名 第二季')).dy));
    await tester.tap(find.text(_sequel));
    await tester.pumpAndSettle();
    expect(played?.workIndex, 1);
  });

  test('movie search strips markers anywhere, retaining the subtitle and work kind', () {
    final plan = StreamSearchQueryPlanner.plan(title: _film);
    expect(plan.take(3), [_film, '链锯人 蕾塞篇', '电锯人 蕾塞篇']);
    for (final title in ['星海 劇場版：远航', '电影版 星海 远航', '星海 远航 The Movie', '星海 Movie 远航']) {
      expect(StreamSearchQueryPlanner.plan(title: title), contains('星海 远航'), reason: title);
    }
    const movie = StreamEpisodeQuery(aliases: [_film], kind: StreamEpisodeKind.movie, singleFeature: true);
    expect(
      _match(movie, [
        '链锯人 剧场版：蕾塞篇',
        '电锯人 蕾塞篇',
        '电锯人 蕾塞篇 电影版',
        '链锯人',
        '电锯人 第二季',
        '电锯人 蕾塞篇 TV版',
        '电锯人 蕾塞篇 全12集',
        '电锯人 蕾塞篇 预告',
      ]).allowedIndexes,
      [0, 1, 2],
    );
    expect(_match(const StreamEpisodeQuery(aliases: ['链锯人']), [_film]).allowedIndexes, isEmpty);
    expect(
      _match(const StreamEpisodeQuery(aliases: [_film], kind: StreamEpisodeKind.movie), [
        '电锯人 蕾塞篇',
        '链锯人 剧场版：蕾塞篇',
      ]).allowedIndexes,
      [0, 1],
    );
  });

  Future<StreamEpisodeQuery> playFirst(WidgetTester tester, Map<String, Object> subject) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final client = _client([
      {'id': 8, 'type': 2, ...subject},
    ]);
    final intents = <StreamPlayIntent>[];
    await tester.pumpWidget(
      _host(
        StreamWorkspace(
          onClose: () {},
          workspaceStore: _Store(),
          storeFactory: () => BangumiDiscoveryStore(client: client),
          sourceProbePool: StreamSourceProbePool(httpClient: _Fixture([subject['name']! as String])),
          onPlayIntent: (intent) async {
            intents.add(intent);
          },
        ),
      ),
    );
    for (final key in ['stream-discovery-subject-currentSeason-8', 'work-detail-chapter-bangumi:8:ep:801']) {
      await tester.pumpAndSettle();
      final item = find.byKey(ValueKey(key));
      await tester.ensureVisible(item);
      await tester.tap(item);
    }
    await tester.pumpAndSettle();
    return intents.single.chapters.single.query;
  }

  testWidgets('workspace supplies the named season and expands independent Bangumi aliases', (tester) async {
    final q = await playFirst(tester, {
      'name': _after,
      'eps': 24,
      'aliases': ['独立译名'],
    });
    expect(q.seasonNumber, 2);
    expect(q.aliases, containsAll([_sequel, 'CLANNAD 第二季', '独立译名', '独立译名 第二季']));
    expect(q.singleFeature, isFalse);
    expect(_match(q, ['团子大家族', _sequel]).allowedIndexes, [1]);
  });

  testWidgets('tag-only movie travels from Bangumi detail through workspace into playback', (tester) async {
    final q = await playFirst(tester, {
      'name': _friend,
      'eps': 1,
      'date': '2026-10-16',
      'tags': [
        {'name': '剧场版', 'count': 12},
      ],
    });
    expect(q.singleFeature, isTrue);
    expect(q.kind, StreamEpisodeKind.movie);
    for (final name in ['正片', 'HD中字', 'BD1080P']) {
      expect(_chapter(q, [name]), 0, reason: name);
    }
  });

  testWidgets('a partial TV catalogue with an incidental movie tag stays episodic', (tester) async {
    final q = await playFirst(tester, {
      'name': _friend,
      'eps': 12,
      'tags': ['剧场版'],
    });
    expect(q.kind, StreamEpisodeKind.episode);
    expect(q.singleFeature, isFalse);
    expect(_chapter(q, ['HD中字']), isNull);
  });

  test('movie metadata tags and platform cannot convert multi-episode TV', () {
    for (final marker in ['剧场版', '劇場版', '电影', '映画', 'Movie']) {
      for (final n in [1, 12]) {
        final detail = BangumiSubjectDetail(
          subjectId: 8,
          name: _friend,
          eps: n,
          tags: [BangumiSubjectTag(name: marker, count: 1)],
        );
        expect(detail.isMovie, n == 1, reason: '$marker $n');
      }
    }
    expect(BangumiSubjectDetail(subjectId: 8, eps: 1, platform: '剧场版').isMovie, isTrue);
    expect(BangumiSubjectDetail(subjectId: 8, eps: 1, name: _film).isMovie, isTrue);
    expect(BangumiSubjectDetail(subjectId: 8, eps: 12, name: _film).isMovie, isFalse);
  });

  test('an unnumbered movie detail probe can use the same directory and episode as playback', () {
    const preheat = StreamEpisodeQuery(
      aliases: [_friend],
      kind: StreamEpisodeKind.movie,
      episodeTitle: '第一话',
    );
    expect(preheat.singleFeature, isTrue);
    expect(_match(preheat, [_friend, '$_friend TV版', '$_friend 全12集']).allowedIndexes, [0]);
    expect(_chapter(preheat, ['01']), 0);
    expect(_chapter(preheat, ['01', '02']), isNull);
    expect(
      _match(const StreamEpisodeQuery(aliases: [_friend], episodeNumber: 1), ['剧场版 $_friend']).allowedIndexes,
      isEmpty,
    );
  });

  test('search tags survive duplicate IDs and season links without becoming aliases', () async {
    final client = _client([
      {'id': 7, 'name': '青春序章'},
      {
        'id': 8,
        'name': '青春甲',
        'tags': [
          {'name': '青春系列'},
        ],
      },
      {
        'id': 8,
        'name': '青春甲',
        'aliases': ['别名甲'],
        'meta_tags': ['青春甲系列'],
      },
    ]);
    final item = (await client.searchAnimePage('青春')).items.last;
    expect(item.aliases, ['别名甲']);
    expect(item.seriesTags, {'青春系列', '青春甲系列'});
  });

  test('feature roads admit quality, first episode or unnumbered singleton but reject extras and TV', () {
    for (final q in const [
      StreamEpisodeQuery(aliases: [_friend], kind: StreamEpisodeKind.movie, singleFeature: true),
      StreamEpisodeQuery(aliases: [_friend], episodeNumber: 1, singleFeature: true),
    ]) {
      for (final label in [
        '正片',
        '全集',
        'HD',
        'HD中字',
        'BD',
        'BD1080P',
        '1080P',
        '剧场版',
        '蓝光',
        'TC',
        '抢先版',
        '第1集',
        '01',
        '在线播放',
      ]) {
        expect(_chapter(q, [label]), 0, reason: '$label ${q.kind}');
      }
      for (final labels in [
        ['预告片'],
        ['PV 正片'],
        ['NCOP'],
        ['访谈'],
        ['SP01'],
        ['第2集'],
        ['第1-12集'],
        ['01', '02'],
        ['HD', 'BD'],
      ]) {
        expect(_chapter(q, labels), isNull, reason: '$labels ${q.kind}');
      }
    }
  });

  testWidgets('shared CJK prefix creates a single gateway for three different titles', (tester) async {
    await _search(tester, '青春猪头', ['$_youth兔女郎学姐', '$_youth怀梦美少女', _friend]);
    expect(find.textContaining('系列入口'), findsOneWidget);
    expect(find.text('系列入口 · $_youth'), findsOneWidget);
    expect(find.text('独立作品'), findsNothing);
  });

  testWidgets('missing series tag joins a single unambiguous tagged prefix', (tester) async {
    await _search(
      tester,
      '青春猪头',
      [],
      data: [
        {
          'id': 1,
          'name': '$_youth兔女郎学姐',
          'tags': ['青春猪头少年系列'],
        },
        {
          'id': 2,
          'name': '$_youth怀梦美少女',
          'tags': ['青春猪头少年系列'],
        },
        {'id': 3, 'name': _friend},
      ],
    );
    expect(find.text('系列入口 · 青春猪头少年系列'), findsOneWidget);
    expect(find.text('独立作品'), findsNothing);
  });

  testWidgets('explicit shared series tags beat prefixes and never become aliases', (tester) async {
    await _search(
      tester,
      '青春',
      [],
      data: [
        {
          'id': 1,
          'name': '青春甲',
          'tags': [
            {'name': '青春猪头少年系列'},
          ],
        },
        {
          'id': 2,
          'name': '青春乙',
          'meta_tags': ['青春猪头少年系列'],
        },
        {
          'id': 3,
          'name': '青春丙',
          'metaTags': ['青春猪头少年系列'],
        },
        {
          'id': 4,
          'name': '青春独立作品',
          'tags': ['系列'],
        },
      ],
    );
    expect(find.text('系列入口 · 青春猪头少年系列'), findsOneWidget);
    expect(find.textContaining('系列入口'), findsOneWidget);
    expect(find.text('独立作品'), findsOneWidget);
  });

  testWidgets('Monogatari gateway excludes unrelated suffix matches and singletons', (tester) async {
    final titles = ['化物语', '伪物语', '猫物语（黑）', '花物语', '物语系列 第二季', '物语系列 外传季&怪物季', '五星物语', '安徒生物语', '奇蛋物语'];
    await _search(tester, '物语', titles);
    expect(find.textContaining('系列入口'), findsOneWidget);
    expect(find.text('系列入口 · 物语系列'), findsOneWidget);
    final divider = tester.getTopLeft(find.text('独立作品')).dy;
    for (final i in Iterable<int>.generate(titles.length)) {
      final card = find.byKey(ValueKey('stream-discovery-subject-search-${i + 1}'));
      expect(tester.getTopLeft(card).dy < divider, i < 6, reason: titles[i]);
    }
  });
}
