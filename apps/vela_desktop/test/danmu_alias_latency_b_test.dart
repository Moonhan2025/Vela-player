import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/danmaku/danmu_api_transport.dart';
import 'package:vela_desktop/src/danmaku/danmu_request_policy.dart';
import 'package:vela_desktop/src/danmaku/danmu_search_service.dart';
import 'package:vela_desktop/src/danmaku/sidecar_process_lifecycle.dart';

void main() {
  for (final scenario in [
    'exact',
    'season',
    'movie',
    'subtitle',
    'short',
    'single',
    'remote',
    'year',
  ]) {
    test('alias barrier $scenario', () async {
      final server = (
        url: scenario == 'remote' ? 'https://example.org' : 'http://localhost',
        label: 'A',
      );
      final alias = Completer<http.Response>();
      final searched = Completer<void>();
      var episodes = 0;
      http.Response json(Object value) =>
          http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
      final client = MockClient((r) async {
        if (r.url.path.endsWith('/anime')) {
          if (r.url.queryParameters['keyword'] != '测试番剧') {
            searched.complete();
            return alias.future;
          }
          return json({
            'animes': [
              for (final i in [1, 2])
                {
                  'animeTitle':
                      '测试番剧(${scenario == 'year' ? 2020 + i : 2026})【TV动画】from feed${scenario == 'single' ? 1 : i}',
                  'episodeCount': scenario == 'short' ? 2 : 12,
                  'bangumiId': i,
                },
            ],
          });
        }
        episodes++;
        return json({
          'bangumi': {
            'episodes': [
              {
                'episodeId': int.parse(r.url.pathSegments.last),
                'episodeNumber': '3',
              },
            ],
          },
        });
      });
      final transport = DanmuApiTransport(client);
      final lifecycle = SidecarProcessLifecycle(
        primary: server.url,
        launcherPath: '',
        transport: transport,
        clock: DateTime.now,
        idleTimer: Timer.new,
        startProcess: null,
        probePort: null,
        resetBreaker: (_) {},
        clearBreakers: () {},
        closeClient: client.close,
      );
      addTearDown(lifecycle.dispose);
      const budget = Duration(seconds: 5);
      final policy = DanmuRequestPolicy(
        lifecycle: lifecycle,
        clock: DateTime.now,
        searchRequestTimeout: budget,
        searchDeadline: budget,
        matchRequestTimeout: budget,
        matchDeadline: budget,
        episodeRequestTimeout: budget,
        commentRequestTimeout: budget,
        circuitFailureThreshold: 1,
        circuitCooldown: budget,
      );
      final search = DanmuSearchService([server], transport, policy);
      final pending = search.resolveViaSearch(
        generation: policy.generation,
        titles: ['测试番剧', scenario == 'subtitle' ? '测试番剧：后篇' : 'Other'],
        expectedSeason: scenario == 'season' ? 2 : null,
        singleMovie: scenario == 'movie',
        episodeNumber: 3,
        startedAt: DateTime.now(),
        deadline: budget,
        episodeDeadline: budget,
      );
      await searched.future;
      if (scenario == 'exact') {
        final hits = await pending.timeout(const Duration(seconds: 1));
        expect(hits.map((h) => h.episodeId), [1, 2]);
        alias.complete(http.Response('', 500));
        await Future<void>.delayed(Duration.zero);
        expect(policy.endpointBreakerSnapshot(server).consecutiveFailures, 0);
      } else {
        await Future<void>.delayed(Duration.zero);
        expect(episodes, 0);
        alias.complete(json({'animes': <Object>[]}));
        await pending;
      }
    });
  }
}
