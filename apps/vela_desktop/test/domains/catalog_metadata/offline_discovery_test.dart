import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';

void main() {
  late File file;
  final now = DateTime(2026, 12, 30);
  final next = DateTime(2027, 1, 1);
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('local_discovery_');
    file = File.fromUri(dir.uri.resolve('schedule.json'));
    final previous = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(
      initial: const VelaNetworkSettings(),
      persistToDisk: false,
    );
    addTearDown(() {
      VelaNetworkSettingsStore.instance = previous;
      dir.deleteSync(recursive: true);
    });
  });

  test('empty profile indexes real aliases without waiting for the web', () async {
    final snapshot = await IOOverrides.runZoned(
      BangumiDataFallbackClient.shared.offlineSnapshot,
      createFile: (_) => file,
    );
    expect(snapshot.subjects[412008]?.nameCn, '转生成为魔剑 第二季');
    expect(snapshot.catalog.index.lookup('转生就是剑 第二季').single.id, 412008);
    expect(snapshot.subjects[707262]?.name, 'SEKIRO: NO DEFEAT');
    expect(snapshot.catalog.alignments, isEmpty);
    expect(file.existsSync(), isFalse);
  });

  test('a late result for a different quarter cannot overwrite the file', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var calls = 0;
    final source = BangumiDataFallbackClient(
      cache: file,
      download: () async {
        final old = calls++ == 0;
        if (old) {
          started.complete();
          await release.future;
        }
        return utf8.encode(jsonEncode({
          'items': [
            {
              'type': 'tv',
              'title': old ? 'Autumn' : 'Winter',
              'begin': old ? '2026-10-05' : '2027-01-01',
              'sites': [{'site': 'bangumi', 'id': old ? '111' : '222'}],
            },
          ],
        }));
      },
    );
    final old = source.load(now: now);
    await started.future;
    expect((await source.load(now: next)).single.subject.id, 222);
    final saved = file.readAsBytesSync();
    final revision = source.catalogRevision;
    release.complete();
    expect(await old, isEmpty);
    expect(file.readAsBytesSync(), saved);
    expect(source.catalogRevision, revision);
    expect((await source.offlineSubjects()).keys, [222]);
  });

  BangumiDiscoveryStore isolated({
    BangumiDataFallbackClient? fallback,
    http.Client? client,
    BangumiDiscoveryCache? disk,
  }) => BangumiDiscoveryStore(
    clock: () => now,
    diskCache: disk,
    client: HttpBangumiSearchClient(
      client: client ?? MockClient((_) async => fail('unexpected network')),
      fallback: fallback ?? BangumiDataFallbackClient(
        cache: file,
        bundled: true,
        download: () async => fail('unexpected CDN'),
      ),
    ),
  );

  test('release subset has only real minimal fields and stable aliases', () async {
    final store = isolated();
    final watch = Stopwatch()..start();
    final page = (await store.localDiscovery(limit: 200))!;
    watch.stop();
    printOnFailure('cold local discovery took ${watch.elapsedMicroseconds} us');
    expect(page.source, contains('bangumi-data 0.3.242'));
    expect(page.source, contains('CC BY 4.0'));
    expect(page.updatedAt, DateTime.utc(2026, 12, 25, 9, 57, 22));
    expect(page.page!.items.map((e) => e.id).toSet(), hasLength(121));
    for (final item in page.page!.items) {
      expect(item.id, greaterThan(0));
      expect(item.name, isNotEmpty);
      expect(item.nameCn, isNotEmpty);
      expect(item.seriesAirDate, isNotNull);
      expect([item.coverUrl, item.score, item.episodeCount, item.rank], everyElement(isNull));
      expect(item.discoveryPlatform, anyOf('tv', 'web'));
    }
    final aliases = await store.localDiscovery(keyword: '隻狼：永不擊敗');
    expect(aliases!.page!.items.single.id, 707262);
    expect(await store.localDiscovery(popular: true), isNull);
    expect(await store.localDiscovery(season: DateTime(2026, 8)), isNull);
    expect(file.existsSync(), isFalse);
  });

  test('filter locally before slicing and never invent tags or scores', () async {
    final store = isolated();
    final q4 = (await store.localDiscovery(season: now, limit: 200))!.page!;
    final q1 = (await store.localDiscovery(season: next, limit: 200))!.page!;
    expect(q4.total, 66);
    expect(q1.total, 55);
    final filter = (await store.localDiscovery(
      from: DateTime(2027), until: DateTime(2027, 4), limit: 5, offset: 5,
    ))!.page!;
    expect(filter.total, q1.total);
    expect(filter.items.map((i) => i.id), q1.items.skip(5).take(5).map((i) => i.id));
    expect((await store.localDiscovery(minScore: 1))!.page!.items, isEmpty);
    expect((await store.localDiscovery(tagGroups: const [['drama']]))!.page!.items, isEmpty);
  });

  test('cross-year calendar only shows this week and known schedules', () async {
    final store = isolated();
    final week = (await store.localDiscovery(week: now))!.calendar!;
    final ids = week.days.expand((day) => day.items).map((e) => e.id);
    expect(ids, containsAll([567936, 627283]));
    expect(ids, isNot(contains(707262)));
    expect(await store.localDiscovery(week: DateTime(2027, 4, 19)), isNull);
    expect(await store.localDiscovery(week: DateTime(2026, 9, 7)), isNull);
  });

  test('local read finishes before either blocked service is released', () async {
    final primary = Completer<http.Response>();
    final release = Completer<void>();
    final web = Completer<void>(), cdn = Completer<void>();
    final fallback = BangumiDataFallbackClient(
      cache: file, bundled: true, download: () async {
        cdn.complete();
        await release.future;
        throw TimeoutException('offline');
      },
    );
    final store = isolated(
      fallback: fallback,
      client: MockClient((_) async {
        if (!web.isCompleted) web.complete();
        return primary.future;
      }),
    );
    final request = store.refreshCurrentSeason();
    final rows = fallback.load(now: now);
    await Future.wait([cdn.future, web.future]);
    try {
      expect((await rows).length, 66);
      expect((await store.localDiscovery(season: now))!.page!.items, isNotEmpty);
      expect((await store.localDiscovery(keyword: '转生就是剑 第二季'))!.page!.items.single.id, 412008);
      expect(store.readCurrentSeason(), isNull);
    } finally {
      release.complete();
      primary.complete(http.Response('', 503));
    }
    expect((await request).isComplete, isFalse);
    expect(file.existsSync(), isFalse);
  });

  test('custom policy cannot leak into official CDN or inherited archive', () async {
    await VelaNetworkSettingsStore.instance.update(
      const VelaNetworkSettings(bangumiBaseUrl: 'https://metadata.invalid'),
    );
    var calls = 0;
    final fallback = BangumiDataFallbackClient(
      cache: file, bundled: true,
      download: () async {
        calls++;
        return utf8.encode('{}');
      },
    );
    expect(await isolated(fallback: fallback).localDiscovery(season: now), isNull);
    expect(await fallback.load(now: now), isEmpty);
    expect(await fallback.offlineSubjects(), isEmpty);
    expect(calls, 0);
    expect(file.existsSync(), isFalse);
  });

  String feed({String date = '2026-11-02', String id = '900001', String title = 'One'}) =>
      jsonEncode({'items': [
        {
          'type': 'tv',
          'begin': date,
          'title': title,
          'sites': [{'site': 'bangumi', 'id': id}],
        },
      ]});

  test('unreadable JSON cannot suppress the release subset', () async {
    file.writeAsStringSync('{');
    final store = isolated();
    expect((await store.localDiscovery(season: now))!.page!.total, 66);
    expect(file.readAsStringSync(), '{');
  });

  test('a matching valid cache augments the release, bad IDs do not', () async {
    file.writeAsStringSync(feed());
    file.setLastModifiedSync(now);
    final store = isolated();
    expect((await store.localDiscovery(season: now))!.page!.total, 67);
    final page = await store.localDiscovery(keyword: 'One');
    expect(page!.page!.items.map((e) => e.id), contains(900001));
    file.writeAsStringSync(feed(id: '0900001'));
    expect((await store.localDiscovery(season: now))!.page!.total, 66);
  });

  for (final invalid in ['{}', '{"items":[]}', 'malformed',
      feed(date: '2027-02-31'), feed(date: '2027-01-01', id: '0001'), feed(date: '2027-01-01', title: '  '), feed(date: '2026-07-01')]) {
    test('invalid or out-of-scope update preserves last good bytes $invalid', () async {
      final saved = feed(date: '2026-10-05');
      file.writeAsStringSync(saved);
      final before = file.readAsBytesSync();
      final source = BangumiDataFallbackClient(
        cache: file, download: () async => utf8.encode(invalid),
      );
      expect(await source.load(now: next), isEmpty);
      expect(file.readAsBytesSync(), before);
      expect(source.catalogRevision, 0);
    });
  }

  test('cancel before commit leaves no cache or new revision', () async {
    final started = Completer<void>(), release = Completer<void>(), abort = Completer<void>();
    final source = BangumiDataFallbackClient(
      cache: file,
      download: () async {
        started.complete();
        await release.future;
        return utf8.encode(feed());
      },
    );
    final flight = source.load(now: now, abortTrigger: abort.future);
    await started.future;
    abort.complete();
    release.complete();
    expect(await flight, isEmpty);
    expect(source.catalogRevision, 0);
    expect(file.existsSync(), isFalse);
  });

  test('write failure never publishes a new catalog revision', () async {
    file.writeAsStringSync('not a directory');
    final source = BangumiDataFallbackClient(
      cache: File('${file.path}/unwritable.json'),
      download: () async => utf8.encode(feed()),
    );
    expect(await source.load(now: now), isEmpty);
    expect(source.diagnostic, contains('写入失败'));
    expect(source.catalogRevision, 0);
    expect(file.readAsStringSync(), 'not a directory');
  });

  test('ranked rows come only from a matching dated cache', () async {
    final disk = BangumiDiscoveryCache(directory: file.parent, clock: () => now);
    final store = isolated(disk: disk);
    expect(await store.localDiscovery(popular: true), isNull);
    await disk.writeSubjectPage('popular:20:0', const BangumiSubjectPage(
      items: [BangumiSubjectCandidate(id: 111, name: 'Archive', nameCn: '', rank: 2)],
      offset: 0, total: 1, limit: 20, status: BangumiFetchStatus.complete, issue: null,
    ));
    final result = (await store.localDiscovery(popular: true))!;
    expect(result.page!.items.single.discoveryRank, 2);
    expect(result.source, 'Bangumi 缓存');
    expect(result.updatedAt, now);
    expect(await store.localDiscovery(popular: true, offset: 20), isNull);
  });

  test('a legitimate empty primary response stays distinct from outages', () async {
    final store = isolated(client: MockClient((_) async => http.Response('{"total":0,"data":[]}', 200)));
    final result = await store.refreshIndex(keyword: 'zzz-unmatched');
    expect(result.status, BangumiFetchStatus.complete);
    expect(result.issue, isNull);
    expect(result.value!.items, isEmpty);
    expect((await store.localDiscovery(season: now))!.page!.items, isNotEmpty);
  });

  test('same-quarter readers share work and may cancel independently', () async {
    final started = Completer<void>(), release = Completer<void>(), abort = Completer<void>();
    var calls = 0;
    final source = BangumiDataFallbackClient(
      cache: file,
      download: () async {
        calls++;
        started.complete();
        await release.future;
        return utf8.encode(feed());
      },
    );
    final a = source.load(now: now, abortTrigger: abort.future);
    await started.future;
    final b = source.load(now: now);
    abort.complete();
    release.complete();
    expect(await a, isEmpty);
    expect((await b).single.subject.id, 900001);
    expect(calls, 1);
    expect(source.catalogRevision, 1);
    expect((await source.offlineSubjects()).keys, [900001]);
  });

  test('late successful refresh updates one complete revision and survives restart', () async {
    final release = Completer<void>();
    final source = BangumiDataFallbackClient(
      cache: file, bundled: true,
      download: () async {
        await release.future;
        return utf8.encode(feed());
      },
    );
    final after = source.catalogChanges.first;
    expect((await source.load(now: now)).length, 66);
    expect(file.existsSync(), isFalse);
    release.complete();
    await after;
    expect(source.catalogRevision, 1);
    expect((await source.offlineSubjects()).keys, contains(900001));
    final reboot = BangumiDataFallbackClient(cache: file, bundled: true);
    final snapshot = await reboot.offlineSnapshot();
    expect(snapshot.catalog.index.lookup('One').single.id, 900001);
    expect(snapshot.subjects.keys, containsAll([900001, 412008, 707262]));
  });

  test('CDN rate limit blocks immediate retries without touching the cache', () async {
    var calls = 0;
    final source = BangumiDataFallbackClient(
      cache: file,
      download: () async {
        calls++;
        throw const HttpException('HTTP 429');
      },
    );
    expect(await source.load(now: now), isEmpty);
    expect(await source.load(now: next), isEmpty);
    expect(calls, 1);
    expect(source.diagnostic, contains('429'));
    expect(source.catalogRevision, 0);
    expect(file.existsSync(), isFalse);
  });
}
