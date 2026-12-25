import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

import 'match_catalog.dart' show Rt3MockSidecar, film, json, tv;

Rt3MockSidecar catalogue({
  List<String> shows = const [tv],
  Map<int, String> details = const {},
  String description = '',
  String type = '',
  String searchType = '',
  String? row,
  int? duration,
  int target = 1,
  bool partial = false,
  int? density,
  bool single = false,
}) {
  final client = Rt3MockSidecar(
    baseEndpoint: 'http://localhost', launcherPath: 'managed',
    parentEnvironmentOverride: const {},
    httpClient: MockClient((r) async {
      final path = r.url.path;
      if (path.endsWith('/search/anime')) {
        return json({
          if (partial) ...{'partial': true, 'timedOutSources': ['youku']},
          'animes': [
            for (final (i, show) in shows.indexed)
              {'animeId': i+1, 'animeTitle': show, 'episodeCount': single ? 1 : 3,
                if (i+1 == target) 'type': searchType,
                'typeDescription': show == film || show.endsWith(') from dandan') ? '电影' : 'TV动画'},
          ],
        });
      }
      final id = int.tryParse(r.url.pathSegments.last) ?? 0;
      if (path.contains('/bangumi/')) {
        if (id == 99) return http.Response('', 500);
        return json({'bangumi': {
          'animeTitle': ?details[id], if (id == target) ...{'typeDescription': description, 'type': type},
          'episodes': [
            for (var n = 1; n <= (single ? 1 : 3); n++)
              {'episodeId': id*100+n, 'episodeNumber': n,
                if (duration != null && shows[id-1] == film) 'durationMs': duration * 1000,
                'episodeTitle': id == target && row != null && (single || n == 3) ? row :
                    shows[id-1] == film ? '正片' : '第$n话 星海篇章$n'},
          ],
        }});
      }
      final count = density == null ? 360 : id < 200 ? 60 : density;
      return json({'comments': [
        for (var n = 0; n < count; n++)
          {'p': '${n * 1440 ~/ count},1,16777215', 'm': '$id-line-$n'},
      ]});
    }),
  );
  addTearDown(client.dispose);
  return client;
}

DanmakuEpisodeBinding binding(DanmuApiSidecarClient client, String title, String row,
    {bool manual = false, String? catalogId}) => DanmakuEpisodeBinding(
  mediaCanonicalId: 'bangumi:8', episodeKey: 's01e01', episodeId: 101,
  bangumiTitle: title, label: '$title · $row', providerEpisodeNumber: 1,
  sidecarSessionId: client.sidecarSessionId, isManual: manual, catalogId: catalogId,
  serverUrl: 'http://localhost', serverLabel: 'fixture', updatedAt: DateTime.now(),
);
