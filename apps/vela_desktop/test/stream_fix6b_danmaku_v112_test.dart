import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_terms.dart';

// live_danmu_evidence.json, animes and sampleEpisodes.first3 verbatim.
// Neither episodeNumber nor the rest of each list was captured.
const _shows = <int, Map<String, Object>>{
  51779: {
    'animeId': 51779,
    'animeTitle': '至高之力(2026)【动漫】from bahamut',
    'type': '动漫',
    'typeDescription': '动漫',
    'episodeCount': 12,
  },
  20240: {
    'animeId': 20240,
    'animeTitle': '弹珠汽水瓶里的千岁同学 第2部分(2026)【TV动画】from dandan',
    'type': 'tvseries',
    'typeDescription': 'TV动画',
    'episodeCount': 14,
  },
  18811: {
    'animeId': 18811,
    'animeTitle': '弹珠汽水瓶里的千岁同学(2025)【TV动画】from dandan',
    'type': 'tvseries',
    'typeDescription': 'TV动画',
    'episodeCount': 19,
  },
  4767425: {
    'animeId': 4767425,
    'animeTitle': '弹珠汽水瓶里的千岁同学(2025)【动漫】from bilibili',
    'type': '动漫',
    'typeDescription': '动漫',
    'episodeCount': 13,
  },
  45591: {
    'animeId': 45591,
    'animeTitle': '弹珠汽水瓶里的千岁同学(2025)【动漫】from bahamut',
    'type': '动漫',
    'typeDescription': '动漫',
    'episodeCount': 24,
  },
  276744: {
    'animeId': 276744,
    'animeTitle': '弹珠汽水瓶里的千岁同学(2025)【动漫】from 360',
    'type': '动漫',
    'typeDescription': '动漫',
    'episodeCount': 13,
  },
};
const _episodes = <int, List<Map<String, Object>>>{
  51779: [
    {'episodeId': 10002, 'episodeTitle': '【bahamut】 第1集'},
    {'episodeId': 10003, 'episodeTitle': '【bahamut】 第2集'},
    {'episodeId': 10004, 'episodeTitle': '【bahamut】 第3集'},
  ],
  20240: [
    {'episodeId': 10014, 'episodeTitle': '【dandan】 第1话 君と先輩の駆け落ち'},
    {
      'episodeId': 10015,
      'episodeTitle': '【dandan】 第2话 A Distant Indigo Night, Remembered',
    },
    {'episodeId': 10016, 'episodeTitle': '【dandan】 第3话 Tomorrow`s Wind'},
  ],
  18811: [
    {'episodeId': 10078, 'episodeTitle': '【dandan】 第1话 春天 仰望朦胧的月亮'},
    {'episodeId': 10079, 'episodeTitle': '【dandan】 第2话 让我们开始互相了解吧'},
    {'episodeId': 10080, 'episodeTitle': '【dandan】 第3话 孤独的英雄'},
  ],
  4767425: [
    {'episodeId': 10041, 'episodeTitle': '【bilibili1】 第1话 春夜 仰望朦胧月'},
    {'episodeId': 10042, 'episodeTitle': '【bilibili1】 第2话 开始相互理解吧'},
    {'episodeId': 10043, 'episodeTitle': '【bilibili1】 第3话 孤零零的英雄'},
  ],
  45591: [
    {'episodeId': 10054, 'episodeTitle': '【bahamut】 第1集'},
    {'episodeId': 10055, 'episodeTitle': '【bahamut】 第2集'},
    {'episodeId': 10056, 'episodeTitle': '【bahamut】 第3集'},
  ],
  276744: [
    {'episodeId': 10028, 'episodeTitle': '【bilibili1】 第1集'},
    {'episodeId': 10029, 'episodeTitle': '【bilibili1】 第2集'},
    {'episodeId': 10030, 'episodeTitle': '【bilibili1】 第3集'},
  ],
};

const _chitose = '弹珠汽水瓶里的千岁同学';
const _part = '$_chitose 第2部分';
const _power = '至高之力';
const _original = '仮の原題'; // Synthetic alias. No Japanese response was captured.
const _four = [20240, 18811, 4767425, 45591];

void main() {
  late List<String> searches;
  late List<int> comments;
  late DanmuMatchRun run;
  setUp(() {
    searches = [];
    comments = [];
    run = DanmuMatchRun();
  });

  Future<DanmuMatchFetchResult?> load(
    String title,
    List<int> ids, {
    int? number = 1,
    int? local,
    int? season,
    int? year,
    bool complete = false,
    bool fillRuns = false,
    String? keyword,
    String original = '',
    List<String> aliases = const [],
    String? followUp,
    List<int> followIds = const [],
    Map<int, String> names = const {},
    Map<int, String> labels = const {},
    Map<int, int> counts = const {},
    bool custom = false,
    bool expire = false,
    bool partial = false,
    bool partialPeer = false,
    bool failAlias = false,
  }) async {
    var now = DateTime.utc(2026);
    http.Response json(Object body) =>
        http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
    final client = DanmuApiSidecarClient(
      baseEndpoint: 'http://localhost',
      launcherPath: 'managed',
      parentEnvironmentOverride: {if (custom) 'SOURCE_ORDER': 'bahamut,dandan'},
      clock: () => now,
      serverEndpoints: [
        if (partialPeer) (url: 'https://peer.invalid', label: 'peer'),
      ],
      httpClient: MockClient((request) async {
        final url = request.url;
        if (url.path.endsWith('/search/anime')) {
          if (url.host == 'peer.invalid') {
            return json({'partial': true, 'animes': <Object>[]});
          }
          final kw = url.queryParameters['keyword']!;
          searches.add(kw);
          if (kw == followUp && failAlias) return http.Response('', 503);
          final hits = kw == followUp
              ? followIds
              : keyword == null || kw == keyword
              ? ids
              : <int>[];
          return json({
            'total': hits.length,
            'partial': null,
            if (partial) 'timedOutSources': ['youku'],
            'animes': [
              for (final id in hits)
                _shows[id] ??
                    {
                      'animeId': id,
                      'animeTitle': names[id]!,
                      'episodeCount': number == null ? 1 : 12,
                    },
            ],
          });
        }
        final id = int.tryParse(url.pathSegments.last);
        if (id == null) return json({});
        if (url.path.contains('/bangumi/')) {
          final sample = _episodes[id];
          final total = _shows[id]?['episodeCount'] as int? ?? 1;
          return json({
            'bangumi': {
              'animeTitle': _shows[id]?['animeTitle'] ?? names[id],
              'episodes': [
                ...?sample,
                // Simulate continuous 19/13/24 lists and a split catalogue
                // with bonus items. Never infer an offset from an ID.
                if (sample != null && fillRuns)
                  for (var n = 4; n <= total; n++)
                    {
                      'episodeId': id * 100 + n,
                      'episodeTitle': id == 20240 && n > 11 ? 'SP$n' : '第$n集',
                    },
                if (sample == null)
                  {
                    'episodeId': id,
                    'episodeNumber': '1',
                    'episodeTitle': labels[id] ?? '第1话',
                  },
              ],
            },
          });
        }
        if (!url.path.contains('/comment/')) return json({});
        comments.add(id);
        if (expire) now = now.add(const Duration(seconds: 12));
        return json({
          'comments': [
            for (var i = 0; i < (counts[id] ?? 320); i++)
              {'p': '$i,1,16777215', 'm': 'line-$i'},
          ],
        });
      }),
    );
    addTearDown(client.dispose);
    return client.matchAndFetch(
      sourceId: 'danmu_api',
      execution: run,
      fileName: title,
      fallbackTitle: title,
      fallbackEpisodeNumber: number,
      context: DanmuSearchContext(
        [title, ...aliases],
        title: title,
        originalTitle: original,
        year: year,
        season: season,
        absolute: number,
        seasonEpisode: local,
        complete: complete,
        part: DanmuSearchTerms.edition(title).part,
        episodeTitle: number == null ? title : '$title【第$number集】',
      ),
    );
  }

  void checkSplit(DanmuMatchFetchResult? hit) {
    expect(
      hit?.label,
      '${_shows[20240]!['animeTitle']} · 【dandan】 第1话 君と先輩の駆け落ち',
    );
    expect(hit?.episodeId, 10014);
    expect(hit?.providerEpisodeNumber, 1);
    expect(hit?.trusted, isTrue);
    expect((hit as VerifiedSeriesMatch).offset, -13);
    expect(comments, [10014]);
  }

  test(
    'four live catalogues + explicit complete E14/local E1 without a season',
    () async {
      checkSplit(
        await load(
          _part,
          _four,
          number: 14,
          local: 1,
          complete: true,
          year: 2026,
          keyword: _chitose,
        ),
      );
    },
  );
  test(
    'four live catalogues with simulated 19/13/24 runs map E14 to Part 2 E1',
    () async {
      checkSplit(
        await load(
          _part,
          _four,
          number: 14,
          year: 2026,
          fillRuns: true,
          keyword: _chitose,
        ),
      );
    },
  );
  test('exact part keyword and continuous 13-episode predecessor', () async {
    checkSplit(await load(_part, [20240, 276744], number: 14, fillRuns: true));
  });
  test('first three rows alone do not prove the E14 offset', () async {
    expect(await load(_part, _four, number: 14), isNull);
  });
  test('translated episode labels corroborate the same TV release and can supplement', () async {
    final hit = await load(
      _chitose,
      [18811, 4767425],
      year: 2025,
      counts: {10078: 20, 10041: 10},
    );
    expect(hit?.trusted, isTrue);
    expect(hit?.episodeId, 10078);
    expect(comments, [10078, 10041]);
    expect((await hit!.fetchSupplement!())?.episodeId, 10041);
    expect(comments, [10078, 10041]);
  });
  test('single Bahamut result, no duration or hash', () async {
    final hit = await load(_power, [51779], year: 2026, counts: {10002: 2});
    expect(run.incompleteSearch, isFalse);
    expect(hit?.episodeId, 10002);
    expect(hit?.trusted, isTrue);
    expect(hit, isA<VerifiedSeriesMatch>());
    final score = DanmakuMatchScorer.score(
      DanmakuMatchScoreInput(
        queryTitle: _power,
        candidateTitle: DanmuSearchTerms.cleanProviderTitle(hit!.bangumiTitle!),
        queryEpisode: 1,
        candidateEpisode: hit.providerEpisodeNumber,
      ),
    );
    expect(score.totalScore, closeTo(0.901, 1e-12));
    expect(score.isHighConfidence, isTrue);
  });
  test('episode one of an unqualified title excludes the later part', () async {
    final hit = await load(_chitose, _four, season: 1, year: 2025);
    expect(hit?.episodeId, 10078);
    expect(hit?.trusted, isTrue);
  });
  test('display suffix does not become part of the scoring title', () async {
    final hit = await load('$_power【第1集】', [51779], year: 2026);
    expect(hit?.trusted, isTrue);
  });
  test(
    'a verified previous run cannot contradict a structured ordinal',
    () async {
      expect(
        await load(
          _part,
          [20240, 276744],
          number: 14,
          local: 2,
          complete: true,
          fillRuns: true,
          season: 1,
        ),
        isNull,
      );
    },
  );
  test(
    'a partial peer cannot mark a complete single-source answer partial',
    () async {
      final hit = await load(_power, [51779], partialPeer: true);
      expect(run.incompleteSearch, isTrue);
      expect(hit?.trusted, isTrue);
      expect((await load(_power, [51779], partial: true))?.trusted, isFalse);
    },
  );
  for (final translated in [false, true]) {
    test(
      'one original-title probe finds Dandan (translated=$translated)',
      () async {
        final name = translated ? _original : _power;
        final hit = await load(
          _power,
          [51779],
          original: _original,
          aliases: ['Another alias'],
          followUp: _original,
          followIds: [71],
          names: {71: '$name(2026)【TV动画】from dandan'},
          counts: {10002: 2},
        );
        expect(searches, [_power, _original]);
        expect(comments, [10002, 71]);
        expect(hit?.episodeId, 71);
        expect(hit?.trusted, isTrue);
      },
    );
  }
  test('an alias failure preserves the trusted pool and stops after one extra keyword', () async {
    final hit = await load(
      _power,
      [51779],
      aliases: ['Alias A', 'Alias B'],
      followUp: 'Alias A',
      failAlias: true,
    );
    expect(searches, [_power, 'Alias A']);
    expect(hit?.trusted, isTrue);
  });
  test('sparse Bilibili allows a kana alias ahead of other names', () async {
    final hit = await load(
      _power,
      [71],
      aliases: ['Alias A', _original],
      followUp: _original,
      followIds: [72],
      names: {
        71: '$_power(2026)【动漫】from bilibili',
        72: '$_power(2026)【TV动画】from dandan',
      },
      counts: {71: 1},
    );
    expect(searches, [_power, _original]);
    expect(hit?.episodeId, 72);
    expect(hit?.trusted, isTrue);
  });
  test(
    'a known alias can improve a sparse pool without a supplied title',
    () async {
      final hit = await load(
        '电锯人',
        [71],
        followUp: '链锯人',
        followIds: [72],
        names: {
          71: '电锯人(2022)【动漫】from renren',
          72: '链锯人(2022)【TV动画】from dandan',
        },
        counts: {71: 1},
      );
      expect(searches, ['电锯人', '链锯人']);
      expect(hit?.episodeId, 72);
      expect(hit?.trusted, isTrue);
    },
  );
  test('no follow-up when the six comment probes have been used', () async {
    final hit = await load(
      _power,
      [1, 2, 3, 4, 5, 6],
      original: _original,
      names: {
        for (var id = 1; id <= 6; id++) id: '$_power(2026)【动漫】from feed$id',
      },
      counts: {for (var id = 1; id <= 5; id++) id: 0},
    );
    expect(searches, [_power]);
    expect(comments, hasLength(6));
    expect(hit?.episodeId, 6);
  });
  test('an original title cannot erase a year, season, part or cut', () async {
    for (final raw in [
      '$_original(2025)【TV动画】',
      '$_original(2026)【WEB】',
      '$_original 第二季(2026)【TV动画】',
      '$_original 第2部分(2026)【TV动画】',
      '$_original（导演剪辑版）(2026)【动漫】',
    ]) {
      comments.clear();
      final hit = await load(
        _power,
        [51779],
        original: _original,
        followUp: _original,
        followIds: [71],
        names: {71: '$raw from dandan'},
        counts: {10002: 1},
      );
      expect(comments, [10002], reason: raw);
      expect(hit?.trusted, isTrue, reason: raw);
    }
  });
  test('preferred feed, dense Bilibili, custom order and deadline stop alias probing', () async {
    for (final feed in ['dandan', 'bilibili', 'custom', 'expired']) {
      searches.clear();
      final hit = await load(
        _power,
        [71],
        original: _original,
        custom: feed == 'custom',
        expire: feed == 'expired',
        names: {71: '$_power(2026)【TV动画】from $feed'},
      );
      expect(hit?.trusted, isTrue);
      expect(searches, [_power], reason: feed);
    }
  });
  for (final marker in ['剧场版', '劇場版', '电影版']) {
    test(
      '$marker keeps the film arc and finds both chainsaw spellings',
      () async {
        final title = marker == '剧场版' ? '$marker 链锯人 蕾塞篇' : '链锯人 $marker 蕾塞篇';
        final plan = DanmuSearchTerms.buildSearchPlan(title, title);
        expect(plan.tier1, containsAll(['链锯人 蕾塞篇', '电锯人 蕾塞篇']));
        final hit = await load(
          title,
          [71, 72],
          number: null,
          year: 2025,
          keyword: '电锯人 蕾塞篇',
          names: {
            71: '电锯人 蕾塞篇(2025)【电影】from dandan',
            72: '电锯人(2025)【TV动画】from bahamut',
          },
        );
        expect(hit?.episodeId, 71);
        expect(hit?.trusted, isTrue);
      },
    );
  }
  for (final (title, alias) in [
    ('CLANNAD 〜AFTER STORY〜', '团子大家族 第二季'),
    ('团子大家族 第二季', 'CLANNAD AFTER STORY'),
  ]) {
    test(
      'full edition $title matches $alias without accepting season one',
      () async {
        final hit = await load(
          title,
          [71, 72],
          keyword: alias,
          names: {
            71: '$alias(2008)【TV动画】from dandan',
            72: '团子大家族(2007)【动漫】from bahamut',
          },
        );
        expect(searches, contains(alias));
        expect(hit?.episodeId, 71);
        expect(hit?.trusted, isTrue);
      },
    );
  }
  for (final label in ['SP1', 'PV', 'OVA', '总集篇', 'recap', '第2话']) {
    test('reject non-TV or contradictory episode $label', () async {
      expect(
        await load(
          _power,
          [71],
          names: {71: '$_power(2026)【TV动画】from dandan'},
          labels: {71: '【dandan】 第1话 $label'},
        ),
        isNull,
      );
      expect(comments, isEmpty);
    });
  }
  test('no wrong season, part, remake or live-action match', () async {
    for (final other in [
      '$_power 第二季(2026)【TV动画】',
      '$_power 第2部分(2026)【TV动画】',
      '$_power(2006)【动漫】',
      '$_power(2026)【电视剧】',
    ]) {
      expect(
        await load(
          _power,
          [71],
          season: 1,
          year: 2026,
          names: {71: '$other from dandan'},
        ),
        isNull,
        reason: other,
      );
    }
    expect(comments, isEmpty);
  });
}
