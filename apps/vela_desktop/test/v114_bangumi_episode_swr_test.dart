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
}
