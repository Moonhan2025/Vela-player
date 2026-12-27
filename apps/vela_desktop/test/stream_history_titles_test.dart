import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_discovery/history_titles.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_data_fallback_client.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';

const samples = {
  148099: ('刀剑神域：序列之争', '刀剑神域 序列之争', 748914),
  160209: ('你的名字。', '你的名字', 658319),
  568244: ('药屋少女的呢喃 第三季', '最后一册', 1738550),
  630160: ('黑暗召唤师在地下恋爱中', '黑暗召唤师与顽固神官', 1751629),
  51: ('CLANNAD', '在那落樱缤纷的坡道上', 92),
};

RecentWatchEntry recent(
  int id, {
  int? episode,
  String? title,
  bool rejected = false,
  int position = 40,
}) {
  final key = 'bangumi:$id:ep:${episode ?? samples[id]?.$3 ?? 1}';
  return RecentWatchEntry(
    locator: encodeStreamRecentLocator(LogicalEpisodeKey('bangumi:$id', key)),
    episodeKey: key,
    displayTitle: samples[id]?.$2 ?? 'episode',
    bangumiChineseTitle: title,
    episodeNumber: id == 568244 ? 52 : 1,
    bangumiSubjectId: title == null ? null : id,
    rejectedBangumiSubjectId: rejected ? id : null,
    failureReason: rejected ? 'no_confident_bangumi_match' : null,
    nextRetryAt: rejected ? DateTime.utc(2030) : null,
    retryCount: rejected ? 2 : 0,
    lastOpenedAt: DateTime.utc(2026, 12, 19, 12, 0, position),
    lastPosition: Duration(seconds: position),
    duration: const Duration(minutes: 24),
    thumbnailKey: 'thumb-$id',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late BangumiDiscoveryCache discovery;
  late BangumiDataFallbackClient offline;
  late LocalWatchHistoryStore store;
  late StreamHistoryTitles resolver;
  late HttpBangumiSearchClient client;
  late Future<http.Response> Function(http.Request) respond;
  late int calls;
  late Completer<void> recovered;
  late Completer<void> requested;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela_r7a_');
    discovery = BangumiDiscoveryCache(
      directory: Directory('${dir.path}/cache'),
    );
    offline = BangumiDataFallbackClient(
      cache: File('${dir.path}/data.json'),
      download: () async {
        calls++;
        throw StateError('unexpected download');
      },
    );
    store = LocalWatchHistoryStore(persistToDisk: false);
    recovered = Completer<void>();
    requested = Completer<void>();
    calls = 0;
    respond = (request) async => http.Response('', 404);
    client = HttpBangumiSearchClient(
      client: MockClient((r) async {
        calls++;
        if (!requested.isCompleted) requested.complete();
        return respond(r);
      }),
    );
    resolver = StreamHistoryTitles(
      store,
      discovery: discovery,
      offline: offline,
      client: client,
    );
  });
  tearDown(() async {
    resolver.dispose();
    client.close();
    await dir.delete(recursive: true);
  });
  Future<void> run({
    List<StreamFavorite> favorites = const [],
    List<LibrarySeriesRecord> library = const [],
  }) async {
    await resolver.restore(
      favorites: favorites,
      library: library,
      onRecovered: (_) {
        if (!recovered.isCompleted) recovered.complete();
      },
    );
  }

  Future<void> seed() async {
    final data = Platform.environment['VELA_R7A_OFFLINE_DATA'];
    if (data != null) {
      await File(data).copy(offline.cache!.path);
      return;
    }
    await offline.cache!.writeAsString(
      jsonEncode({
        'items': [
          for (final row in samples.entries)
            {
              'title': 'original ${row.key}',
              'type': row.key == 148099 || row.key == 160209 ? 'movie' : 'tv',
              'begin': '2007-10-01',
              'titleTranslate': {
                'zh-Hans': [row.value.$1],
              },
              'sites': [
                {'site': 'other', 'id': '51'},
                {'site': 'bangumi', 'id': '${row.key}'},
              ],
            },
        ],
      }),
    );
  }

  test('T01–04 T06 T15 all five offline IDs repair rejected bindings once across SQLite reload', () async {
    final db = await SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': dir.path}),
    );
    addTearDown(db.close);
    store = LocalWatchHistoryStore(repository: db);
    resolver = StreamHistoryTitles(
      store,
      discovery: discovery,
      offline: offline,
      client: client,
    );
    await seed();
    // Optional de-identified fixture supplied by the local audit runner.
    final fixture = Platform.environment['VELA_R7A_HISTORY_ROWS'];
    final input = fixture == null
        ? samples.keys.map((id) => recent(id, rejected: true))
        : (jsonDecode(utf8.decode(base64Decode(fixture))) as List<Object?>).map(
            (raw) => RecentWatchEntry.fromJson(raw)!,
          );
    for (final entry in input) {
      expect(entry.hasSweepRejection, isTrue);
      await store.upsert(entry);
    }
    await store.load();
    expect(
      store.entries.map((e) => e.streamSubjectId),
      unorderedEquals(samples.keys),
    );
    final before = store.entries;
    await run();
    expect(
      identical(
        await offline.offlineSubjects(),
        await offline.offlineSubjects(),
      ),
      isTrue,
    );
    await store.load();
    final after = store.entries;
    for (final old in before) {
      final row = store.findByLocator(old.locator)!;
      final id = old.streamSubjectId!;
      expect(row.bangumiSubjectId, id);
      expect(row.seriesTitle, samples[id]!.$1);
      expect(row.episodeTitle, samples[id]!.$2);
      expect(row.rejectedBangumiSubjectId, isNull);
      expect(row.failureReason, isNull);
      expect(row.nextRetryAt, isNull);
      expect(row.retryCount, 0);
      expect(row.episodeNumber, old.episodeNumber);
      expect(row.lastPosition, old.lastPosition);
      expect(row.lastOpenedAt, old.lastOpenedAt);
      expect(row.duration, old.duration);
      expect(row.thumbnailKey, old.thumbnailKey);
      expect(row.episodeKey, old.episodeKey);
    }
    await run();
    expect(store.entries, orderedEquals(after));
    expect(calls, 0);
  });

  test('a titled online recent still recovers its own cached poster before detail opens', () async {
    const cover = 'https://lain.bgm.tv/pic/cover/l/aa/bb/51_test.jpg';
    final entry = recent(51, title: 'saved title', position: 62);
    await store.upsert(entry);
    discovery.rememberSubjects(const [
      BangumiSubjectCandidate(id: 51, name: 'catalog title', nameCn: '', coverUrl: cover),
      BangumiSubjectCandidate(id: 52, name: 'saved title', nameCn: '', coverUrl: 'https://example.org/wrong.jpg'),
    ]);

    final subjects = await resolver.restore(
      favorites: const [], library: const [], visibleCoverIds: const {51},
      onRecovered: (_) => fail('warm cache'),
    );
    expect(subjects[51]?.coverUrl, cover);
    final saved = store.entries.single;
    expect(saved.bangumiCoverUrl, cover);
    expect(saved.seriesTitle, 'saved title');
    expect(saved.lastPosition, entry.lastPosition);
    expect(saved.episodeKey, entry.episodeKey);
    expect(calls, 0);
  });

  test('a continuing work reads a missing poster once, without reopening detail or changing progress', () async {
    const cover = 'https://lain.bgm.tv/pic/cover/l/aa/bb/51_test.jpg';
    final entry = recent(51, title: 'saved title', position: 62);
    await store.upsert(entry);
    await store.upsert(recent(160209, title: 'not on shelf'));
    final gate = Completer<http.Response>();
    respond = (request) {
      expect(request.url.path, '/v0/subjects/51');
      return gate.future;
    };
    Future<Map<int, BangumiSubjectCandidate>> restore() => resolver.restore(
      favorites: const [], library: const [], visibleCoverIds: const {51},
      onRecovered: (subject) {
        expect(subject.id, 51);
        expect(subject.coverUrl, cover);
        recovered.complete();
      },
    );
    await Future.wait([restore(), restore()]);
    await requested.future.timeout(const Duration(seconds: 2));
    await store.upsert(recent(51, title: 'saved title', position: 80));
    gate.complete(http.Response(jsonEncode({
      'id': 51, 'type': 2, 'name': 'original', 'images': {'large': cover},
    }), 200));
    await recovered.future.timeout(const Duration(seconds: 2));
    final saved = store.findByLocator(entry.locator)!;
    expect(saved.bangumiCoverUrl, cover);
    expect(saved.seriesTitle, 'saved title');
    expect(saved.lastPosition.inSeconds, 80);
    expect((await restore())[51]?.coverUrl, cover);
    expect(calls, 1);
  });

  test('favorite poster joins by exact ID without changing the saved title', () async {
    await store.upsert(recent(51, title: 'saved title'));
    const cover = 'https://example.org/51.jpg';
    await resolver.restore(library: const [], visibleCoverIds: const {51},
      onRecovered: (_) => fail('favorite hit'), favorites: [
      StreamFavorite(
        favoriteId: 'f', workId: 'bangumi:51', label: 'other name',
        payload: const {'coverUrl': cover}, createdAt: DateTime.utc(2025),
      ),
    ]);
    expect(store.entries.single.bangumiCoverUrl, cover);
    expect(store.entries.single.seriesTitle, 'saved title');
    expect(calls, 0);
  });

  test('an earlier episode can supply a poster but not replace the recent title', () async {
    const cover = 'https://example.org/51.jpg';
    final older = recent(51, episode: 90, title: 'older');
    await store.upsert(RecentWatchEntry.fromJson({...older.toJson(), 'bangumiCoverUrl': cover})!);
    await store.upsert(recent(51, title: 'newest', position: 62));
    final subjects = await resolver.restore(
      favorites: const [], library: const [], visibleCoverIds: const {51},
      onRecovered: (_) => fail('sibling hit'),
    );
    expect(subjects[51]?.coverUrl, cover);
    expect(subjects[51]?.nameCn, 'newest');
    expect(calls, 0);
  });

  test('a poster reply for a different work is never attached to history', () async {
    await store.upsert(recent(51, title: 'saved title'));
    respond = (_) async => http.Response(jsonEncode({
      'id': 52, 'type': 2, 'name': 'saved title',
      'images': {'large': 'https://example.org/52.jpg'},
    }), 200);
    await resolver.restore(
      favorites: const [], library: const [], visibleCoverIds: const {51},
      onRecovered: (_) => fail('wrong id'),
    );
    await requested.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);
    expect(store.entries.single.bangumiCoverUrl, isNull);
    expect(calls, 1);
  });

  test('T07 T08 exact siblings only, memory, disk, favorite and library precede offline', () async {
    await seed();
    final other = BangumiDiscoveryCache(directory: discovery.directory);
    await other.writeSubjectPage(
      'season:2026-4:20:0',
      const BangumiSubjectPage(
        items: [BangumiSubjectCandidate(id: 568244, name: 'disk', nameCn: '')],
        total: 1,
        offset: 0,
        limit: 20,
        status: BangumiFetchStatus.complete,
        issue: null,
      ),
    );
    discovery.rememberSubjects([
      const BangumiSubjectCandidate(id: 630160, name: 'memory', nameCn: ''),
    ]);
    await store.upsert(recent(420628, title: 'first season'));
    await store.upsert(recent(51, episode: 91, title: 'older', position: 10));
    for (final id in samples.keys) {
      await store.upsert(recent(id));
    }
    await run(
      favorites: [
        StreamFavorite(
          favoriteId: 'f1',
          workId: 'bangumi:148099',
          label: 'favorite',
          createdAt: DateTime.utc(2025),
        ),
      ],
      library: [
        LibrarySeriesRecord(
          canonicalId: 'local',
          displayTitle: 'library',
          externalIds: const {'bangumi': '160209'},
          createdAt: DateTime.utc(2025),
          updatedAt: DateTime.utc(2025),
        ),
      ],
    );
    for (final row in {
      51: 'older',
      148099: 'favorite',
      160209: 'library',
      568244: 'disk',
      630160: 'memory',
    }.entries) {
      expect(
        store.findByLocator(recent(row.key).locator)!.seriesTitle,
        row.value,
      );
    }
    expect(calls, 0);
  });

  test('conflicting evidence and explicit rejection never authorize a lookup or repair', () async {
    final raw = recent(51).toJson();
    for (final pair in {
      'seriesKey': 'bangumi:52',
      'episodeKey': 'bangumi:52:ep:92',
      'bangumiSubjectId': 52,
    }.entries) {
      expect(
        RecentWatchEntry.fromJson({...raw, pair.key: pair.value})!
            .streamSubjectId,
        isNull,
      );
    }
    await store.upsert(
      RecentWatchEntry.fromJson({
        ...raw,
        'rejectedBangumiSubjectId': 51,
        'failureReason': 'manual',
      })!,
    );
    await run();
    expect(calls, 0);
    expect(store.entries.single.rejectedBangumiSubjectId, 51);
  });

  const actions = [
    'success',
    'wrong id',
    'wrong type',
    '404',
    'timeout',
    'delete',
    'resume',
    'manual',
  ];
  for (final (index, action) in actions.indexed) {
    test('T09–14 single flight while $action', () async {
      final id = 910000 + index;
      final gate = Completer<http.Response>();
      respond = (_) => gate.future;
      final entry = recent(id);
      await store.upsert(entry);
      if (action == 'success') await store.upsert(recent(id, episode: 2));
      await Future.wait([run(), run()]);
      await requested.future.timeout(const Duration(seconds: 2));
      final detail = streamSubjectDetail(client, id);
      switch (action) {
        case 'delete':
          await store.remove(entry.locator);
        case 'resume':
          await store.upsert(recent(id, position: 90));
        case 'manual':
          await store.applyManualBangumiBinding(
            entry,
            ManualBangumiSeriesBinding(
              seriesScopeKey: LocalWatchHistoryStore.primaryScopeKeyForEntry(
                entry,
              ),
              bangumiSubjectId: 42,
              bangumiChineseTitle: 'manual',
              updatedAtUtcIso: DateTime.utc(2026).toIso8601String(),
            ),
          );
      }
      if (action == 'timeout') {
        gate.completeError(TimeoutException('offline'));
      } else {
        gate.complete(
          action == '404'
              ? http.Response('', 404)
              : http.Response(
                  jsonEncode({
                    'id': action == 'wrong id' ? 42 : id,
                    'type': action == 'wrong type' ? 1 : 2,
                    'name': 'verified',
                  }),
                  200,
                ),
        );
      }
      await detail;
      await Future<void>.delayed(Duration.zero);
      if (action == 'success' || action == 'resume') {
        await recovered.future.timeout(const Duration(seconds: 2));
        expect(
          store.entries.map((e) => e.seriesTitle),
          everyElement('verified'),
        );
        if (action == 'resume') {
          expect(store.entries.single.lastPosition.inSeconds, 90);
        }
      } else if (action == 'delete') {
        expect(store.entries, isEmpty);
      } else if (action == 'manual') {
        expect(store.entries.single.bangumiSubjectId, 42);
        expect(store.entries.single.seriesTitle, 'manual');
      } else {
        expect(store.entries.single.seriesTitle, isNull);
        expect(store.entries.single.rejectedBangumiSubjectId, isNull);
      }
      await run();
      expect(calls, 1);
    });
  }
  test('T16 placeholders do not become favorite or detail metadata', () {
    for (final value in ['在线番剧', '未命名作品', 'Bangumi #51']) {
      final subject = streamFavoriteSubject(
        StreamFavorite(
          favoriteId: 'f',
          workId: 'bangumi:51',
          label: value,
          payload: {
            'nameCn': value,
            'name': value,
            'aliases': [value],
          },
          createdAt: DateTime.utc(2025),
        ),
      )!;
      expect(subject.name, isEmpty);
      expect(subject.aliases, isEmpty);
      expect(
        buildStreamWorkLoadingModel(
          subject: subject,
          isFavorite: false,
          generation: 1,
        ).title,
        isEmpty,
      );
      expect(recent(51, title: value).seriesTitle, isNull);
    }
  });
}
