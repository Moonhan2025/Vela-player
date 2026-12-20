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
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': id},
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
  }) =>
      client.matchAndFetch(
        execution: execution,
        sourceId: 'qa',
        fileName: year == null ? '$title.mkv' : '$title ($year).mkv',
        fallbackTitle: title,
        fallbackEpisodeNumber: ep,
      );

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
