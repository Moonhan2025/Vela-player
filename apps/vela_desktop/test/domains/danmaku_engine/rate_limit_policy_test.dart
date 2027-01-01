import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_sidecar_client.dart';

void main() {
  const base = 'http://localhost';
  const other = 'https://b.invalid';
  const title = '彻夜之歌';
  final calls = <String>[];
  late DateTime now;
  late DanmuApiSidecarClient client;

  void configure({bool parallel = false, String? after}) {
    now = DateTime.utc(2026);
    calls.clear();
    client = DanmuApiSidecarClient(
      baseEndpoint: parallel ? 'https://a.invalid' : base,
      launcherPath: parallel ? '' : 'managed',
      serverEndpoints: [if (parallel) (url: other, label: 'b')],
      parentEnvironmentOverride: const {},
      clock: () => now,
      httpClient: MockClient((request) async {
        final path = request.url.path;
        final id = request.url.pathSegments.last;
        calls.add(request.url.host + path);
        http.Response json(Object data) => http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
        if (request.url.host == 'a.invalid' || !parallel && path.endsWith('/comment/2')) {
          return http.Response('', 429, headers: {'Retry-After': ?after});
        }
        if (path.endsWith('/search/anime')) {
          return json({
            'animes': [
              for (final (index, feed) in ['bilibili', if (!parallel) ...['bahamut', 'renren']].indexed)
                {'animeId': index + 1, 'animeTitle': '$title(2022)【TV动画】from $feed', 'episodeCount': 12},
            ],
          });
        }
        if (path.contains('/bangumi/')) {
          return json({
            'bangumi': {
              'episodes': [
                {'episodeId': int.parse(id), 'episodeNumber': 1},
              ],
            },
          });
        }
        if (path.contains('/comment/')) {
          return json({
            'comments': [
              {'p': '1,1,16777215', 'm': 'primary'},
            ],
          });
        }
        return json({});
      }),
    );
    addTearDown(client.dispose);
  }

  Future<DanmuMatchFetchResult?> load(DanmuMatchRun run) => client.matchAndFetch(
    execution: run,
    sourceId: 'qa',
    fileName: '$title.mkv',
    fallbackTitle: title,
    fallbackEpisodeNumber: 1,
  );

  List<String> probes() => calls.where((p) => p.contains('/comment/')).toList();

  for (final after in [null, 'invalid']) {
    test('R6 optional 429 without usable Retry-After ($after) pauses only extra probes', () async {
      configure(after: after);
      final run = DanmuMatchRun();
      final primary = (await load(run))!;
      expect(primary.episodeId, 1);
      expect(run.rateLimited, isTrue);
      expect(probes(), ['localhost/api/v2/comment/1', 'localhost/api/v2/comment/2']);
      calls.clear();
      expect(await primary.fetchSupplement!(), isNull);
      expect(calls, isEmpty);
      expect((await load(DanmuMatchRun()))?.episodeId, 1);
      expect(probes(), ['localhost/api/v2/comment/1']);
      calls.clear();
      now = now.add(const Duration(seconds: 30));
      expect((await load(DanmuMatchRun()))?.episodeId, 1);
      expect(probes(), ['localhost/api/v2/comment/1', 'localhost/api/v2/comment/2']);
    });
  }

  for (final after in ['60', HttpDate.format(DateTime.utc(2026, 1, 1, 0, 1))]) {
    test('R6/R8 shared Retry-After $after preserves hit and enforces full endpoint cooldown', () async {
      configure(after: after);
      final run = DanmuMatchRun();
      final primary = (await load(run))!;
      expect(primary.episodeId, 1);
      expect(run.rateLimited, isTrue);
      expect(probes(), ['localhost/api/v2/comment/1', 'localhost/api/v2/comment/2']);
      calls.clear();
      expect(await primary.fetchSupplement!(), isNull);
      now = now.add(const Duration(seconds: 30));
      final blocked = DanmuMatchRun();
      expect(await load(blocked), isNull);
      expect(blocked.rateLimited, isTrue);
      expect(calls, isEmpty);
      now = now.add(const Duration(seconds: 30));
      expect((await load(DanmuMatchRun()))?.episodeId, 1);
      expect(probes(), ['localhost/api/v2/comment/1', 'localhost/api/v2/comment/2']);
    });
  }

  test('R9 independent A quota does not suppress B or report a global limit', () async {
    configure(parallel: true, after: '60');
    for (var i = 0; i < 2; i++) {
      final run = DanmuMatchRun();
      final hit = await load(run);
      expect(hit?.serverUrl, other, reason: 'attempt=$i calls=$calls');
      expect(run.rateLimited, isFalse);
    }
    expect(calls.where((p) => p.startsWith('a.invalid')), hasLength(1));
    expect(probes(), ['b.invalid/api/v2/comment/1', 'b.invalid/api/v2/comment/1']);
  });
}
