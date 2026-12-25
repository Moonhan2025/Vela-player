import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';

http.Response _json(Object body, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: const <String, String>{'content-type': 'application/json'},
);

Map<String, Object?> _ep(int id, {int type = 0, num sort = 1, String name = 'ep', String nameCn = ''}) =>
    <String, Object?>{'id': id, 'type': type, 'sort': sort, 'name': name, 'name_cn': nameCn};

void main() {
  group('episode catalog resilience', () {
    test('B6-R09/R11 P1 pages start at zero, retain fractional and duplicate sorts', () async {
      final log = <Uri>[];
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            log.add(r.url);
            if (log.length == 1) return http.Response('', 502);
            final offset = int.parse(r.url.queryParameters['offset']!);
            return _json({
              'total': 4,
              'data': [
                for (var i = offset; i < offset + 2; i++)
                  {
                    'id': 1027 + i,
                    'subjectID': 12,
                    'sort': [0, 1, 1.5, 1.5][i],
                    'type': i == 3 ? 1 : 0,
                    'disc': 0,
                    'name': 'Original',
                    'nameCN': '译名$i',
                    'duration': '24m',
                    'airdate': '2002-04-03',
                  },
              ],
            });
          }),
        ),
      );
      final result = await store.refreshEpisodeCatalog(12, pageSize: 2);
      expect(log.skip(1).map((u) => u.host), ['next.bgm.tv', 'next.bgm.tv']);
      expect(log.skip(1).map((u) => u.queryParameters['offset']), ['0', '2']);
      expect(result.value?.episodes.map((e) => e.rawSort), [0, 1, 1.5, 1.5]);
      expect(store.readEpisodeCatalog(12)?.value.episodes.last.title, '译名3');
    });

    testWidgets('B6-R02 P1 wins only at 4500ms and ignores late primary', (tester) async {
      final slow = Completer<http.Response>();
      final uris = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          uris.add(r.url);
          if (uris.length == 1) return slow.future;
          return _json({
            'total': 1,
            'data': [
              {..._ep(1027, sort: 13), 'ep': 1, 'subjectID': 12, 'nameCN': '译名'},
            ],
          });
        }),
      );
      BangumiEpisodeCatalog? value;
      unawaited(
        client.fetchEpisodeCatalog(12).then((v) {
          value = v;
        }),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 4499));
      expect(uris, hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      final winner = value;
      slow.complete(_json({'total': 0, 'data': <Object>[]}));
      await tester.pump();
      expect(uris.last.toString(), 'https://next.bgm.tv/p1/subjects/12/episodes?limit=100&offset=0');
      expect(winner?.episodes.single.title, '译名');
      expect(winner?.episodes.single.rawSort, 13);
    });
    for (final code in [400, 401, 403, 429, 503]) {
      test('B6-R04 HTTP $code fallback policy', () async {
        final uris = <Uri>[];
        final client = HttpBangumiSearchClient(
          client: MockClient((r) async {
            uris.add(r.url);
            if (uris.length == 1) return http.Response('', code);
            if (uris.length == 2) {
              return _json({
                'total': 1,
                'data': [
                  {..._ep(2), 'subjectID': 13},
                ],
              });
            }
            return _json({
              'id': 12,
              'eps': [_ep(4, type: 1)],
            });
          }),
        );
        final result = await client.fetchEpisodeCatalog(12);
        expect(uris, hasLength(code == 503 ? 3 : 1));
        if (code == 503) {
          expect(uris.last.path, '/subject/12/ep');
          expect(result.episodes.single.type, 1);
        } else {
          expect(result.httpStatus, code);
        }
      });
    }
    test('B6-R10 titles omit specials', () async {
      final client = HttpBangumiSearchClient(
        client: MockClient(
          (_) async => _json({
            'total': 2,
            'data': [_ep(1), _ep(2, type: 1)],
          }),
        ),
      );
      expect(await client.episodeTitles(12), {1: 'ep'});
    });

    test('B6-R05 malformed P1 later page never mixed with legacy', () async {
      final paths = <Uri>[];
      final client = HttpBangumiSearchClient(
        client: MockClient((r) async {
          paths.add(r.url);
          if (paths.length == 1) return http.Response('', 503);
          if (paths.length == 2) {
            return _json({
              'total': 2,
              'data': [
                {..._ep(33), 'subjectID': 12},
              ],
            });
          }
          if (paths.length == 3) {
            return _json({
              'total': 2,
              'data': [
                {..._ep(44), 'subjectID': 13},
              ],
            });
          }
          return _json({
            'id': 12,
            'eps': [_ep(55)],
          });
        }),
      );
      final result = await client.fetchEpisodeCatalog(12, pageSize: 1, knownCount: 3);
      expect(paths[2].queryParameters['offset'], '1');
      expect(result.isPartial, isTrue);
      expect(result.episodes.single.externalId, 55);
    });
    test('B6-R08 subscriber cancellation leaves shared request alive', () async {
      final arrived = Completer<void>();
      final gate = Completer<void>();
      final abort = Completer<void>();
      var calls = 0;
      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            if (++calls == 1) arrived.complete();
            await gate.future;
            return _json({
              'total': 1,
              'data': [_ep(99)],
            });
          }),
        ),
      );
      final a = store.refreshEpisodeCatalog(12, abortTrigger: abort.future);
      final b = store.refreshEpisodeCatalog(12);
      await arrived.future;
      abort.complete();
      expect((await a).issue, BangumiFetchIssue.cancelled);
      gate.complete();
      expect((await b).value?.episodes.single.externalId, 99);
      expect(calls, 1);
    });
    test('B6-R06 transport diagnostics and real status win', () async {
      for (final kind in ['timeout', 'offline', '503']) {
        var calls = 0;
        final client = HttpBangumiSearchClient(
          client: MockClient((r) async {
            calls++;
            if (kind == '503' && calls == 1) return http.Response('', 503);
            if (kind == 'offline') throw http.ClientException('dns');
            throw TimeoutException('timeout');
          }),
        );
        final result = await client.fetchEpisodeCatalog(12);
        expect(result.issue?.name, kind == '503' ? 'httpError' : kind);
        expect(result.httpStatus, kind == '503' ? 503 : null);
        expect(calls, 3);
      }
    });
  });

  group('episode catalog swr cache', () {
    test('B6-C06 partial and empty responses never replace complete disk rows', () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      var total = 1;
      final store = BangumiDiscoveryStore(
        diskCache: BangumiDiscoveryCache(directory: dir),
        client: HttpBangumiSearchClient(
          client: MockClient(
            (r) async => _json({
              'total': total,
              'data': [if (total > 0) _ep(total + 10)],
            }),
          ),
        ),
      );
      await store.refreshEpisodeCatalog(12);
      for (total in [4, 0]) {
        final result = await store.refreshEpisodeCatalog(12);
        expect(result.preservedPrevious, isTrue);
        store.clearMemoryCache();
        expect((await store.readCachedEpisodeCatalog(12))?.value.episodes.single.externalId, 11);
      }
    });
    test('B6-C01 persist, isolate, preserve, expire and reject corruption', () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      var now = DateTime.utc(2026);
      var fail = false;
      BangumiDiscoveryStore store([String? base]) => BangumiDiscoveryStore(
        clock: () => now,
        diskCache: BangumiDiscoveryCache(directory: dir, clock: () => now),
        client: HttpBangumiSearchClient(
          baseUrl: base,
          client: MockClient((_) async {
            if (fail) throw TimeoutException('slow');
            return _json({
              'total': 1,
              'data': [_ep(7)],
            });
          }),
        ),
      );
      await store().refreshEpisodeCatalog(12);
      final file = dir.listSync().whereType<File>().single;
      expect(file.path, contains('ep-v1-'));
      Future<BangumiDiscoverySnapshot<BangumiEpisodeCatalog>?> cached(BangumiDiscoveryStore s) =>
          s.readCachedEpisodeCatalog(12);
      expect(await cached(store('https://api.bgm.tv')), isNull);
      now = now.add(const Duration(hours: 7));
      fail = true;
      expect((await cached(store()))!.value.episodes.single.externalId, 7);
      final result = await store().refreshEpisodeCatalog(12);
      expect(result.stale, isTrue);
      expect(result.snapshot?.fetchedAt, DateTime.utc(2026));
      now = now.add(const Duration(days: 30));
      expect(await cached(store()), isNull);
      now = DateTime.utc(2026);
      final valid = jsonDecode(await file.readAsString()) as Map;
      for (final invalid in [
        '{',
        jsonEncode({...valid, 'subjectId': 13}),
        jsonEncode({...valid, 'cachedAt': '2026-02-30T00:00:00.000Z'}),
        jsonEncode({...valid, 'sourcePolicyHash': 'other'}),
        jsonEncode({...valid, 'total': 2}),
        ' ' * (1024 * 1024 + 1),
      ]) {
        await file.writeAsString(invalid);
        expect(await cached(store()), isNull);
      }
    });

    test('B6-C08 late response after clear cannot resurrect disk or memory', () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final cache = BangumiDiscoveryCache(directory: dir);
      final sent = Completer<void>();
      final gate = Completer<void>();
      final store = BangumiDiscoveryStore(
        diskCache: cache,
        client: HttpBangumiSearchClient(
          client: MockClient((r) async {
            sent.complete();
            await gate.future;
            return _json({
              'total': 1,
              'data': [_ep(8)],
            });
          }),
        ),
      );
      final result = store.refreshEpisodeCatalog(12);
      await sent.future;
      await cache.clear();
      gate.complete();
      expect((await result).issue, BangumiFetchIssue.cancelled);
      expect(await store.readCachedEpisodeCatalog(12), isNull);
      expect((await cache.stats()).entryCount, 0);
    });
    test('B6-C07 257th catalog evicts oldest, explicit refresh bypasses disk', () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      var now = DateTime.now().toUtc();
      var calls = 0;
      final store = BangumiDiscoveryStore(
        clock: () => now,
        diskCache: BangumiDiscoveryCache(directory: dir, clock: () => now),
        client: HttpBangumiSearchClient(
          client: MockClient(
            (r) async => _json({
              'total': 1,
              'data': [_ep(++calls)],
            }),
          ),
        ),
      );
      for (var id = 1; id <= 257; id++) {
        await store.refreshEpisodeCatalog(id);
        now = now.add(const Duration(seconds: 1));
      }
      expect((await store.diskCache!.stats()).entryCount, 256);
      store.clearMemoryCache();
      expect(await store.readCachedEpisodeCatalog(1), isNull);
      expect((await store.readCachedEpisodeCatalog(257))?.value.episodes.single.externalId, 257);
      expect((await store.refreshEpisodeCatalog(257)).value?.episodes.single.externalId, 258);
    });
  });
}
