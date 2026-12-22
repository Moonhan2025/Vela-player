import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_models.dart' show DanmuPartialEvidence;
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/danmu_match_service.dart';

const cyber = '赛博朋克：边缘行者';

Future<DanmuMatchFetchResult?> probe(
  List<String> shows, {
  String title = cyber,
  int? year = 2022,
  int? episode = 3,
  List<String>? timeouts,
  bool custom = false,
  bool external = false,
  bool secondaryOnly = false,
  bool? secondaryFirst,
  Map<int, String> details = const {},
  Map<int, String Function(int)> headings = const {},
  int seconds = 1440,
  DanmuSearchContext? context,
  Map<int, int> counts = const {},
  Map<int, int> lengths = const {},
  Map<int, String> labels = const {},
  List<String>? film,
  String type = '',
  int? duration,
  bool clustered = false,
  bool generic = false,
  bool duplicate = false,
  List<int>? calls,
  Future<void> Function(int)? onProbe,
  int? rebind,
  int? failedCatalogue,
  DanmuMatchRun? run,
}) async {
  http.Response json(Object data) =>
      http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
  final client = DanmuApiSidecarClient(
    baseEndpoint: external ? 'https://example.invalid' : 'http://localhost',
    serverEndpoints: secondaryOnly || secondaryFirst != null
        ? [(url: 'http://localhost:8101', label: 'other')] : null,
    launcherPath: 'managed',
    parentEnvironmentOverride: {if (custom) 'SOURCE_ORDER': 'renren,dandan'},
    httpClient: MockClient((r) async {
      final path = r.url.path;
      final secondary = r.url.port == 8101;
      if (secondaryOnly && !secondary) return json({'animes': <Object>[]});
      if (secondaryFirst != null && secondary != secondaryFirst &&
          path.contains('/comment/')) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (path.endsWith('/search/anime')) {
        return json({
          if (timeouts != null) 'partial': true,
          'timedOutSources': ?timeouts,
          'animes': [
            for (final (i, show) in shows.indexed)
              if (secondaryFirst == null || i == (secondary ? 1 : 0))
              {
                'animeId': i + 1,
                'animeTitle': show,
                'typeDescription': type,
                'episodeCount': film?.length ?? lengths[i + 1] ?? 3,
              },
          ],
        });
      }
      final id = int.tryParse(r.url.pathSegments.last);
      if (id == null) return json({});
      if (path.contains('/bangumi/')) {
        if (id == failedCatalogue) return http.Response('', 500);
        return json({
          'bangumi': {
            'typeDescription': details[id] ?? type,
            'episodes': [
              for (var n = 1; n <= (film?.length ?? lengths[id] ?? 3); n++)
                {
                  'episodeId': id * 100 + n,
                  'episodeNumber': film == null ? n : 1,
                  'episodeTitle': film?[n - 1] ??
                      (n == 3 ? labels[id] : null) ??
                      headings[id]?.call(n) ?? (generic ? '第$n集' : '第$n集 星海篇章$n'),
                  if (id == 2 && duration != null) 'durationMs': duration,
                },
            ],
          },
        });
      }
      calls?.add(id);
      await onProbe?.call(id);
      final feed = id ~/ 100;
      final count = counts[feed] ?? 360;
      if (count < 0) return http.Response('', -count);
      return json({
        'comments': [
          for (var i = 0; i < count; i++)
            {
              'p': '${feed == 2 && (clustered || duplicate) ? 1 : i * 1440 ~/ count},1,16777215',
              'm': '$feed-line-${feed == 2 && duplicate ? i % 58 : i}',
            },
        ],
      });
    }),
  );
  addTearDown(client.dispose);
  if (rebind != null) {
    return client.fetchEpisodeByBangumiId(sourceId: 'qa', bangumiId: rebind,
        episodeNumber: 1, bangumiTitle: shows.first);
  }
  return client.matchAndFetch(
    execution: run,
    sourceId: 'danmu_api',
    fileName: title,
    fallbackTitle: title,
    fallbackEpisodeNumber: episode,
    videoDurationSeconds: seconds,
    context: context ?? DanmuSearchContext([title], year: year),
  );
}

void main() {
  test('B01 second loopback cannot inherit managed partial trust', () async {
    final hit = await probe(['$cyber(2022)【TV动画】from dandan'],
        secondaryOnly: true, timeouts: ['youku']);
    expect(hit?.serverUrl, contains('8101'));
    expect(hit?.trusted, isFalse);
  });
  for (final edition in ['国语版', '粤语版', '无修版', 'BD版', '导演剪辑版']) {
    test('B02 $edition cannot prove unmarked edition', () async {
      final hit = await probe(['至高之力 $edition(2022)【TV动画】from dandan'],
          title: '至高之力', timeouts: ['youku']);
      expect(hit?.trusted, isNot(true));
    });
  }
  test('pending observers share normalized immutable evidence per generation', () async {
    var calls = 0;
    final client = MockClient((r) async {
      calls++;
      return http.Response(jsonEncode({
        'timedOutSources': [' Bilibili1 ', 'qq', 'DANDANPLAY'], 'animes': <Object>[],
      }), 200);
    });
    addTearDown(client.close);
    final transport = DanmuApiTransport(client);
    final seen = <DanmuPartialEvidence>[];
    var partials = 0;
    await Future.wait([
      for (final generation in [1, 1, 2])
        transport.searchAnimeOn((url: 'http://localhost', label: ''), cyber,
          generation: generation, timeout: const Duration(seconds: 1),
          onPartial: (_) => partials++, onPartialEvidence: seen.add),
    ]);
    expect(calls, 2);
    expect(partials, 3);
    expect(seen.map((e) => e.generation), unorderedEquals([1, 1, 2]));
    expect(seen.first.keyword, cyber);
    expect(seen.first.timedOutSources, {'bilibili', 'tencent', 'dandan'});
    expect(() => seen.first.timedOutSources.clear(), throwsUnsupportedError);
  });
  const raw = '$cyber(2022)【TV动画】from ';
  test('partial conflicts outside cap and failed core never authorize', () async {
    for (final hits in [
      ['${raw}dandan', '$cyber(2021)【TV动画】from renren'],
      ['${raw}dandan', for (var i = 0; i < 12; i++) '${raw}renren'],
    ]) {
      expect((await probe(hits, timeouts: ['youku']))?.trusted, isNot(true));
    }
    expect((await probe(['${raw}renren'], timeouts: ['dandan', 'bahamut', 'bilibili']))?.trusted,
        isNot(true));
    expect((await probe(['${raw}dandan'], timeouts: ['youku'],
        context: DanmuSearchContext([cyber], year: 2022, seasonEpisode: 3,
          absolute: 15, season: 2)))?.trusted, isNot(true));
  });
  for (final feed in ['dandan', 'bahamut', 'bilibili']) {
    test('partial $feed independent timeout only trusts current episode', () async {
      final run = DanmuMatchRun();
      final result = await probe(['$raw$feed'], timeouts: ['youku'], run: run);
      expect(run.incompleteSearch, isTrue);
      expect(result?.trusted, isTrue);
      expect(result, isNot(isA<VerifiedSeriesMatch>()));
      expect((await probe(['$raw$feed'], year: null, timeouts: ['youku']))?.trusted, isNot(true));
    });
  }
  for (final failure in [<String>[], ['DandanPlay'], ['unknown'], ['youku', '??']]) {
    test('unproven failure $failure', () async {
      expect((await probe(['${raw}dandan'], timeouts: failure))?.trusted, isNot(true));
    });
  }
  test('partial requires exact identity and managed core', () async {
    for (final show in ['${raw}renren', '赛博朋克(2022)【TV动画】from dandan',
      '边缘行者(2022)【TV动画】from dandan', '$cyber(2023)【TV动画】from dandan']) {
      expect((await probe([show], timeouts: ['youku']))?.trusted, isNot(true));
    }
    const hits = ['${raw}dandan'];
    for (final result in [
      await probe(hits, custom: true, timeouts: ['youku']),
      await probe(hits, external: true, timeouts: ['youku']),
      await probe(hits, labels: {1: '第4集'}, timeouts: ['youku']),
      await probe(hits, episode: null, timeouts: ['youku']),
    ]) {
      expect(result?.trusted, isNot(true));
    }
    expect(await probe([...hits, '${raw}bahamut'], timeouts: ['youku']),
        isA<VerifiedSeriesMatch>());
  });
}
