import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart'
    show LibrarySqliteFailure;

RecentWatchEntry entry(int i, {int t = 0, String? rev = 'rev1'}) =>
    RecentWatchEntry(
      locator: 'local/show-$i.mkv',
      displayTitle: 'show-$i',
      episodeKey: 'show-1',
      seriesKey: 'show',
      episodeNumber: 1,
      lastPosition: Duration(seconds: t),
      lastOpenedAt: DateTime.utc(2026).add(Duration(seconds: t)),
      duration: const Duration(minutes: 24),
      lastSlot: t % 4,
      localFileRevision: rev,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late VelaDataDir data;
  late SqliteLibraryRepository db;
  late Database raw;
  late LocalWatchHistoryStore store;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('vela_history_');
    data = VelaDataDir.resolve({'LOCALAPPDATA': tmp.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
    raw = sqlite3.open(data.child('library/vela.db'));
    store = LocalWatchHistoryStore(repository: db);
  });
  tearDown(() async {
    await store.close();
    raw.close();
    await db.close();
    await tmp.delete(recursive: true);
  });
  Future<void> seed(int n, {bool legacy = false}) async {
    final insert = raw.prepare(
      "INSERT INTO watch_history VALUES(?, 'library', ?, 'series', ?, ?)",
    );
    raw.execute('BEGIN');
    try {
      for (var i = 0; i < n; i++) {
        final e = entry(i, rev: legacy ? null : 'rev1');
        insert.execute([
          'id$i',
          'file$i',
          e.lastOpenedAt.microsecondsSinceEpoch,
          jsonEncode({...e.toJson(), 'md5': 'legacy-$i'}),
        ]);
      }
      raw.execute('COMMIT');
    } finally {
      insert.close();
    }
    await store.load();
    expect(store.entries, hasLength(n));
  }

  Future<void> pair(int i) => store.confirmSameVersion(
    firstLocator: entry(i).locator,
    firstFileRevision: 'rev1',
    secondLocator: entry(i + 1).locator,
    secondFileRevision: 'rev1',
  );
  Future<LocalWatchHistoryStore> openReader() async {
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    final reader = LocalWatchHistoryStore(repository: repo);
    addTearDown(reader.close);
    await reader.load();
    return reader;
  }

  bool confirmed(LocalWatchHistoryStore reader, {String rev = 'rev1'}) =>
      reader.isSameVersionConfirmed(
        firstLocator: entry(0).locator,
        firstFileRevision: rev,
        secondLocator: entry(1).locator,
        secondFileRevision: 'rev1',
      );

  int sides() => raw
      .select(
        r"SELECT 1 FROM watch_history WHERE json_extract(history, '$.versionConfirmationDigests') IS NOT NULL",
      )
      .length;

  Future<LocalWatchHistoryStore> coldPair() async {
    await store.load();
    final cold = await openReader();
    expect(store.entries, isEmpty);
    expect(cold.entries, isEmpty);
    await store.upsert(entry(0));
    await store.upsert(entry(1));
    await pair(0);
    expect(sides(), 2);
    return cold;
  }

  test('cold same-ID saves preserve both committed sides on reopen', () async {
    final cold = await coldPair();
    final counts = [sides()];
    final before = debugVersionConfirmationDigestCalls;
    for (final id in [0, 1]) {
      await cold.upsert(entry(id, t: id + 1));
      counts.add(sides());
    }
    expect(debugVersionConfirmationDigestCalls, before);
    final fresh = await openReader();
    final result = confirmed(fresh);
    // ignore: avoid_print
    print('cold sides=$counts reopened=$result');
    expect(result, isTrue);
    expect(counts, [2, 2, 2]);
    expect(fresh.entries.map((e) => e.lastPosition.inSeconds), [2, 1]);
  });

  test('cold writer cannot replay either side after reverse revoke', () async {
    final cold = await coldPair();
    await cold.upsert(entry(0, t: 1));
    await store.revokeSameVersion(
      firstLocator: entry(1).locator,
      firstFileRevision: 'rev1',
      secondLocator: entry(0).locator,
      secondFileRevision: 'rev1',
    );
    await cold.upsert(entry(1, t: 2));
    await cold.upsert(entry(0, t: 3));
    expect(sides(), 0);
    expect(confirmed(await openReader()), isFalse);
  });

  test('new revision cannot inherit the old pair', () async {
    final cold = await coldPair();
    await cold.upsert(entry(0, t: 4, rev: 'rev2'));
    final fresh = await openReader();
    expect(fresh.entries, hasLength(3));
    expect(confirmed(fresh, rev: 'rev2'), isFalse);
    expect(confirmed(fresh), isTrue);
    expect(sides(), 2);
  });

  test('concurrent connections keep unrelated partitions and pair', () async {
    final cold = await coldPair();
    await Future.wait([
      store.upsert(entry(2, t: 3)),
      cold.upsert(entry(3, t: 4)),
    ]);
    final fresh = await openReader();
    expect(
      fresh.entries.map((e) => e.locator),
      unorderedEquals([for (var id = 0; id < 4; id++) entry(id).locator]),
    );
    expect(confirmed(fresh), isTrue);
  });

  test('stale progress cannot recreate a removed row or its pair', () async {
    await coldPair();
    final stale = await openReader();
    await store.remove(entry(0).locator);
    await stale.upsert(entry(0, t: 8));
    await stale.upsert(entry(1, t: 9));
    expect(sides(), 0);
    expect((await openReader()).entries.single.locator, entry(1).locator);
  });

  test('failed two-sided revoke rolls back the first write too', () async {
    await coldPair();
    List<List<Object?>> rows() => raw
        .select('SELECT * FROM watch_history ORDER BY record_id')
        .map((r) => r.values.toList())
        .toList();
    final before = rows();
    raw.execute(r"""
      CREATE TRIGGER fail_second BEFORE INSERT ON watch_history
      WHEN (SELECT count(*) FROM watch_history
        WHERE json_extract(history, '$.versionConfirmationDigests') IS NOT NULL) = 1
      BEGIN SELECT RAISE(ABORT, 'reject second side'); END
    """);
    await expectLater(
      store.revokeSameVersion(
        firstLocator: entry(0).locator,
        firstFileRevision: 'rev1',
        secondLocator: entry(1).locator,
        secondFileRevision: 'rev1',
      ),
      throwsA(
        isA<LibrarySqliteFailure>().having(
          (e) => e.extendedResultCode,
          'SQLITE_CONSTRAINT_TRIGGER',
          1811,
        ),
      ),
    );
    expect(rows(), before);
    expect(confirmed(await openReader()), isTrue);
  });

  int position(String id) =>
      raw.select(
            "SELECT json_extract(history,'\$.lastPositionMs') AS pos FROM watch_history WHERE record_id=?",
            [id],
          ).single['pos']
          as int;
  for (final n in [24, 100, 500, 1000, 2000]) {
    test(
      'save $n partitions with zero, one, multiple and revoked confirmations',
      () async {
        await seed(n);
        Future<void> measure(String phase, int t) async {
          final before = debugVersionConfirmationDigestCalls;
          final clock = Stopwatch()..start();
          await store.upsert(entry(0, t: t));
          clock.stop();
          final calls = debugVersionConfirmationDigestCalls - before;
          final us = clock.elapsedMicroseconds;
          // ignore: avoid_print
          print('history n=$n phase=$phase us=$us confirmation_sha256=$calls');
          expect(calls, 0);
          expect(position('id0'), t * 1000);
        }

        await measure('zero', 1);
        final baseline = debugVersionConfirmationDigestCalls;
        await pair(0);
        expect(debugVersionConfirmationDigestCalls - baseline, 1);
        await measure('one', 2);
        await pair(2);
        await store.load();
        await measure('multiple', 3);
        await store.revokeSameVersion(
          firstLocator: entry(0).locator,
          firstFileRevision: 'rev1',
          secondLocator: entry(1).locator,
          secondFileRevision: 'rev1',
        );
        await measure('revoked', 4);
        await store.upsert(entry(0, t: 5, rev: 'rev2'));
        final rows = await db.readSnapshot((v) => v.watchHistory());
        expect(rows, hasLength(n + 1));
        expect(
          rows
              .where((r) => r.metadata['versionConfirmationDigests'] != null)
              .map((r) => r.recordId),
          unorderedEquals(['id2', 'id3']),
        );
      },
    );
  }
  test(
    'unrelated undecodable row is never projected by update or removal',
    () async {
      await seed(3);
      raw.execute(
        "UPDATE watch_history SET history='bad-json' WHERE record_id='id2'",
      );
      await expectLater(
        db.readSnapshot((v) => v.watchHistory()),
        throwsFormatException,
      );
      await store.upsert(entry(1, t: 10));
      await store.remove(entry(0).locator);
      expect(
        raw
            .select("SELECT history FROM watch_history WHERE record_id='id2'")
            .single['history'],
        'bad-json',
      );
      expect(
        raw.select("SELECT * FROM watch_history WHERE record_id='id0'"),
        isEmpty,
      );
      expect(position('id1'), 10000);
    },
  );
  test('recover single-sided legacy pair then revoke both sides', () async {
    await seed(4);
    await pair(0);
    raw.execute(
      "UPDATE watch_history SET history=json_remove(history,'\$.versionConfirmationDigests') WHERE record_id='id1'",
    );
    await store.load();
    await store.upsert(entry(3, t: 2));
    final rows = await db.readSnapshot((v) => v.watchHistory());
    final restored = rows
        .where((r) => r.metadata['versionConfirmationDigests'] != null)
        .toList();
    expect(restored.map((r) => r.recordId), unorderedEquals(['id0', 'id1']));
    expect(
      restored.first.metadata['versionConfirmationDigests'],
      restored.last.metadata['versionConfirmationDigests'],
    );
    await store.remove(entry(1).locator);
    final remaining = await db.readSnapshot((v) => v.watchHistory());
    expect(
      remaining.every((r) => r.metadata['versionConfirmationDigests'] == null),
      isTrue,
    );
  });
  test(
    'legacy migration keeps id md5 source and newer progress across instances',
    () async {
      await seed(2, legacy: true);
      await store.upsert(entry(0, t: 1));
      final second = await SqliteLibraryRepository.open(data);
      try {
        final writer = LocalWatchHistoryStore(repository: second);
        await writer.load();
        await writer.upsert(entry(0, t: 91));
        await writer.upsert(entry(7, t: 37));
        await writer.close();
        await store.upsert(entry(0, t: 24));
        final rows = await db.readSnapshot((v) => v.watchHistory());
        expect(rows, hasLength(3));
        final original = rows.singleWhere((r) => r.recordId == 'id0');
        expect(original.sourceKey, (
          endpointId: 'library',
          providerItemId: 'file0',
        ));
        expect(original.seriesCanonicalId, 'series');
        expect(original.metadata['md5'], 'legacy-0');
        expect(original.metadata['localFileRevision'], 'rev1');
        expect(original.lastPositionMs, 91000);
        expect(original.metadata['lastSlot'], 3);
        expect(
          rows.singleWhere((r) => r.locator == entry(7).locator).lastPositionMs,
          37000,
        );
      } finally {
        await second.close();
      }
    },
  );
  test(
    'stale progress cannot erase a remote confirmation or revive a revoke',
    () async {
      await seed(2);
      final stale = LocalWatchHistoryStore(repository: db);
      await stale.load();
      await pair(0);
      await stale.upsert(entry(0, t: 1));
      final confirmed = await db.readSnapshot((v) => v.watchHistory());
      expect(
        confirmed.where(
          (r) => r.metadata['versionConfirmationDigests'] != null,
        ),
        hasLength(2),
      );
      await stale.load();
      await store.revokeSameVersion(
        firstLocator: entry(0).locator,
        firstFileRevision: 'rev1',
        secondLocator: entry(1).locator,
        secondFileRevision: 'rev1',
      );
      await stale.upsert(entry(0, t: 2));
      final revoked = await db.readSnapshot((v) => v.watchHistory());
      expect(
        revoked.where((r) => r.metadata['versionConfirmationDigests'] != null),
        isEmpty,
      );
      await stale.close();
    },
  );
}
