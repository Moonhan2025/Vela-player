import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

void main() {
  group('BangumiDiscoveryCache', () {
    late Directory tempDir;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('vela_discovery_cache_');
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('hits unexpired 6-hour cache without hitting network, forceRefresh bypasses it',
        () async {
      var now = DateTime.utc(2026, 10, 1, 12, 0, 0);
      var networkCalls = 0;
      final client = HttpBangumiSearchClient(
        baseUrl: 'https://api.bgm.tv',
        clock: () => now,
        client: MockClient((request) async {
          networkCalls++;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(<String, Object?>{
                'total': 1,
                'data': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 100 + networkCalls,
                    'name': 'Season Anime $networkCalls',
                    'name_cn': '当季新番 $networkCalls',
                    'type': 2,
                  },
                ],
              }),
            ),
            200,
            headers: const <String, String>{
              'content-type': 'application/json',
            },
          );
        }),
      );
      final cache = BangumiDiscoveryCache(
        directory: tempDir,
        clock: () => now,
      );
      final store = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        diskCache: cache,
      );

      final first = await store.refreshCurrentSeason(now: now);
      expect(first.isComplete, isTrue);
      expect(networkCalls, 1);
      expect(first.value?.items.single.nameCn, '当季新番 1');

      // Re-create a fresh in-memory store to verify disk cache hit within 6h.
      now = now.add(const Duration(hours: 5, minutes: 59));
      final secondStore = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        diskCache: cache,
      );
      final cached = await secondStore.refreshCurrentSeason(now: now);
      expect(cached.isComplete, isTrue);
      expect(networkCalls, 1);
      expect(cached.value?.items.single.nameCn, '当季新番 1');

      // Explicit forceRefresh fetches fresh data and updates disk cache.
      final refreshed = await secondStore.refreshCurrentSeason(
        now: now,
        forceRefresh: true,
      );
      expect(refreshed.isComplete, isTrue);
      expect(networkCalls, 2);
      expect(refreshed.value?.items.single.nameCn, '当季新番 2');
    });

    test('falls back to expired disk cache when network fails and supports clear()',
        () async {
      var now = DateTime.utc(2026, 10, 1, 12, 0, 0);
      var offline = false;
      final client = HttpBangumiSearchClient(
        baseUrl: 'https://api.bgm.tv',
        clock: () => now,
        client: MockClient((request) async {
          if (offline) {
            throw const SocketException('Network unreachable');
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode(<Map<String, Object?>>[
                <String, Object?>{
                  'weekday': <String, Object?>{
                    'id': 1,
                    'cn': '星期一',
                    'en': 'Mon',
                    'ja': '月',
                  },
                  'items': <Map<String, Object?>>[
                    <String, Object?>{
                      'id': 42,
                      'name': 'Calendar Show',
                      'name_cn': '周一新番',
                      'type': 2,
                    },
                  ],
                },
              ]),
            ),
            200,
            headers: const <String, String>{
              'content-type': 'application/json',
            },
          );
        }),
      );
      final cache = BangumiDiscoveryCache(
        directory: tempDir,
        clock: () => now,
      );
      final store = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        diskCache: cache,
      );

      final initial = await store.refreshCalendar();
      expect(initial.isComplete, isTrue);
      final statsBefore = await cache.stats();
      expect(statsBefore.entryCount, 1);
      expect(statsBefore.totalBytes, greaterThan(0));

      // Advance past 6-hour TTL and go offline with a fresh store instance.
      now = now.add(const Duration(hours: 7));
      offline = true;
      final offlineStore = BangumiDiscoveryStore(
        client: client,
        clock: () => now,
        diskCache: cache,
      );
      final degraded = await offlineStore.refreshCalendar();
      expect(degraded.status, BangumiFetchStatus.failed);
      expect(degraded.issue, BangumiFetchIssue.offline);
      expect(degraded.preservedPrevious, isTrue);
      expect(degraded.stale, isTrue);
      expect(degraded.value?.days.single.items.single.nameCn, '周一新番');

      await cache.clear();
      final statsAfter = await cache.stats();
      expect(statsAfter.entryCount, 0);
      expect(statsAfter.totalBytes, 0);
    });
  });
}
