import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  const tv = '彻夜之歌(2022)【TV动画】from ';
  final calls = <String>[];
  var now = DateTime.utc(2026);
  var status = 200;
  var counts = <int>[];
  var commentDelay = Duration.zero;
  var delay = Duration.zero;
  var secondEpisode = 1;
  var firstEpisode = 1;
  var secondLabel = '';
  var firstLabel = '';
  var secondVisible = true;
  var originalTitle = '';
  var peerAlias = '';
  late List<String> shows;
  late DanmuApiSidecarClient client;

  void configure({String launcher = '', Map<String, String> env = const {}}) {
    calls.clear();
    shows = ['${tv}a', '${tv}b'];
    secondEpisode = 1;
    firstEpisode = 1;
    secondLabel = '';
    firstLabel = '';
    secondVisible = true;
    originalTitle = peerAlias = '';
    status = 200;
    counts = [];
    commentDelay = Duration.zero;
    delay = Duration.zero;
    http.Response json(Object data, [int code = 200]) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), code);
    client = DanmuApiSidecarClient(
      baseEndpoint: 'http://localhost',
      launcherPath: launcher,
      parentEnvironmentOverride: env,
      clock: () => now,
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final id = request.url.pathSegments.last;
        calls.add(path);
        if (path.endsWith('/favorite/list')) return json({'success': true});
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              for (var i = 0; i < shows.length; i++)
                // Exercise franchise fallback after a full-title miss.
                if ((i == 0 || secondVisible) && (originalTitle.isEmpty ||
                    request.url.queryParameters['keyword'] == 'Made in Abyss'))
                  {
                    'animeId': i + 1,
                    'animeTitle': shows[i],
                    if (originalTitle.isNotEmpty)
                      'aliases': [i == 0 ? originalTitle : peerAlias],
                    'episodeCount': 12,
                  },
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          now = now.add(delay);
          return json({
            'bangumi': {
              'episodes': [
                {
                  'episodeId': int.parse(id),
                  'episodeNumber': id == '1' ? firstEpisode : secondEpisode,
                  if (id == '1') 'episodeTitle': firstLabel,
                  if (id == '2') 'episodeTitle': secondLabel,
                },
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          now = now.add(commentDelay);
          return json({
            'comments': [
              if (counts.isEmpty)
                {'p': '1,1,16777215', 'm': id}
              else
                for (var i = 0; i < counts[int.parse(id) - 1]; i++)
                  {'p': '1,1,16777215', 'm': '$id-$i'},
            ],
          }, id == '1' ? 200 : status);
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
  }

  setUp(() => configure());

  Future<DanmuMatchFetchResult?> load({
    DanmuMatchRun? execution,
    String title = '彻夜之歌',
    int? ep = 1,
    int? year,
    int duration = 0,
  }) =>
      client.matchAndFetch(
        execution: execution,
        sourceId: 'qa',
        fileName: year == null ? '$title.mkv' : '$title ($year).mkv',
        fallbackTitle: title,
        fallbackEpisodeNumber: ep,
        videoDurationSeconds: duration,
      );

  List<String> probes() => calls.where((p) => p.contains('/comment/')).toList();

  for (final (source, count) in [('bilibili', 13170), ('dandan', 3000)]) {
    test('managed movie prefers $source over 21 animeko comments', () async {
      configure(launcher: 'managed');
      const title = '剧场版 星之声';
      shows = [
        '$title(2002)【电影】from animeko',
        '$title(2002)【电影】from $source',
      ];
      counts = [21, count];
      final best = await load(title: title, ep: null);
      expect(best?.episodeId, 2);
      expect(best?.quality?.effectiveCount, count);
      expect(probes(), ['/api/v2/comment/2']);
    });
  }

  test('rich TV ties are ranked before the six-probe cutoff', () async {
    configure(launcher: 'managed');
    shows = [
      for (final feed in ['animeko', 'renren', 'imgo', 'tencent', 'bahamut', 'bilibili', 'dandan'])
        '$tv$feed',
    ];
    counts = [21, 600, 400, 500, 700, 800, 3000];
    expect((await load())?.episodeId, 7);
    expect(probes(), ['/api/v2/comment/7']);
  });

  test('80 comments yield to 600 on renren and stop at a dense pool', () async {
    configure(launcher: 'managed');
    shows = ['${tv}bilibili', '${tv}renren', '${tv}animeko'];
    counts = [80, 600, 21];
    expect((await load())?.quality?.effectiveCount, 600);
    expect(probes(), ['/api/v2/comment/1', '/api/v2/comment/2']);
  });

  test('empty feeds retain tier order and the global probe ceiling', () async {
    configure(launcher: 'managed');
    shows = [
      for (final feed in ['animeko', 'renren', 'youku', 'iqiyi', 'bahamut', 'bilibili', 'dandan'])
        '$tv$feed',
    ];
    counts = [21, 600, 80, 0, 0, 0, 0];
    expect((await load())?.episodeId, 2);
    expect(probes(), [for (final id in [7, 6, 5, 3, 4, 2]) '/api/v2/comment/$id']);
  });

  test('low coverage permits two extra platforms and reuses one reserve', () async {
    configure(launcher: 'managed');
    shows = ['${tv}dandan', '${tv}bahamut', '${tv}bahamut', '${tv}youku', '${tv}renren'];
    counts = [300, 400, 900, 500, 800];
    final best = (await load(duration: 1440))!;
    expect(best.episodeId, 4);
    expect(probes(), ['/api/v2/comment/1', '/api/v2/comment/2', '/api/v2/comment/4']);
    calls.clear();
    expect((await best.fetchSupplement!())?.episodeId, 2);
    expect(await best.fetchSupplement!(), isNull);
    expect(calls, isEmpty);
  });

  test('sparse fallback stops with little time left', () async {
    configure(launcher: 'managed');
    shows = ['${tv}bilibili', '${tv}renren'];
    commentDelay = const Duration(milliseconds: 14900);
    counts = [80, 600];
    expect((await load())?.episodeId, 1);
    expect(probes(), ['/api/v2/comment/1']);
  });

  test('optional probes share one short time budget', () async {
    configure(launcher: 'managed');
    shows = ['${tv}dandan', '${tv}bilibili', '${tv}renren'];
    commentDelay = const Duration(milliseconds: 1100);
    counts = [80, 100, 600];
    expect((await load())?.episodeId, 2);
    expect(probes(), ['/api/v2/comment/1', '/api/v2/comment/2']);
  });

  test('429 without Retry-After pauses optional probes and preserves primary loads', () async {
    configure(launcher: 'managed');
    shows = ['${tv}bilibili', '${tv}bahamut', '${tv}renren'];
    counts = [80, 600, 900];
    status = 429;
    final run = DanmuMatchRun();
    final best = (await load(execution: run))!;
    expect(best.episodeId, 1);
    expect(run.rateLimited, isTrue);
    expect(probes(), ['/api/v2/comment/1', '/api/v2/comment/2']);
    calls.clear();
    expect(await best.fetchSupplement!(), isNull);
    expect(calls, isEmpty);
    expect((await load())?.episodeId, 1);
    expect(probes(), ['/api/v2/comment/1']);
  });

  test('richer candidates cannot override edition, season or episode evidence', () async {
    configure(launcher: 'managed');
    shows = [
      '${tv}animeko',
      '${tv}dandan',
      '彻夜之歌 第二季(2022)【TV动画】from bilibili',
      '彻夜之歌 Q版小剧场(2022)【TV动画】from bahamut',
      '彻夜之歌(2022)【WEB】from renren',
      '另一个故事(2022)【TV动画】from iqiyi',
    ];
    firstLabel = '第1话 初次';
    secondLabel = '第1话 总集篇';
    counts = [21, 3000, 5000, 4000, 800, 700];
    expect((await load())?.episodeId, 1);
    expect(probes(), ['/api/v2/comment/1']);
  });

  test(
    'a reserve is lazy, one-shot, and skips duplicate feeds and remakes',
    () async {
      shows = ['${tv}a', '${tv}a', '彻夜之歌(2024)【TV动画】from b', '${tv}c'];
      expect(await load(), isNull);
      expect(calls.where((p) => p.contains('/comment/')), isEmpty);
      final primary = (await load(year: 2022))!;
      expect(primary.episodeId, 1);
      expect(calls.where((p) => p.contains('/comment/')), [
        '/api/v2/comment/1',
      ]);
      calls.clear();
      final fetch = primary.fetchSupplement!;
      final result = await Future.wait([fetch(), fetch()]);
      expect(result.first?.episodeId, 4);
      expect(result.first?.fetchSupplement, isNull);
      expect(result.last, isNull);
      expect(calls, ['/api/v2/comment/4']);
    },
  );

  test(
    'one new search and one episode list suffice without a reserve',
    () async {
      secondVisible = false;
      final primary = (await load())!;
      secondVisible = true;
      calls.clear();
      expect((await primary.fetchSupplement!())?.episodeId, 2);
      expect(calls, [
        '/api/v2/search/anime',
        '/api/v2/bangumi/2',
        '/api/v2/comment/2',
      ]);
    },
  );

  test(
    'an older attempt cannot dispatch and a 429 only pauses supplements',
    () async {
      var current = true;
      final old = (await load(execution: DanmuMatchRun(isCurrent: () => current)))!;
      current = false;
      final primary = (await load())!;
      calls.clear();
      expect(await old.fetchSupplement!(), isNull);
      expect(calls, isEmpty);
      status = 429;
      expect(await primary.fetchSupplement!(), isNull);
      status = 200;
      final next = (await load())!;
      expect(await next.fetchSupplement!(), isNull);
      expect(calls.where((p) => p.endsWith('/comment/2')), hasLength(1));
      now = now.add(const Duration(seconds: 31));
      expect((await (await load())!.fetchSupplement!())?.episodeId, 2);
    },
  );

  test('expiring during discovery does not dispatch comments', () async {
    secondVisible = false;
    final primary = (await load())!;
    secondVisible = true;
    delay = const Duration(seconds: 5);
    calls.clear();
    expect(await primary.fetchSupplement!(), isNull);
    expect(calls, ['/api/v2/search/anime', '/api/v2/bangumi/2']);
  });

  test('a named sequel can supplement across exact TV catalogues', () async {
    const name = '来自深渊 烈日的黄金乡';
    shows = ['$name(2022)【TV动画】from a', '$name(2022)【TV动画】from b'];
    final hit = await client.matchAndFetch(
      sourceId: 'qa',
      fileName: 'Made.in.Abyss.S02E01.mkv',
      fallbackTitle: name,
      fallbackEpisodeNumber: 1,
      fallbackSeasonNumber: 2,
    );
    expect((await hit!.fetchSupplement!())?.episodeId, 2);
  });

  test(
    'specific subtitle corroborated by two TV feeds keeps E12 reserve',
    () async {
      const name = '来自深渊 烈日的黄金乡';
      shows = ['$name(2022)【TV动画】from animeko', '$name(2022)【TV动画】from dandan'];
      firstEpisode = secondEpisode = 12;
      firstLabel = '【animeko】 第12话 黄金';
      secondLabel = '【dandan】 第12话 黄金';
      final hit = await client.matchAndFetch(
        sourceId: 'qa',
        fileName:
            '[Sakurato] Made in Abyss： Retsujitsu no Ougonkyou [12][1080p].mp4',
        fallbackTitle: '来自深渊',
        extraTitles: ['来自深渊', 'メイドインアビス', 'Made in Abyss'],
        fallbackSeasonNumber: 2,
        fallbackEpisodeNumber: 12,
      );
      expect(hit?.episodeId, 1);
      expect((await hit!.fetchSupplement!())?.episodeId, 2);
    },
  );

  test(
    'managed default prefers Dandan only for identical editions and episodes',
    () async {
      Future<int?> choose({String? order, int year = 2026, int? fileYear}) async {
        configure(launcher: 'managed', env: {'SOURCE_ORDER': ?order});
        shows = [
          '婚姻剧毒(2026)【TV动画】from animeko',
          '婚姻剧毒($year)【TV动画】from dandan',
        ];
        firstEpisode = secondEpisode = 3;
        firstLabel = '【animeko】 第3话 初次的对象';
        secondLabel = '【dandan】 第3话 初次的对象';
        return (await load(title: '婚姻剧毒', ep: 3, year: fileYear))?.episodeId;
      }

      expect(await choose(), 2);
      expect(calls.where((p) => p.contains('/comment/')), [
        '/api/v2/comment/2',
      ]);
      expect(await choose(order: 'animeko,dandan'), 1);
      expect(await choose(year: 2027), isNull);
      expect(calls.where((p) => p.contains('/comment/')), isEmpty);
      expect(await choose(year: 2027, fileYear: 2026), 1);
    },
  );

  test('a Latin subtitle uses the franchise to discover an exact edition only', () async {
    configure(launcher: 'managed');
    originalTitle = peerAlias = 'Made in Abyss: Retsujitsu no Ougonkyou';
    const series = '来自深渊 烈日的黄金乡(2022)【TV动画】from ';
    shows = ['${series}animeko', '${series}dandan'];
    firstEpisode = secondEpisode = 12;
    firstLabel = '【animeko】 第12话 黄金';
    secondLabel = '【dandan】 第12话 黄金';
    Future<int?> choose() async =>
        (await load(title: originalTitle.replaceAll(':', '：'), ep: 12))?.episodeId;
    expect(await choose(), 2);
    expect(calls.where((p) => p.contains('/comment/')), ['/api/v2/comment/2']);
    calls.clear();
    peerAlias = 'Made in Abyss';
    expect(await choose(), 1);
    expect(calls, isNot(contains('/api/v2/bangumi/2')));
  });

  test('an external endpoint or file-defined order keeps the server tie order', () async {
    final root = await Directory.systemTemp.createTemp('vela_order_');
    addTearDown(() => root.delete(recursive: true));
    final launcher = p.join(root.path, 'start.ps1');
    await File(launcher).create();
    final env = File(p.join(root.path, 'config', '.env'));
    await env.create(recursive: true);
    await env.writeAsString('# optional\nSOURCE_ORDER=animeko,dandan\n');
    Future<int?> choose({required bool external}) async {
      configure(launcher: launcher);
      shows = ['${tv}animeko', '${tv}dandan'];
      if (external) expect(await client.ensureSidecarAvailable(), isTrue);
      return (await load())?.episodeId;
    }
    expect(await choose(external: false), 1);
    await env.writeAsString('# SOURCE_ORDER=animeko,dandan\n');
    expect(await choose(external: true), 1);
    expect(await choose(external: false), 2);
  });

  test(
    'WEB and 网络放送 denote the same format but a TV cut is separate',
    () async {
      configure(launcher: 'managed');
      shows = ['历物语(2016)【WEB】from animeko', '历物语(2016)【网络放送】from dandan'];
      firstLabel = '【animeko】 第1话 历石头';
      secondLabel = '【dandan】 第1话 历石头';
      expect((await load(title: '历物语'))?.episodeId, 2);
      shows[1] = '历物语(2016)【TV动画】from dandan';
      final result = (await load(title: '历物语'))!;
      expect(result.episodeId, 1);
      expect(await result.fetchSupplement!(), isNull);
    },
  );

  test('a movie prefix is optional for an exact same-year film', () async {
    configure(launcher: 'managed');
    const name = '剧场版 OVERLORD 圣王国篇';
    shows = [
      '$name(2024)【剧场版】from animeko',
      'OVERLORD 圣王国篇(2024)【剧场版】from dandan',
    ];
    firstLabel = secondLabel = '第1话 $name';
    expect((await load(title: name, ep: null))?.episodeId, 2);
  });

  test('movie feeds must describe the same release', () async {
    const movie = '剧场版 星之声';
    shows = [
      '$movie(2002)【电影】from a',
      '$movie(2026)【电影】from b',
      '$movie(2002)【剧场版】from c',
    ];
    expect(await load(title: movie, ep: null), isNull);
    expect(calls.where((p) => p.contains('/comment/')), isEmpty);
    final primary = (await load(title: movie, ep: null, year: 2002))!;
    expect((await primary.fetchSupplement!())?.episodeId, 3);
  });

  test('film supplements normalize theatrical markers and preserve year', () async {
    shows = [
      '剧场版 星之声(2002)【电影】from a',
      '星之声(2020)【剧场版】from b',
      '星之声(2002)【剧场版】from c',
    ];
    expect(await load(title: '剧场版 星之声', ep: null), isNull);
    expect(calls.where((p) => p.contains('/comment/')), isEmpty);
    final primary = (await load(title: '剧场版 星之声', ep: null, year: 2002))!;
    expect((await primary.fetchSupplement!())?.episodeId, 3);
  });

  test(
    'an archived S04E25 never falls back to E1 or a conflicting label',
    () async {
      const name = '石纪元 第四季';
      shows = ['$name【TV动画】from a', '$name【TV动画】from b'];
      Future<DanmuMatchFetchResult?> supplement([int archiveEpisode = 25]) =>
          client.fetchSupplementFor(
            DanmuMatchFetchResult(
              label: '${shows.first} · 第$archiveEpisode话',
              episodeId: 1,
              bangumiId: 1,
              comments: const [],
              serverUrl: 'http://localhost',
              serverLabel: '',
            ),
            sourceId: 'qa',
            fileName: 'Dr.Stone.S04E25.mkv',
            fallbackTitle: name,
            seasonNumber: 4,
            episodeNumber: 25,
            extraTitles: const [],
          );
      expect(await supplement(1), isNull);
      expect(calls, isEmpty);
      expect(await supplement(), isNull);
      secondEpisode = 25;
      secondLabel = '第1话';
      expect(await supplement(), isNull);
      expect(calls.where((p) => p.contains('/comment/')), isEmpty);
      secondLabel = '第25话';
      expect((await supplement())?.episodeId, 2);
    },
  );
}
