import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';

http.Response _reply(Object body) => http.Response(jsonEncode(body), 200);

http.Response _calendar(int id) => _reply([
  {
    'weekday': {'id': 7},
    'items': [
      {'id': id, 'name': 'Sunday', 'type': 2},
    ],
  },
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DateTime now;
  setUp(() {
    final saved = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    addTearDown(() => VelaNetworkSettingsStore.instance = saved);
    now = DateTime(2023, 12, 31, 23, 59);
  });

  BangumiDiscoveryStore store(MockClient client, [BangumiDiscoveryCache? disk]) {
    final httpClient = HttpBangumiSearchClient(client: client, clock: () => now);
    addTearDown(httpClient.close);
    return BangumiDiscoveryStore(client: httpClient, clock: () => now, diskCache: disk);
  }

  test('page 65 evicts the cold key, offline fallback survives until scope changes', () async {
    final dir = await Directory.systemTemp.createTemp('discovery-scope-');
    addTearDown(() => dir.delete(recursive: true));
    final disk = BangumiDiscoveryCache(directory: dir, clock: () => now);
    var calls = 0;
    final catalog = store(MockClient((_) async {
      if (++calls > 65) return http.Response('', 503);
      return _reply({
        'total': 1,
        'data': [
          {'id': calls, 'name': 'Show $calls', 'type': 2},
        ],
      });
    }), disk);
    for (var i = 1; i <= 64; i++) {
      expect((await catalog.refreshSearchPage('key$i')).isComplete, isTrue);
    }
    final hot = catalog.readSearchPage('key1')!;
    expect((await catalog.refreshSearchPage('key65')).isComplete, isTrue);
    expect(calls, 65);
    expect(catalog.readSearchPage('key2'), isNull);
    expect(catalog.readSearchPage('key1'), same(hot));
    for (var i = 3; i <= 65; i++) {
      expect(catalog.readSearchPage('key$i'), isNotNull);
    }
    now = hot.expiresAt.add(const Duration(minutes: 1));
    final offline = await catalog.refreshSearchPage('key1', bypassCache: true);
    expect(calls, greaterThan(65));
    expect(offline.isComplete, isFalse);
    expect(offline.preservedPrevious, isTrue);
    expect(offline.stale, isTrue);
    expect(offline.snapshot, same(hot));
    final scope = catalog.scope;
    expect(await disk.clear(), isTrue);
    expect(catalog.scope, isNot(scope));
    for (var i = 1; i <= 65; i++) {
      expect(catalog.readSearchPage('key$i'), isNull);
    }
  });

  test('outer LRU bounds 128 mixed pages to 64 and promotes a read', () async {
    var calls = 0;
    final catalog = store(MockClient((_) async => _reply({
      'total': 1000,
      'data': [
        {'id': ++calls, 'name': 'Show $calls', 'type': 2},
      ],
    })));
    for (var i = 0; i < 128; i++) {
      if (i == 63 || i == 126) expect(catalog.readSearchPage('entry0'), isNotNull);
      final result = i.isEven
          ? await catalog.refreshSearchPage('entry$i')
          : await catalog.refreshIndex(limit: 1, offset: i, sort: 'score');
      expect(result.isComplete, isTrue);
    }
    expect(calls, 128);
    final retained = [for (var id = 1; id <= calls; id++) if (catalog.cachedSubject(id) != null) id];
    expect(retained, [1, for (var id = 66; id <= 128; id++) id]);
    expect(catalog.readSearchPage('entry2'), isNull);
    catalog.clearMemoryCache();
    expect(catalog.readSearchPage('entry0'), isNull);
    expect(catalog.cachedSubject(128), isNull);
  });

  test('Monday rejects Sunday calendar in memory and on disk even inside TTL', () async {
    final dir = await Directory.systemTemp.createTemp('calendar-');
    addTearDown(() => dir.delete(recursive: true));
    final disk = BangumiDiscoveryCache(directory: dir, clock: () => now);
    var calls = 0;
    MockClient network() => MockClient((_) async => ++calls == 1 ? _calendar(1) : http.Response('', 503));
    final catalog = store(network(), disk);
    expect((await catalog.refreshCalendar()).isComplete, isTrue);
    expect((await catalog.refreshCalendar()).preservedPrevious, isTrue);
    expect(calls, 1);
    now = DateTime(2024);
    final memory = catalog.readCalendar();
    final warm = await catalog.refreshCalendar();
    final cold = await store(network(), disk).refreshCalendar(forceRefresh: true);
    expect([memory, warm.value, cold.value], everyElement(isNull));
    expect(calls, greaterThanOrEqualTo(3));
  });

  test('a Sunday response landing on Monday cannot populate the new week', () async {
    final gate = Completer<http.Response>();
    final started = Completer<void>();
    final catalog = store(MockClient((_) {
      started.complete();
      return gate.future;
    }));
    final pending = catalog.refreshCalendar();
    await started.future;
    now = DateTime(2024);
    gate.complete(_calendar(9));
    expect((await pending).issue, BangumiFetchIssue.cancelled);
    expect(catalog.readCalendar(), isNull);
  });
}
