import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

void main() {
  const title = '至高之力';
  const show = '至高之力(2026)【动漫】from ';
  const sibling = '至高之力（2026）【TV动画】from dandan';
  final probes = <int>[];
  final catalogues = <int>[];
  final searches = <String>[];
  setUp(() {
    probes.clear();
    catalogues.clear();
    searches.clear();
  });

  Future<DanmuMatchFetchResult?> load(
    List<String> shows, {
    String name = title,
    int? year,
    int? season,
    List<String> aliases = const [],
    List<String> extra = const [],
    String original = '',
    String? keyword,
    String? partialKeyword,
    bool partial = false,
    bool custom = false,
    bool movie = false,
    int episode = 1,
    int? priorId,
    Map<int, int> durations = const {},
    Map<int, int> counts = const {},
    Map<int, String> labels = const {},
    Map<int, String> sources = const {},
    Map<int, List<String>> otherNames = const {},
    DanmuMatchRun? run,
  }) async {
    http.Response json(Object body) =>
        http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://localhost',
      launcherPath: 'managed',
      parentEnvironmentOverride: {if (custom) 'SOURCE_ORDER': 'bahamut,dandan'},
      httpClient: MockClient((r) async {
        final path = r.url.path;
        if (path.endsWith('/search/anime')) {
          final kw = r.url.queryParameters['keyword']!;
          searches.add(kw);
          return json({
            if (partial || kw == partialKeyword) 'timedOutSources': ['youku'],
            'animes': [
              if (keyword != null && kw != keyword)
                {'animeId': 99, 'animeTitle': '无关剧场版【电影】'}
              else
                for (final (i, raw) in shows.indexed)
                  {
                    'animeId': i + 1,
                    'animeTitle': raw,
                    'episodeCount': movie ? 1 : 12,
                    'source': sources[i + 1] ?? '',
                    'aliases': otherNames[i + 1] ?? [],
                  },
            ],
          });
        }
        final id = int.tryParse(r.url.pathSegments.last);
        if (id == null) return json({});
        if (path.contains('/bangumi/')) {
          catalogues.add(id);
          return json({
            'bangumi': {
              'episodes': [
                if (id == priorId)
                  for (var i = 1; i <= 12; i++)
                    {
                      'episodeId': 100 + i,
                      'episodeNumber': i,
                      'episodeTitle': '第$i话',
                    }
                else
                  {
                    'episodeId': id,
                    'episodeTitle': labels[id] ?? '第1集',
                    'episodeNumber': '1',
                    'durationMs': ?durations[id],
                  },
              ],
            },
          });
        }
        probes.add(id);
        return json({
          'comments': [
            for (var i = 0; i < (counts[id] ?? 360); i++)
              {'p': '${i * 4},1,16777215', 'm': 'line-$i'},
          ],
        });
      }),
    );
    addTearDown(client.dispose);
    return client.matchAndFetch(
      execution: run,
      sourceId: 'danmu_api',
      fileName: name,
      fallbackTitle: name,
      extraTitles: extra,
      fallbackEpisodeNumber: movie ? null : episode,
      videoDurationSeconds: 1440,
      context: DanmuSearchContext(
        [name, ...aliases],
        year: year,
        season: season,
        originalTitle: original,
      ),
    );
  }

  test(
    'four feeds corroborate one episode, Dandan wins before the cutoff',
    () async {
      final result = await load(
        ['${show}bahamut', '${show}bilibili', '${show}renren', sibling],
        labels: {1: '【bahamut】 第1集', 4: '【dandan】 第1话 出发'},
      );
      expect(probes, [4]);
      expect(result?.trusted, isTrue);
      expect(result, isA<VerifiedSeriesMatch>());
    },
  );

  test(
    'a partial aggregate needs independent same-year episode evidence',
    () async {
      final run = DanmuMatchRun();
      final hit = await load(
        ['${show}bahamut', sibling],
        partial: true,
        run: run,
      );
      expect(run.incompleteSearch, isTrue);
      expect(hit?.trusted, isTrue);
      expect((await load([sibling], partial: true))?.trusted, isFalse);
      expect(
        (await load([
          '至高之力 from bahamut',
          '至高之力 from dandan',
        ], partial: true))?.trusted,
        isFalse,
      );
    },
  );

  test('canonical source field and missing year still allow ranking', () async {
    final hit = await load(
      ['${show}bahamut', '至高之力【TV动画】'],
      sources: {2: 'DandanPlay'},
      year: 2026,
    );
    expect(hit?.episodeId, 2);
    expect(hit?.trusted, isTrue);
    expect(
      (await load(['${show}bahamut', sibling], custom: true))?.episodeId,
      1,
    );
  });

  test(
    'duration bonus cannot bury Dandan past six same-release probes',
    () async {
      final hit = await load(
        [
          for (final feed in [
            'renren',
            'youku',
            'iqiyi',
            'imgo',
            'tencent',
            'bahamut',
          ])
            '$show$feed',
          sibling,
        ],
        durations: {for (var i = 1; i <= 6; i++) i: 1440000},
      );
      expect(probes, [7]);
      expect(hit?.trusted, isTrue);
    },
  );

  test(
    'an earlier partial miss does not taint a complete alias response',
    () async {
      const alias = ' supreme power ';
      final result = await load(
        ['Supreme Power(2026)【TV动画】from dandan'],
        extra: [alias],
        keyword: alias.trim(),
        partialKeyword: title,
      );
      expect(result?.trusted, isTrue);
      expect(searches, [title, alias.trim()]);
    },
  );

  test(
    'the 12-catalogue cap does not bury the preferred feed or a remake',
    () async {
      final flood = [for (var i = 0; i < 12; i++) '${show}feed$i'];
      final result = await load([...flood, sibling]);
      expect(catalogues.length, lessThanOrEqualTo(12));
      expect(result?.episodeId, 13);
      expect(
        await load([...flood, sibling, '至高之力(2006)【TV动画】from earlier']),
        isNull,
      );
    },
  );

  test(
    'verified split offsets remain siblings when the provider calls E13 E01',
    () async {
      const name = '星之旅程 最终季 Part.2';
      final result = await load(
        [
          '$name(2026)【动漫】from bahamut',
          '星之旅程 最終季 第2部分(2026)【TV动画】from dandan',
          '星之旅程 最终季 Part.1(2025)【TV动画】from dandan',
        ],
        name: name,
        episode: 13,
        priorId: 3,
        labels: {1: '【bahamut】 第1集', 2: '【dandan】 第1话'},
      );
      expect(result?.episodeId, 2);
      expect(result?.trusted, isTrue);
      expect((result as VerifiedSeriesMatch).offset, -12);
    },
  );

  test(
    'sparse Dandan yields to dense Bilibili despite small duration advantage',
    () async {
      final hit = await load(
        ['${show}renren', sibling, '${show}bilibili'],
        counts: {2: 5},
        durations: {2: 1440000},
      );
      expect(probes, [2, 3]);
      expect(hit?.episodeId, 3);
      expect(hit?.trusted, isTrue);
    },
  );

  test('sparse runner-up with equivalent formatting is reused once', () async {
    final hit = await load(
      ['${show}bilibili', sibling],
      counts: {1: 12, 2: 13},
      durations: {2: 1440000},
      labels: {2: '【dandan】 第1话'},
    );
    expect(probes, [2, 1]);
    expect((await hit!.fetchSupplement!())?.episodeId, 1);
    expect(await hit.fetchSupplement!(), isNull);
    expect(probes, [2, 1]);
  });

  test(
    'a provider cannot corroborate itself, nor hide conflicting subtitles',
    () async {
      expect((await load([sibling, sibling]))?.trusted, isFalse);
      expect(
        (await load(
          ['${show}bahamut', sibling],
          labels: {1: '第1集 相遇', 2: '第1话 决战'},
        ))?.trusted,
        isFalse,
      );
      expect(
        (await load(
          ['${show}bahamut', '${show}bilibili', sibling],
          labels: {1: '第1集 相遇', 2: '第1话 决战'},
        ))?.trusted,
        isFalse,
      );
    },
  );

  test('alias collision, WEB and different cuts are not consensus', () async {
    for (final other in [
      '另一作品(2026)【TV动画】from dandan',
      '至高之力(2026)【WEB】from dandan',
      '至高之力（导演剪辑版）(2026)【动漫】from dandan',
    ]) {
      final hit = await load(
        ['${show}bahamut', other],
        otherNames: {
          2: [title],
        },
      );
      expect(hit?.trusted, isNot(true), reason: other);
    }
  });

  test('dub is a fallback and cannot displace the original', () async {
    for (final tag in ['国语版', '中配', '國語']) {
      final hit = await load([
        '至高之力($tag)(2026)【动漫】from dandan',
        '${show}bahamut',
      ]);
      expect(hit?.episodeId, 2);
      expect(hit?.trusted, isTrue);
    }
    expect((await load(['至高之力 国语版(2026)【动漫】from dandan']))?.episodeId, 1);
  });

  test(
    'TV year drift is bounded, exact beats adjacent, ties stay blocked',
    () async {
      for (final year in [2025, 2027]) {
        expect((await load([sibling], year: year, season: 1))?.trusted, isTrue);
      }
      const earlier = '至高之力(2025)【动漫】from bahamut';
      expect((await load([sibling, earlier], year: 2025))?.episodeId, 2);
      expect(await load([sibling, earlier]), isNull);
      expect(await load([sibling, '至高之力(2024)【动漫】from a'], year: 2025), isNull);
      expect(await load([sibling], year: 2006), isNull);
    },
  );

  test('films retain exact year and independent feature evidence', () async {
    const name = '剧场版 至高之力';
    final shows = ['$name(2026)【电影】from bahamut', '至高之力(2026)【剧场版】from dandan'];
    expect(
      (await load(shows, name: name, movie: true, year: 2026))?.trusted,
      isTrue,
    );
    expect(await load(shows, name: name, movie: true, year: 2025), isNull);
  });

  test(
    'cleaned query and normalized complete title survive decorative symbols',
    () async {
      const name = '「魔法」～☆★♪♥・：〜『少女』';
      final hit = await load(
        ['魔法少女 TV版 无修 BD(2026)【动漫】from dandan'],
        name: name,
        keyword: '魔法 少女',
      );
      expect(hit?.trusted, isTrue);
    },
  );

  test('traditional fallback and equivalent provider titles agree', () async {
    const name = '龙与猫';
    const traditional = '龍與貓';
    final hit = await load(
      ['$name(2026)【动漫】from bahamut', '$traditional（2026）【TV動畫】from dandan'],
      name: name,
      keyword: traditional,
    );
    expect(hit?.episodeId, 2);
    expect(hit?.trusted, isTrue);
  });

  test(
    'a season-free query still verifies the complete season and work',
    () async {
      final hit = await load(
        ['星之旅程(2024)【动漫】from bahamut', '星之旅程Ⅱ(2026)【TV动画】from dandan'],
        name: '星之旅程 第二季',
        keyword: '星之旅程',
      );
      expect(hit?.episodeId, 2);
      expect(hit?.trusted, isTrue);
    },
  );

  test(
    'only catalogue metadata is removed from the discovery keyword',
    () async {
      final hit = await load([sibling], name: '至高之力（2026）【动漫】', keyword: title);
      expect(hit?.trusted, isTrue);
      expect(
        await load(['至高之力(2006)【动漫】from dandan'], name: '至高之力（2026）【动漫】'),
        isNull,
      );
    },
  );

  test('same-name live action and contradictory episode detail cannot authorize a TV bind', () async {
    expect(await load(['至高之力(2026)【电视剧】from tencent']), isNull);
    expect(await load([sibling], labels: {1: '【dandan】 第2集'}), isNull);
  });

  test('subtitle root discovers the full edition, never authorizes the franchise alone', () async {
    for (final sep in ['：', ' - ', '—']) {
      final hit = await load(
        ['星之旅程(2026)【动漫】from bahamut', '星之旅程 黎明(2026)【TV动画】from dandan'],
        name: '星之旅程$sep黎明',
        keyword: '星之旅程',
      );
      expect(hit?.episodeId, 2);
      expect(hit?.trusted, isTrue);
    }
    expect(
      await load(
        ['星之旅程(2026)【动漫】from bahamut'],
        name: '星之旅程：黎明',
        keyword: '星之旅程',
      ),
      isNull,
    );
  });

  test(
    'Part variants leave room for original and alias after junk hits',
    () async {
      const original = '魔法使い Part.2';
      const alias = '术士之路 Part.2';
      for (final keyword in [original, alias]) {
        searches.clear();
        final hit = await load(
          ['$keyword(2026)【TV动画】from dandan'],
          name: '魔法师 Part.2',
          aliases: [alias],
          original: original,
          keyword: keyword,
        );
        expect(searches, contains(keyword));
        expect(searches.length, lessThanOrEqualTo(6));
        expect(hit?.trusted, isTrue);
      }
    },
  );

  for (final (name, other, season) in [
    ('星之旅程 第二季', '星之旅程2', 2),
    ('星之旅程2', '星之旅程 Season 2', 2),
    ('星之旅程 S2', '星之旅程Ⅱ', 2),
    ('星之旅程Ⅲ', '星之旅程 第3季', 3),
    ('星之旅程 第四季', '星之旅程Ⅳ', 4),
    ('星之旅程 最终季 Part.2', '星之旅程 最終季 第2部分', null),
    ('星之旅程 Part.2', '星之旅程 第2部分', null),
    ('星之旅程 完结篇 后篇', '星之旅程 完結篇 後篇', null),
  ]) {
    test('$name matches $other at high confidence', () async {
      final hit = await load(['$other(2026)【动漫】from dandan'], name: name);
      expect(hit?.trusted, isTrue);
      if (season != null) expect(DanmuSearchTerms.seasonOf(other), season);
    });
  }

  test(
    'aliases cannot erase sequel, part, edition or non-TV conflicts',
    () async {
      for (final (name, other) in [
        ('星之旅程 第二季', '星之旅程3'),
        ('星之旅程 第2季', '星之旅程 S3'),
        ('星之旅程 Part.2', '星之旅程 Part 1'),
        ('星之旅程 最终季', '星之旅程'),
        ('星之旅程 完结篇 后篇', '星之旅程 完结篇 前篇'),
        ('星之旅程', '星之旅程 [Re]'),
        ('星之旅程', '星之旅程 OVA'),
        ('星之旅程', '剧场版 星之旅程'),
      ]) {
        expect(
          await load(
            ['$other(2026)【动漫】from dandan'],
            name: name,
            otherNames: {
              1: [name],
            },
          ),
          isNull,
          reason: '$name vs $other',
        );
      }
    },
  );
}
