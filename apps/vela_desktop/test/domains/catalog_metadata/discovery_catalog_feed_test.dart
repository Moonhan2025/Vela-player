import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/media/bangumi/discovery_filter_query.dart';
import 'package:vela_desktop/src/media/bangumi/subject_details.dart' show parseCandidate;
import 'package:vela_desktop/src/quality/network_settings.dart';
import 'package:vela_desktop/src/storage/index.dart';

http.Response _reply(Object value) => http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
http.Response _page(int id) => _reply({
  'total': 1,
  'data': [
    {'id': id, 'name': 'Show'},
  ],
});

class _LegacyRepository extends Fake implements LibraryM4Repository {}

class _FileProbe implements File {
  _FileProbe(this.file, this.onAsync, this.onSync);
  final File file;
  final void Function() onAsync, onSync;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    onAsync();
    return file.readAsString(encoding: encoding);
  }

  @override
  String readAsStringSync({Encoding encoding = utf8}) {
    onSync();
    return file.readAsStringSync(encoding: encoding);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected file access: ${invocation.memberName}');
}

Future<bool> _remoteClear(String path) => Isolate.run(() async {
  VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
  return BangumiDiscoveryCache(directory: Directory(path)).clear();
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late BangumiDiscoveryCache disk;
  setUp(() async {
    final saved = VelaNetworkSettingsStore.instance;
    VelaNetworkSettingsStore.instance = VelaNetworkSettingsStore(persistToDisk: false);
    dir = await Directory.systemTemp.createTemp();
    disk = BangumiDiscoveryCache(directory: dir);
    addTearDown(() async {
      VelaNetworkSettingsStore.instance = saved;
      await dir.delete(recursive: true);
    });
  });

  BangumiDiscoveryStore store(MockClient client) => BangumiDiscoveryStore(
    client: HttpBangumiSearchClient(client: client),
    diskCache: disk,
  );

  test('100 hot reads, coalesced directory samples, forced refresh and remote invalidation', () async {
    var calls = 0, reads = 0, sync = 0;
    final catalog = store(MockClient((_) async => _page(++calls)));
    expect((await catalog.refreshPopular()).value!.items.single.id, 1);
    final other = BangumiDiscoveryCache(directory: Directory('${dir.path}/.'));
    final marker = File('${dir.path}/.generation');
    await IOOverrides.runZoned(
      () async {
        for (var i = 0; i < 100; i++) {
          expect((await catalog.refreshPopular()).preservedPrevious, isTrue);
        }
        expect([calls, reads, sync], [1, 100, 0]);
        await Future.wait([for (var i = 0; i < 10; i++) (i.isEven ? other : disk).captureFeedStamp()]);
        expect([reads, sync], [101, 0]);
      },
      createFile: (path) {
        expect(path, endsWith('.generation'));
        return _FileProbe(marker, () => reads++, () => sync++);
      },
    );
    expect((await catalog.refreshPopular(forceRefresh: true)).value!.items.single.id, 2);
    expect(await _remoteClear(dir.path), isTrue);
    expect((await catalog.refreshPopular()).value!.items.single.id, 3);
  });

  test('missing, corrupt, externally fixed and locally clearing stamp', () async {
    final marker = File('${dir.path}/.generation');
    expect(await disk.captureFeedStamp(), 0);
    await marker.writeAsString('bad');
    expect(await disk.captureFeedStamp(), -1);
    await marker.writeAsString('42');
    expect(await disk.captureFeedStamp(), 42);
    final clearing = disk.clear();
    expect(await disk.captureFeedStamp(), -1);
    expect(await clearing, isTrue);
    expect(await disk.captureFeedStamp(), greaterThan(42));
    await marker.writeAsString('bad');
    final catalog = store(MockClient((_) async => _page(9)));
    expect((await catalog.refreshPopular()).value!.items.single.id, 9);
    expect(int.parse(await marker.readAsString()), greaterThan(42));
  });

  test('clear during asynchronous sample retires scope before sending HTTP', () async {
    var sent = 0;
    final catalog = store(MockClient((_) async => _page(++sent)));
    final pending = catalog.refreshPopular();
    final clear = disk.clear();
    expect((await pending).issue, BangumiFetchIssue.cancelled);
    expect(sent, 0);
    expect(await clear, isTrue);
  });

  for (final force in [true, false]) {
    test('late cold network result cannot overwrite remote clear force=$force', () async {
      final sent = Completer<void>();
      final response = Completer<http.Response>();
      final catalog = store(
        MockClient((_) {
          sent.complete();
          return response.future;
        }),
      );
      final pending = catalog.refreshPopular(forceRefresh: force);
      await sent.future;
      expect(await _remoteClear(dir.path), isTrue);
      response.complete(_page(1));
      expect((await pending).issue, BangumiFetchIssue.cancelled);
      expect(catalog.readPopular(), isNull);
      expect(await disk.readSubjectPage('popular:20:0'), isNull);
    });
  }

  test('season filtered first, middle and tail keep raw counts even from expired offline pages', () async {
    final now = DateTime.utc(2026, 12, 31);
    DateTime clock = now;
    disk = BangumiDiscoveryCache(directory: dir, clock: () => clock);
    final catalog = store(
      MockClient((request) async {
        final offset = int.parse(request.url.queryParameters['offset']!);
        return _reply({
          'total': 5,
          'data': [
            {'name': 'Skip', 'id': 5, 'eps': 0},
            if (offset < 4) null,
          ],
        });
      }),
    );
    for (final offset in [0, 2, 4]) {
      final result = await catalog.refreshCurrentSeason(now: now, limit: 2, offset: offset);
      expect(result.value!.items, isEmpty);
      expect(result.value!.searchRowCount, offset == 4 ? 1 : 2);
    }
    clock = now.add(const Duration(days: 1));
    final offline = BangumiDiscoveryStore(
      clock: () => clock,
      diskCache: disk,
      client: HttpBangumiSearchClient(client: MockClient((_) async => http.Response('', 503))),
    );
    for (final offset in [0, 2, 4]) {
      final result = await offline.refreshCurrentSeason(now: now, limit: 2, offset: offset);
      expect(result.stale, isTrue);
      expect(result.value!.searchRowCount, offset == 4 ? 1 : 2);
    }
  });

  test('A B AB neither, OR within groups, AND across groups, source and cache keys', () async {
    final terms = <String>[];
    final client = MockClient((request) async {
      terms.add(jsonDecode(request.body)['keyword'] as String);
      return _reply({
        'total': 8,
        'data': [
          for (var i = 1; i <= 4; i++)
            {
              'id': i,
              'name': 'Show $i',
              'platform': 'TV',
              'date': '2024-02-29',
              'end_date': '2024-04-01',
              'rating': {'score': i + 5, if (i < 4) 'rank': 14 - i},
              'tags': [
                if (i.isOdd) {'name': 'A'},
                if (i == 2 || i == 3) 'B',
              ],
            },
        ],
      });
    });
    final catalog = store(client);
    Future<List<int>> ids(
      List<List<String>> groups, {
      String keyword = '',
      String sort = 'default',
      int offset = 0,
    }) async {
      final result = await catalog.refreshIndex(
        keyword: keyword,
        tagGroups: groups,
        sort: sort,
        offset: offset,
      );
      expect(result.value!.searchRowCount, 4);
      return result.value!.items.map((e) => e.id).toList();
    }

    expect(
      await ids([
        ['A', 'B'],
      ], keyword: '  '),
      [1, 2, 3],
    );
    expect(
      await ids([
        [' b ', 'A', 'a'],
      ]),
      [1, 2, 3],
    );
    expect(terms, ['']);
    expect(
      await ids([
        ['A'],
        ['B'],
      ]),
      [3],
    );
    expect(
      await ids([
        ['A', 'B'],
      ], sort: 'rank'),
      [3, 2, 1],
    );
    expect(await ids([], sort: 'rank'), [3, 2, 1, 4]);
    expect(await ids([], sort: 'score'), [4, 3, 2, 1]);
    expect(await ids([], sort: 'score', offset: 4), [4, 3, 2, 1]);
    expect(
      await ids([
        ['A', 'B'],
      ], keyword: ' text '),
      [1, 2, 3],
    );
    expect(terms, ['', '', '', '', '', '', 'text']);
    final filtered = await catalog.refreshIndex(
      minScore: 8,
      platform: ' tv ',
      from: DateTime(2024, 2, 29),
      until: DateTime(2024, 3, 1),
    );
    expect(filtered.value!.items.map((e) => e.id), [3, 4]);
    expect(filtered.value!.items.last.discoveryRank, isNull);
    final cached = await store(client).refreshIndex(
      minScore: 8,
      platform: 'TV',
      from: DateTime.utc(2024, 2, 29),
      until: DateTime.utc(2024, 3, 1),
    );
    expect(cached.preservedPrevious, isTrue);
    expect(cached.value!.items.first.overlapsQuarter(DateTime(2024, 4)), isTrue);
    expect(cached.value!.items.first.discoveryTags, {'a', 'b'});
    expect((await catalog.refreshSearchPage('  ')).issue, BangumiFetchIssue.invalidArgument);
  });

  test('policy and page size isolate keys, partial pages keep their filters and raw size', () {
    DiscoveryFilterQuery filter(String policy, int limit) => DiscoveryFilterQuery(
      keyword: '', tagGroups: const [['A']], from: null, until: null, minScore: null,
      platform: null, sort: 'default', limit: limit, offset: 0, policy: policy,
    );
    final first = filter('a', 20);
    expect({first.key, filter('b', 20).key, filter('a', 10).key}, hasLength(3));
    final page = first.project(const BangumiSubjectPage(
      items: [BangumiSubjectCandidate(id: 1, name: 'unknown', nameCn: '')],
      total: 100, offset: 0, limit: 20, searchRowCount: 20,
      status: BangumiFetchStatus.partial, issue: BangumiFetchIssue.missingPage,
    ));
    expect(page.items, isEmpty);
    expect(page.status, BangumiFetchStatus.partial);
    expect(page.searchRowCount, 20);
  });

  test('offline failure may not revive a remotely cleared memory page', () async {
    final sent = Completer<void>();
    final response = Completer<http.Response>();
    var first = true;
    final catalog = store(MockClient((_) async {
      if (first) {
        first = false;
        return _page(1);
      }
      sent.complete();
      return response.future;
    }));
    expect((await catalog.refreshPopular()).isComplete, isTrue);
    final pending = catalog.refreshPopular(forceRefresh: true);
    await sent.future;
    expect(await _remoteClear(dir.path), isTrue);
    response.complete(http.Response('', 503));
    final result = await pending;
    expect(result.issue, BangumiFetchIssue.cancelled);
    expect(result.value, isNull);
  });

  test('reliable interval only and cross-year civil week includes dated specials', () {
    bool? hit(String? end) =>
        parseCandidate({'id': 1, 'name': 'Test', 'date': '2026-10-31', 'eps': 20, 'end_date': end})!
            .overlapsQuarter(DateTime(2027));
    expect(hit('2027-01-01'), isTrue);
    expect(hit('2026-12-31'), isFalse);
    for (final value in [null, '2026-02-29', '2026-09-01']) {
      expect(hit(value), isNull);
    }
    final episodes = BangumiEpisodeCatalog(
      subjectId: 1,
      status: BangumiFetchStatus.partial,
      issue: BangumiFetchIssue.missingPage,
      episodes: [
        for (final n in [-1, 0, 6, 7, 8])
          BangumiEpisodeEntry(
            externalId: n + 2,
            type: n == 6 ? 1 : 0,
            rawSort: 1,
            displayNumber: '1',
            order: n + 2,
            title: 'ep',
            airDate: n == 8 ? null : DateTime.utc(2026, 12, 28 + n),
          ),
      ],
    );
    expect(episodes.episodesInWeek(DateTime(2027)).map((e) => e.externalId), [2, 8]);
  });

  test('only a previously aligned still for this subject, season and episode is eligible', () async {
    final file = await File('${dir.path}/items.json').writeAsString(
      jsonEncode({
        'items': [
          {
            'type': 'movie',
            'title': 'Old',
            'sites': [
              {'site': 'bangumi', 'id': 2},
              {'site': 'mal', 'id': '290'},
            ],
          },
        ],
      }),
    );
    var calls = 0;
    final client = HttpBangumiSearchClient(
      fallback: BangumiDataFallbackClient(cache: file),
      client: MockClient((_) async {
        calls++;
        return _reply({
          'mappings': {'mal_id': 290},
          'episodes': {
            '1': {
              'image': 'https://images.example/1',
              'seasonNumber': 2,
              'episodeNumber': 1,
              'airDate': '2026-01-01',
            },
          },
        });
      }),
    );
    final aligned = await client.fetchEpisodeStills(
      2,
      seasonNumber: 2,
      episodeCount: 1,
      catalogComplete: true,
      airDates: {1: DateTime.utc(2026)},
    );
    String? pick(int id, int season, int episode, Map<int, String> rows) => BangumiSubjectCandidate(
      id: id,
      name: 'A',
      nameCn: '',
      coverUrl: 'cover',
    ).discoveryImageFor(season: season, episode: episode, aligned: rows);
    expect(pick(2, 2, 1, aligned), 'https://images.example/1');
    expect(pick(1, 2, 1, aligned), 'cover');
    expect(pick(2, 1, 1, aligned), 'cover');
    expect(pick(2, 2, 2, aligned), 'cover');
    expect(pick(2, 2, 1, Map.of(aligned)), 'cover');
    expect(calls, 1);
  });

  test('W2C adapter rejects legacy repositories and forwards opaque cursors unchanged when injected', () async {
    final repository = await SqliteLibraryRepository.open(VelaDataDir.resolve({'LOCALAPPDATA': dir.path}));
    addTearDown(repository.close);
    final client = HttpBangumiSearchClient(client: MockClient((_) async => _page(1)));
    expect(BangumiDiscoveryStore(client: client).supportsFavoritesPage(_LegacyRepository()), isFalse);
    final catalog = BangumiDiscoveryStore(
      client: client,
      favoritePageReader: (repo, {cursor, required limit}) async {
        expect(repo, same(repository));
        expect(cursor, 'opaque');
        expect(limit, 20);
        return (items: const <StreamFavorite>[], nextCursor: null, invalidated: true);
      },
    );
    expect(catalog.supportsFavoritesPage(repository), isTrue);
    expect((await catalog.queryFavoritesPage(repository: repository, cursor: 'opaque')).invalidated, isTrue);
  });
}
