import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

void main() {
  const movie = '剧场版 OVERLORD 圣王国篇';
  const series = '来自深渊';
  const sequel = '$series 烈日的黄金乡';
  final queries = <String>[];
  final comments = <int>[];
  final catalog = <int, String>{};
  final aliases = <int, List<String>>{};
  final matches = <Map<String, Object>>[];
  final episodes = <int, List<int>>{};
  late DanmuApiSidecarClient client;
  setUp(() {
    queries.clear();
    comments.clear();
    catalog.clear();
    aliases.clear();
    matches.clear();
    episodes.clear();
    client = DanmuApiSidecarClient(
      baseEndpoint: 'https://catalog.invalid',
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final id = int.tryParse(request.url.pathSegments.last);
        http.Response reply(Object body) =>
            http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
        if (path.endsWith('/match')) {
          return reply({'isMatched': true, 'matches': matches});
        }
        if (path.endsWith('/search/anime')) {
          queries.add(request.url.queryParameters['keyword']!);
          return reply({
            'animes': [
              for (final entry in catalog.entries)
                {
                  'animeId': entry.key,
                  'animeTitle': entry.value,
                  'aliases': aliases[entry.key],
                  'episodeCount': episodes[entry.key]!.length,
                },
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          return reply({
            'bangumi': {
              'episodes': [
                for (final n in episodes[id]!)
                  {'episodeId': id! * 100 + n, 'episodeNumber': '$n'},
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          comments.add(id!);
          return reply({
            'comments': [
              {'p': '1,1,16777215', 'm': 'ok'},
            ],
          });
        }
        return reply({});
      }),
    );
    addTearDown(client.dispose);
  });

  test(
    'theatrical query retains the Latin name and rejects other films',
    () async {
      expect(DanmuSearchTerms.preferredTitle('剧场版 圣王国篇', '$movie.mkv'), movie);
      catalog.addAll({1: '剧场版 圣王国篇【电影】', 2: '$movie【电影】'});
      episodes.addAll({
        1: [1],
        2: [1],
      });
      await client.matchAndFetch(
        sourceId: 'qa',
        fileName: '$movie.mkv',
        fallbackTitle: movie,
      );
      expect(queries.first, movie);
      expect(comments, [201]);
    },
  );

  test('only verified film releases survive competing filename hits', () async {
    const title = '劇場版：星・之声';
    matches.addAll([
      {'episodeId': 7, 'animeTitle': '星之声(2002)【TV动画】', 'episodeTitle': '第1话'},
      {'episodeId': 8, 'animeTitle': '星之声(2025)【电影】'},
    ]);
    Future<int?> load() async => (await client.matchAndFetch(
      sourceId: 'qa', fileName: '$title (2002).mkv', fallbackTitle: title,
    ))?.episodeId;
    expect(await load(), isNull);
    catalog.addAll({1: '星之声(2025)【电影】', 2: '星剧场版之声(2002)【劇場版】',
      3: '$title(2002)【TV动画】'});
    for (final id in catalog.keys) {
      episodes[id] = [1];
    }
    matches.last['animeTitle'] = '星之声(2002)【电影】';
    expect(await load(), 201);
    expect(comments, [201]);
    catalog.clear();
    expect(await load(), 8);
  });

  test('romanized film filename alone matches a full film alias', () async {
    const roman = 'Gekijouban Overlord Sei Oukoku Hen';
    catalog[1] = '$movie(2024)【电影】';
    aliases[1] = [roman];
    episodes[1] = [1];
    final hit = await client.matchAndFetch(sourceId: 'qa', fileName: '$roman.mkv');
    expect(hit?.episodeId, 101);
  });

  test('an unnumbered /match cannot stand in for a requested episode', () async {
    matches.add({'episodeId': 9, 'animeTitle': 'Show', 'episodeTitle': '未知'});
    await client.matchAndFetch(sourceId: 'qa', fileName: 'Show [13].mkv',
        fallbackTitle: 'Show', fallbackEpisodeNumber: 13);
    expect(comments, isEmpty);
  });

  test('short and Latin-prefixed series roots retain the full franchise', () {
    expect(DanmuSearchTerms.subtitleRoot('银魂 银之魂篇'), '银魂');
    expect(DanmuSearchTerms.subtitleRoot('Re:从零开始的异世界生活 丧失篇'), 'Re:从零开始的异世界生活');
    expect(DanmuSearchTerms.subtitleRoot('Re:从零开始的异世界生活'), isNull);
  });

  test('short Part 3 cannot use a single cour as its entire offset', () async {
    catalog.addAll({1: '石纪元 第四季', 2: '石纪元 第四季 Part 3'});
    episodes[1] = List.generate(12, (i) => i + 1);
    episodes[2] = List.generate(11, (i) => i + 1);
    await client.matchAndFetch(sourceId: 'qa', fileName: 'Show [13].mkv',
        fallbackTitle: '石纪元 科学与未来',
        extraTitles: ['石纪元 科学与未来', '石纪元 第四季 第3部分'],
        fallbackEpisodeNumber: 13);
    expect(comments, isEmpty);
  });

  test('distinct parts add once per season before converting absolute numbers', () async {
    catalog.addAll({1: 'Show S1 Part 1', 2: 'Show S1 Part 2',
      3: 'Show S2', 4: 'Show S1 Part 1'});
    for (final id in catalog.keys) {
      episodes[id] = List.generate(12, (i) => i + 1);
    }
    for (final n in [13, 25]) {
      await client.matchAndFetch(sourceId: 'qa', fileName: 'Show [$n].mkv',
          fallbackTitle: 'Show', fallbackEpisodeNumber: n);
    }
    expect(comments, [201, 301]);
  });

  test('split offsets require every preceding part to be present and unambiguous', () async {
    catalog.addAll({1: '银魂 第四季 Part 1', 3: '银魂 第四季 Part 3'});
    episodes[1] = List.generate(10, (i) => i + 1);
    episodes[3] = [1, 2];
    Future<int?> load() async => (await client.matchAndFetch(
      sourceId: 'qa', fileName: 'Show [20].mkv',
      fallbackTitle: '银魂 银之魂篇',
      extraTitles: ['银魂 银之魂篇', '银魂 第四季 第3部分'],
      fallbackEpisodeNumber: 20,
    ))?.episodeId;
    expect(await load(), isNull);
    catalog[2] = '银魂 第四季 Part 2';
    episodes[2] = List.generate(9, (i) => i + 1);
    expect(await load(), 301);
    catalog[4] = '银魂 第四季 Part 2';
    episodes[4] = List.generate(8, (i) => i + 1);
    expect(await load(), isNull);
  });

  test('a missing first part cannot make a later local E01 absolute', () async {
    catalog[1] = 'Show S1 Part 2';
    episodes[1] = [1, 2];
    await client.matchAndFetch(sourceId: 'qa', fileName: 'Show [01].mkv',
        fallbackTitle: 'Show', fallbackEpisodeNumber: 1);
    expect(comments, isEmpty);
  });

  for (final fromFile in [true, false]) {
    test(
      'exact subtitled S02E12 from ${fromFile ? 'file' : 'metadata'} keeps both feeds',
      () async {
        catalog.addAll({
          1: '$series 第一季',
          2: '$sequel(2022)【TV动画】from a',
          3: '$sequel(2022)【TV动画】from b',
          4: '$sequel 第三季',
          5: '$series 剧场版总集篇',
        });
        for (final id in catalog.keys) {
          episodes[id] = [12];
        }
        await client.matchAndFetch(
          sourceId: 'qa',
          fileName: '${fromFile ? sequel : series} S02E12.mkv',
          fallbackTitle: series,
          fallbackEpisodeNumber: 12,
          extraTitles: [series, if (!fromFile) sequel],
        );
        expect(queries, contains(sequel));
        expect(comments, unorderedEquals([212, 312]));
      },
    );
  }

  test(
    'generic series title alone cannot identify a subtitled sequel',
    () async {
      catalog.addAll({
        1: series,
        2: '$sequel【TV动画】from a',
        3: '$sequel【TV动画】from b',
      });
      episodes.addAll({
        1: [12],
        2: [12],
        3: [12],
      });
      await client.matchAndFetch(
        sourceId: 'qa',
        fileName: '$series S02E12.mkv',
        fallbackTitle: series,
        fallbackEpisodeNumber: 12,
      );
      expect(comments, isEmpty);
    },
  );

  for (final suffix in ['S04E25', '[25]']) {
    test(
      '$suffix never becomes E01 when intervening seasons are missing',
      () async {
        catalog.addAll({
          1: 'Dr.Stone Science Future 第一季',
          2: 'Dr.Stone Science Future 第四季',
        });
        episodes.addAll({
          1: List.generate(24, (i) => i + 1),
          2: [1],
        });
        await client.matchAndFetch(
          sourceId: 'qa',
          fileName: 'Dr.Stone Science Future $suffix.mkv',
          fallbackTitle: 'Dr.Stone Science Future',
          fallbackEpisodeNumber: 25,
        );
        expect(comments, isEmpty);
      },
    );
  }
}
