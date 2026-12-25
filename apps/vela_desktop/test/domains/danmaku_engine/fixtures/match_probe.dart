import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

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
