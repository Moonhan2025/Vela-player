import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart' show LibraryWatchRecord, ManualBangumiSeriesBinding;
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/local_history_merge.dart' show historyBindingIds, historyEvidence, historyIds;
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';
import 'package:vela_desktop/src/storage/sqlite_library_cursor_queries.dart'
    show debugLibraryQueryObserver, historyByIds, readProgressInputs;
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

  const hashA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const hashB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  const hashC = 'cccccccccccccccccccccccccccccccc';
  const digestField = 'versionConfirmationDigests';

  RecentWatchEntry version(
    int t, {
    String? hash,
    String? rev = 'rev1',
    int episode = 1,
    int? subject = 42,
    String? series = 'show',
    String? key,
    String? locator,
  }) => RecentWatchEntry.fromJson({
    ...entry(0, t: t, rev: rev).toJson(),
    'locator': ?locator,
    'episodeKey': ?key,
    'partialHash16Mb': hash,
    'episodeNumber': episode,
    'bangumiSubjectId': subject,
    'seriesKey': series,
    'durationMs': 1000000 + t,
  })!;

  Future<List<LibraryWatchRecord>> history() => db.readSnapshot((v) => v.watchHistory());

  Future<String> seedHashedPair([RecentWatchEntry? first]) async {
    final target = first ?? version(11, hash: hashA);
    await store.upsert(target);
    await store.upsert(version(0, locator: entry(1).locator,
        subject: target.bangumiSubjectId, episode: target.episodeNumber!));
    await store.confirmSameVersion(
      firstLocator: entry(0).locator,
      firstFileRevision: 'rev1',
      firstPartialHash16Mb: target.partialHash16Mb,
      secondLocator: entry(1).locator,
      secondFileRevision: 'rev1',
    );
    expect(sides(), 2);
    return (await history()).singleWhere((r) => r.locator == entry(0).locator).recordId;
  }

  Future<void> withCold(Future<void> Function(LocalWatchHistoryStore) run) async {
    final repo = await SqliteLibraryRepository.open(data);
    final writer = LocalWatchHistoryStore(repository: repo);
    try {
      await run(writer);
      await writer.flush();
    } finally {
      await writer.close();
      await repo.close();
    }
  }

  Future<void> coldWrite(List<RecentWatchEntry> writes) => withCold((writer) async {
    for (final write in writes) {
      await writer.upsert(write);
    }
  });

  bool paired(LocalWatchHistoryStore reader, RecentWatchEntry first) =>
      reader.isSameVersionConfirmed(
        firstLocator: first.locator,
        firstFileRevision: first.localFileRevision,
        firstPartialHash16Mb: first.partialHash16Mb,
        firstChapterScope: reader.chapterScopeFor(first.episodeIdentity),
        secondLocator: entry(1).locator,
        secondFileRevision: 'rev1',
      );

  void expectProgress(RecentWatchEntry actual, RecentWatchEntry expected) {
    expect(actual.lastPosition, expected.lastPosition);
    expect(actual.duration, expected.duration);
    expect(actual.lastOpenedAt, expected.lastOpenedAt);
    expect(actual.lastSlot, expected.lastSlot);
  }

  Future<LocalWatchHistoryStore> checkOriginal(String id, int t) async {
    final fresh = await openReader();
    final rows = await history();
    final original = rows.singleWhere((r) => r.recordId == id);
    final peer = rows.singleWhere((r) => r.locator == entry(1).locator);
    expect(original.metadata['partialHash16Mb'], hashA);
    expect(original.metadata[digestField], isNotNull);
    expect(original.metadata[digestField], peer.metadata[digestField]);
    expect(sides(), 2);
    final found = fresh.findByLocator(entry(0).locator,
        fileRevision: 'rev1', partialHash16Mb: hashA)!;
    expect(found.partialHash16Mb, hashA);
    expectProgress(found, version(t));
    expect(paired(fresh, found), isTrue);
    return fresh;
  }

  for (final (scenario, times, expected) in [
    ('newer', [16], 16),
    ('out of order', [2], 11),
    ('twice before close', [16, 21], 21),
  ]) {
    test('cold hashless progress preserves hashed pair: $scenario', () async {
      final id = await seedHashedPair();
      await coldWrite([for (final t in times) version(t)]);
      final fresh = await checkOriginal(id, expected);
      expect(fresh.entries, hasLength(2));
      expect(paired(fresh, version(expected)), isFalse);
    });
  }

  for (final (scenario, replacement) in [
    ('different hash', version(20, hash: hashB)),
    ('B17 new revision', version(20, rev: 'rev2')),
    ('B17 new revision and hash', version(20, rev: 'rev2', hash: hashB)),
    ('B18 different episode', version(20, episode: 2)),
    ('different subject', version(20, subject: 99)),
    ('B18 different series', version(20, series: 'other')),
  ]) {
    test('cold $scenario keeps independent history on reopen', () async {
      final id = await seedHashedPair();
      await coldWrite([replacement]);
      final fresh = await checkOriginal(id, 11);
      expect(fresh.entries, hasLength(3));
      final other = fresh.findByLocator(replacement.locator,
          fileRevision: replacement.localFileRevision, partialHash16Mb: replacement.partialHash16Mb)!;
      expect(other.toJson(), replacement.toJson());
      expect(paired(fresh, other), isFalse);
      final rows = await history();
      final separate = rows.singleWhere(
        (r) => r.locator == replacement.locator && r.recordId != id,
      );
      expect(separate.metadata[digestField], isNull);
      expect(separate.metadata['partialHash16Mb'], replacement.partialHash16Mb);
    });
  }

  test('B19 normalized cold locator retains confirmed chapter evidence', () async {
    final id = await seedHashedPair();
    final progress = version(17, subject: null, locator: r'LOCAL\SHOW-0.MKV');
    await coldWrite([progress]);
    final reopened = await checkOriginal(id, 17);
    expect(reopened.entries, hasLength(2));
    expect(reopened.findByLocator(entry(0).locator)!.bangumiSubjectId, 42);
  });

  test('B26 retained hash cannot replay a concurrent revoke', () async {
    await seedHashedPair();
    await withCold((cold) async {
      await cold.upsert(version(16));
      expect(cold.entries.single.partialHash16Mb, hashA);
      expect(sides(), 2);
      await store.revokeSameVersion(
        firstLocator: entry(1).locator,
        firstFileRevision: 'rev1',
        secondLocator: entry(0).locator,
        secondFileRevision: 'rev1',
        secondPartialHash16Mb: hashA,
      );
      await cold.upsert(version(21));
      final reopened = await openReader();
      expect(sides(), 0);
      expect(paired(reopened, version(21, hash: hashA)), isFalse);
      final found = reopened.findByLocator(entry(0).locator)!;
      expect(found.partialHash16Mb, hashA);
      expectProgress(found, version(21));
    });
  });

  test('conflicting hash partition survives cold and loaded updates', () async {
    final id = await seedHashedPair();
    await coldWrite([version(20, hash: hashB)]);
    final alternate = (await history()).singleWhere((r) => r.metadata['partialHash16Mb'] == hashB);
    expect(alternate.recordId, isNot(id));
    await coldWrite([version(23, hash: hashB)]);
    final loaded = await checkOriginal(id, 11);
    expect(loaded.entries, hasLength(3));
    final cut = loaded.findByLocator(entry(0).locator, partialHash16Mb: hashB)!;
    expectProgress(cut, version(23));
    await loaded.upsert(version(25, hash: hashA));
    await loaded.upsert(version(26, hash: hashB));
    final reopened = await checkOriginal(id, 25);
    expect(reopened.entries, hasLength(3));
    final updated = (await history()).singleWhere((r) => r.recordId == alternate.recordId);
    expect(updated.lastPositionMs, 26000);
    expect(updated.metadata['partialHash16Mb'], hashB);
    expect(updated.metadata[digestField], isNull);
    expect(paired(reopened, version(26, hash: hashB)), isFalse);
  });

  test('B21 cold write reuses the surviving hash partition after delete', () async {
    await store.upsert(version(11, hash: hashA));
    await coldWrite([version(20, hash: hashB)]);
    await store.remove(entry(0).locator);
    final survivor = (await history()).single;
    final update = version(25, hash: hashB);
    await coldWrite([update]);
    final saved = (await history()).single;
    expect(saved.recordId, survivor.recordId);
    expect(saved.metadata['partialHash16Mb'], hashB);
    final fresh = await openReader();
    expect(fresh.entries.single.toJson(), update.toJson());
    await fresh.upsert(version(30, hash: hashB));
    expect((await openReader()).entries.single.lastPosition.inSeconds, 30);
    await fresh.remove(update.locator);
    expect((await openReader()).entries, isEmpty);
  });

  for (final load in ['single', 'both', 'cold']) {
    test('remove cannot guess between two revisions after $load load', () async {
      final a = entry(0, t: 12), b = entry(0, t: 10, rev: 'rev2');
      await store.upsert(a);
      await coldWrite([b]);
      final ids = {for (final r in await history()) r.metadata['localFileRevision']: r.recordId};
      expect(ids, hasLength(2));
      if (load == 'both') await store.load();
      final writer = load == 'cold' ? await openReader() : store;
      await writer.remove(a.locator);
      final rows = await history();
      expect(rows.map((e) => e.recordId), unorderedEquals([
        if (load != 'single') ids['rev1'], ids['rev2'],
      ]));
      final reader = await openReader();
      expect(reader.findByLocator(a.locator, fileRevision: 'rev2')!.toJson(), b.toJson());
      if (load != 'single') {
        final selected = writer.findByLocator(a.locator, fileRevision: 'rev2')!;
        await writer.remove(a.locator, expected: selected);
        expect((await history()).single.recordId, ids['rev1']);
        expect((await openReader()).entries.single.toJson(), a.toJson());
      }
    });
  }

  test('a selected row changed by another writer cannot remove its replacement', () async {
    final first = entry(0, t: 11);
    await store.upsert(first);
    final selected = store.entries.single;
    final latest = entry(0, t: 19);
    await coldWrite([latest]);
    await expectLater(store.remove(first.locator, expected: selected), throwsStateError);
    expect(store.entries.single.toJson(), first.toJson());
    expect((await openReader()).entries.single.toJson(), latest.toJson());
  });

  test('aborted removal keeps cached membership and confirmations on an unrelated save', () async {
    await coldPair();
    final original = await history();
    final before = store.entries;
    raw.execute("CREATE TRIGGER reject_delete BEFORE DELETE ON watch_history "
        "BEGIN SELECT RAISE(ABORT, 'failed removal'); END");
    await expectLater(store.remove(entry(0).locator), throwsA(isA<LibrarySqliteFailure>()));
    raw.execute('DROP TRIGGER reject_delete');
    final observed = store.entries;
    final stillConfirmed = confirmed(store);
    await store.upsert(entry(7, t: 54));
    final reader = await openReader();
    expect((await history()).map((r) => r.recordId), containsAll(original.map((r) => r.recordId)));
    expect(observed, before);
    expect(stillConfirmed, isTrue);
    expect(confirmed(reader), isTrue);
  });

  test('B23 cold delete removes the unseen confirmation before rebuild', () async {
    await seedHashedPair();
    await withCold((cold) async {
      await cold.upsert(version(16));
      await cold.remove(entry(0).locator);
      expect(sides(), 0);
      expect((await history()).single.locator, entry(1).locator);
      final rebuilt = version(21, hash: hashA);
      await cold.upsert(rebuilt);
      expect(paired(await openReader(), rebuilt), isFalse);
      expect(await history(), hasLength(2));
      expect(sides(), 0);
    });
  });

  test('alternating cold hashless episodes keep both partitions', () async {
    final id = await seedHashedPair();
    final second = version(20, episode: 2);
    await coldWrite([second, version(21)]);
    final fresh = await checkOriginal(id, 21);
    expect(fresh.entries, hasLength(3));
    final other = fresh.entries.singleWhere((e) => e.episodeNumber == 2);
    expect(other.toJson(), second.toJson());
    expect(paired(fresh, other), isFalse);
    await fresh.upsert(version(24, episode: 2, hash: hashB));
    await coldWrite([version(25, episode: 2, hash: hashB)]);
    final updated = await checkOriginal(id, 21);
    expect(updated.entries, hasLength(3));
  });

  for (final (name, b, c, d) in [
    ('B01', 42, 42, 42),
    ('B02', 42, 42, null),
    ('B03', 42, null, 42),
    ('B04', null, 42, 42),
    ('B05', null, 42, null),
    ('B06', 42, null, null),
    ('B07', null, null, 42),
    ('B08', null, null, null),
  ]) {
    RecentWatchEntry ep2(int t, int? subject, [String? hash]) =>
        version(t, episode: 2, subject: subject, hash: hash);
    if (const {'B02', 'B03', 'B04'}.contains(name)) {
      test('$name isolated Ep2 reaches both cold writes without Ep1', () async {
        await coldWrite([ep2(20, b)]);
        final id = (await history()).single.recordId;
        await coldWrite([ep2(24, c, hashB)]);
        final upgraded = await history();
        await coldWrite([ep2(26, d)]);
        final saved = (await history()).single;
        expect([upgraded.single.recordId, saved.recordId], [id, id]);
        expect(upgraded.single.toHistoryRow(), ep2(24, 42, hashB).toJson());
        expect(saved.toHistoryRow(), ep2(26, 42, hashB).toJson());
      });
    }
    test('$name cold Ep2 subjects $b/$c/$d keep one ID', () async {
      final id = await seedHashedPair();
      Future<String> check(RecentWatchEntry expected) async {
        final fresh = await checkOriginal(id, 21);
        final rows = await history();
        expect(rows, hasLength(3));
        final second = rows.singleWhere((r) => r.metadata['episodeNumber'] == 2);
        expect(second.metadata[digestField], isNull);
        expect(second.lastPositionMs, expected.lastPosition.inMilliseconds);
        expect(second.toHistoryRow(), expected.toJson());
        final path = fresh.entries.where((e) => e.locator == entry(0).locator);
        expect(path, hasLength(2));
        expect(path.singleWhere((e) => e.episodeNumber == 1).bangumiSubjectId, 42);
        final other = path.singleWhere((e) => e.episodeNumber == 2);
        expect(other.toJson(), expected.toJson());
        expect(paired(fresh, other), isFalse);
        return second.recordId;
      }

      await coldWrite([ep2(20, b), version(21)]);
      final chapterId = await check(ep2(20, b));
      expect(chapterId, matches(RegExp(r'^local-p-[0-9a-f]{64}~[0-9a-f]+$')));
      await coldWrite([ep2(24, c, hashB)]);
      expect(await check(ep2(24, b ?? c, hashB)), chapterId);
      await coldWrite([ep2(26, d)]);
      final subject = b ?? c ?? d;
      expect(await check(ep2(26, subject, hashB)), chapterId);
      await withCold((writer) async {
        final last = ep2(28, subject, hashB);
        await writer.upsert(last);
        expect(writer.entries.single.toJson(), last.toJson());
        expect(await check(last), chapterId);
        await writer.remove(last.locator);
      });
      expect((await checkOriginal(id, 21)).entries, hasLength(2));
      expect(await history(), hasLength(2));
    });
  }

  test('B15 hash-first episode keeps its hash and isolates a third cut', () async {
    final id = await seedHashedPair();
    await coldWrite([version(22, episode: 2, hash: hashB, subject: null)]);
    final progress = version(26, episode: 2, subject: null, series: 'ＳＨＯＷ',
        locator: r'LOCAL\SHOW-0.MKV', key: 'alternate-title-2');
    await coldWrite([progress]);
    final fresh = await checkOriginal(id, 11);
    final second = fresh.entries.singleWhere((e) => e.episodeNumber == 2);
    expect(second.partialHash16Mb, hashB);
    expectProgress(second, progress);
    await coldWrite([version(30, episode: 2, hash: hashC, subject: null)]);
    final updated = await checkOriginal(id, 11);
    final cuts = updated.entries.where((e) => e.episodeNumber == 2);
    expect(cuts, hasLength(2));
    final retained = cuts.singleWhere((e) => e.partialHash16Mb == hashB);
    expect(retained.toJson(), second.toJson());
    final third = cuts.singleWhere((e) => e.partialHash16Mb == hashC);
    expect(third.toJson(), version(30, episode: 2, hash: hashC, subject: null).toJson());
  });

  for (final (field, value) in [
    ('episodeNumber', 2),
    ('bangumiSubjectId', 99),
    ('seriesKey', 'other'),
  ]) {
    test('cold $field lookup survives base deletion', () async {
      await store.upsert(version(11, hash: hashA));
      RecentWatchEntry second(int t, String? hash) => RecentWatchEntry.fromJson({
        ...entry(0, t: t).toJson(), 'seriesKey': null, 'episodeNumber': null,
        field: value, 'partialHash16Mb': hash,
      })!;
      await coldWrite([second(20, hashB)]);
      await store.remove(entry(0).locator);
      await coldWrite([second(26, null)]);
      final fresh = await openReader();
      expect(fresh.entries.single.toJson(), second(26, hashB).toJson());
    });
  }

  test('B24 older cold metadata cannot replace the confirmed series scope', () async {
    final original = version(11, hash: hashA, subject: null);
    final id = await seedHashedPair(original);
    final stale = RecentWatchEntry.fromJson({
      ...version(2).toJson(),
      'displayTitle': 'stale title',
      'episodeKey': 'stale-key',
      'strongVersionKey': 'stale-version',
      'bangumiChineseTitle': 'stale series',
    })!;
    await coldWrite([stale]);
    final fresh = await checkOriginal(id, 11);
    expect(fresh.findByLocator(original.locator)!.toJson(), original.toJson());
  });

  for (final (name, series) in [('B09', 'show'), ('B14', null)]) {
    test('$name hashless subjects stay separate with series=$series', () async {
      final a = version(20, episode: 2, series: series);
      final b = version(21, episode: 2, series: series, subject: 99);
      await coldWrite([a]);
      await coldWrite([b]);
      expect((await history()).map((r) => r.toHistoryRow()),
          unorderedEquals([a.toJson(), b.toJson()]));
    });
  }

  test('B10 shared hash never transfers the Ep2 confirmation', () async {
    final a = version(20, episode: 2, hash: hashB);
    final id = await seedHashedPair(a);
    final digest = (await history()).first.metadata[digestField];
    for (final t in [21, 22]) {
      final b = version(t, episode: 2, hash: hashB, subject: 99);
      final writer = t == 21 ? store : await openReader();
      await writer.upsert(b);
      final rows = await history();
      expect(rows, hasLength(3));
      final original = rows.singleWhere((r) => r.recordId == id);
      expect(original.toHistoryRow(), {...a.toJson(), digestField: digest});
      expect(rows.singleWhere((r) => r.locator == entry(1).locator).metadata[digestField], digest);
      expect(rows.singleWhere((r) => r.metadata['bangumiSubjectId'] == 99).toHistoryRow(), b.toJson());
      final fresh = await openReader();
      expect(paired(fresh, a), isTrue);
      expect(paired(fresh, b), isFalse);
    }
  });

  for (final (name, s1, s2, h1, h2) in [
    ('B11', 42, 99, null, null),
    ('B12', 99, 42, null, null),
    ('B16', 42, 42, hashB, hashC),
  ]) {
    for (final loaded in [false, true]) {
      test('$name ambiguous Ep2 leaves both rows intact loaded=$loaded', () async {
        final a = version(20, episode: 2, subject: s1, hash: h1);
        final b = version(21, episode: 2, subject: s2, hash: h2);
        // Allocate independently even before the fix, then align revisions.
        await coldWrite([a]);
        await coldWrite([version(21, episode: 2, subject: s2, hash: h2, rev: null)]);
        raw.execute('UPDATE watch_history SET history=? WHERE opened_us=?',
            [jsonEncode(b.toJson()), b.lastOpenedAt.microsecondsSinceEpoch]);
        final before = await history();
        expect(before.map((r) => r.toHistoryRow()), [b.toJson(), a.toJson()]);
        if (loaded) await store.load();
        final cache = store.entries.map((e) => e.toJson()).toList();
        await store.upsert(version(26, episode: 2, subject: s1 == s2 ? s1 : null));
        final after = await history();
        expect(after.map((r) => r.toHistoryRow()), [b.toJson(), a.toJson()]);
        expect(after.map((r) => r.recordId), before.map((r) => r.recordId));
        expect(store.entries.map((e) => e.toJson()), cache);
        final later = version(28, episode: 2, subject: s1 == s2 ? s1 : null);
        expect(await store.advanceProgress(later), isFalse);
        expect((await history()).map((r) => r.toHistoryRow()), [b.toJson(), a.toJson()]);
        expect(store.entries.map((e) => e.toJson()), cache);
      });
    }
  }

  test('B11 a remote sibling invalidates a unique cache match', () async {
    final a = version(20, episode: 2);
    final b = version(21, episode: 2, subject: 99);
    await store.upsert(a);
    await coldWrite([b]);
    final missing = version(26, episode: 2, subject: null);
    expect(await store.advanceProgress(missing), isFalse);
    await store.upsert(missing);
    expect(store.entries.single.toJson(), a.toJson());
    expect((await history()).map((row) => row.toHistoryRow()), [b.toJson(), a.toJson()]);
  });

  for (final (name, series, rev) in [('B13', null, 'rev1'), ('B20', 'show', null)]) {
    test('$name provisional key upgrades in place with series=$series', () async {
      await coldWrite([version(20, episode: 2, series: series, rev: rev, key: 'file-2')]);
      final id = (await history()).single.recordId;
      final next = version(24, episode: 2, series: series, rev: rev, hash: hashB);
      await coldWrite([next]);
      final saved = (await history()).single;
      expect(saved.recordId, id);
      expect(saved.toHistoryRow(), next.toJson());
    });
  }

  test('B22 cold update finds the survivor after 34 earlier deletions', () async {
    for (var i = 1; i <= 34; i++) {
      await store.upsert(version(i, subject: i));
    }
    await coldWrite([version(35, subject: 35)]);
    final rows = await history();
    expect(rows, hasLength(35));
    await store.remove(entry(0).locator);
    expect(await history(), hasLength(35));
    for (final selected in store.entries) {
      final before = store.entries.length;
      await store.remove(selected.locator, expected: selected);
      expect(store.entries, hasLength(before - 1));
    }
    expect((await history()).single.recordId, rows.first.recordId);
    await coldWrite([version(36, subject: 35)]);
    final saved = (await history()).single;
    expect(saved.recordId, rows.first.recordId);
    expect(saved.toHistoryRow(), version(36, subject: 35).toJson());
  });

  test('B25 separate hashless saves survive each reopen', () async {
    final id = await seedHashedPair();
    for (final t in [16, 21]) {
      await coldWrite([version(t)]);
      expect((await checkOriginal(id, t)).entries, hasLength(2));
    }
  });

  test('B30 clearing a manual binding survives missing progress fields', () async {
    final target = version(11, hash: hashA);
    await store.upsert(target);
    await store.applyManualBangumiBinding(target, ManualBangumiSeriesBinding(
      seriesScopeKey: LocalWatchHistoryStore.primaryScopeKeyForEntry(target),
      bangumiSubjectId: 42,
      bangumiChineseTitle: 'bound',
      updatedAtUtcIso: target.lastOpenedAt.toIso8601String(),
    ));
    expect(store.entries.single.bangumiChineseTitle, 'bound');
    final stale = await openReader();
    await store.clearManualBangumiBindingForEntry(store.entries.single);
    expect((await openReader()).entries.single.bangumiSubjectId, isNull);
    await stale.upsert(version(16, subject: null));
    expect(stale.entries.single.bangumiSubjectId, isNull);
    await coldWrite([version(18, subject: null)]);
    final fresh = await openReader();
    expect(fresh.manualBangumiBindings, isEmpty);
    expect(fresh.entries.single.toJson(), version(18, hash: hashA, subject: null).toJson());
  });

  for (final loaded in [false, true]) {
    test('missing revision rejects ambiguous subjects loaded=$loaded', () async {
      await coldWrite([version(11, episode: 2)]);
      await coldWrite([version(20, episode: 2, subject: 99)]);
      final before = await history();
      expect(before, hasLength(2));
      expect(before.map((r) => r.recordId), everyElement(startsWith('local-p-')));
      if (loaded) await store.load();
      final cache = store.entries;
      final missing = version(25, episode: 2, subject: null, rev: null);
      await store.upsert(missing);
      expect(await store.advanceProgress(missing), isFalse);
      expect(store.entries, cache);
      final after = await history();
      expect(after.map((r) => r.recordId), before.map((r) => r.recordId));
      expect(after.map((r) => r.toHistoryRow()), before.map((r) => r.toHistoryRow()));
    });
  }

  test('cold missing revision finds the only explicit subject', () async {
    await store.upsert(version(11, episode: 2));
    final id = (await history()).single.recordId;
    await coldWrite([version(20, episode: 2, rev: null, subject: null)]);
    final row = (await history()).single;
    expect(row.recordId, id);
    expect(row.toHistoryRow(), version(20, episode: 2).toJson());
  });

  test('same subject and hash cannot lend a confirmation across series', () async {
    final a = version(11, episode: 2, hash: hashB);
    await seedHashedPair(a);
    final pair = await history();
    for (final t in [20, 21]) {
      final writer = await openReader();
      final b = version(t, episode: 2, hash: hashB, series: 'other');
      await writer.upsert(b);
      final rows = await history();
      expect(rows, hasLength(3));
      for (final old in pair) {
        expect(rows.singleWhere((r) => r.recordId == old.recordId).toHistoryRow(), old.toHistoryRow());
      }
      expect(rows.first.toHistoryRow(), b.toJson());
      expect(rows.first.metadata[digestField], isNull);
      expect(paired(writer, a), isTrue);
    }
  });

  for (final reject in [false, true]) {
    test('explicit binding edit preserves remote progress reject=$reject', () async {
      await store.upsert(version(11, hash: hashA));
      final writer = await openReader();
      final prior = writer.entries.single;
      await store.upsert(version(20, hash: hashA));
      final result = reject
          ? await writer.updateRecentBangumi(prior, rejectedSubjectId: 42)
          : (await writer.clearManualBangumiBindingForEntry(prior)).single;
      final expected = version(20, hash: hashA, subject: null).toJson();
      if (reject) expected['rejectedBangumiSubjectId'] = 42;
      expect(result?.toJson(), expected);
      expect(writer.entries.single.toJson(), expected);
      expect((await history()).single.toHistoryRow(), expected);
    });
  }

  test('remote rebind replaces the cached owner of the physical ID', () async {
    await store.upsert(version(11));
    final id = (await history()).single.recordId;
    final remote = await openReader();
    await remote.updateRecentBangumi(remote.entries.single, subjectId: 99);
    expect(await store.updateRecentBangumi(store.entries.single, rejectedSubjectId: 42), isNull);
    await store.upsert(version(20, subject: 99));
    expect(store.entries.single.toJson(), version(20, subject: 99).toJson());
    expect(await store.advanceProgress(version(24, subject: null)), isTrue);
    expect(store.entries.single.toJson(), version(24, subject: 99).toJson());
    final row = (await history()).single;
    expect(row.recordId, id);
    expect(row.toHistoryRow(), store.entries.single.toJson());
  });

  test('legacy revision ID requires complete evidence before cold write', () async {
    const id = 'local-r-d68106f9263ac3a20e3b32cd9706e374ca244283e85aa6dc5419081ab9f23da2';
    await store.upsert(version(11));
    raw.execute('UPDATE watch_history SET record_id=?', [id]);
    await coldWrite([version(19, rev: null, subject: null)]);
    expect((await history()).single.toHistoryRow(), version(11).toJson());
    await coldWrite([version(20)]);
    final row = (await history()).single;
    expect(row.recordId, id);
    expect(row.toHistoryRow(), version(20).toJson());
  });

  int position(String id) =>
      raw.select(
            "SELECT json_extract(history,'\$.lastPositionMs') AS pos FROM watch_history WHERE record_id=?",
            [id],
          ).single['pos']
          as int;

  Future<void> seedUnrelated() async {
    await seed(2001);
    raw.execute("UPDATE watch_history SET history='bad-json' WHERE record_id='id0'");
  }

  for (final legacy in [false, true]) {
    test('2000 unrelated rows: hashless revision allocation legacy=$legacy', () async {
      await seedUnrelated();
      const id = 'local-r-ece7838edd18ea79ccf755a5d0b63ac7e1f9afef3968f4355efea5096862f161';
      final old = version(11, episode: 2, rev: null, hash: hashB);
      if (legacy) {
        raw.execute('INSERT INTO watch_history(record_id, opened_us, history) VALUES(?,?,?)',
            [id, old.lastOpenedAt.microsecondsSinceEpoch, jsonEncode(old.toJson())]);
      }
      final plan = raw.select('EXPLAIN QUERY PLAN $legacyHistoryProbeSql', ['[]'])
          .map((r) => r['detail']).join(' | ');
      expect(plan, contains('SEARCH watch_history USING COVERING INDEX sqlite_autoindex_watch_history_1'));
      expect(plan, isNot(contains('SCAN watch_history')));
      final next = version(20, episode: 2);
      await withCold((writer) async {
        final before = debugVersionConfirmationDigestCalls;
        final clock = Stopwatch()..start();
        await writer.upsert(next);
        final us = clock.elapsedMicroseconds;
        // ignore: avoid_print
        print('history unrelated=2000 hashless legacy=$legacy us=$us');
        expect(us, lessThan(6000));
        expect(debugVersionConfirmationDigestCalls, before);
        expect(writer.entries, hasLength(legacy ? 0 : 1));
      });
      final row = raw.select('SELECT * FROM watch_history WHERE opened_us > ?',
          [entry(0).lastOpenedAt.microsecondsSinceEpoch]).single;
      expect(row['record_id'], legacy ? equals(id) : startsWith('local-p-'));
      expect(jsonDecode(row['history'] as String), (legacy ? old : next).toJson());
      if (legacy) {
        await coldWrite([version(24, episode: 2, hash: hashB)]);
        expect(position(id), 24000);
      }
      expect(raw.select('SELECT COUNT(*) FROM watch_history').single.values.single, 2002);
    });
  }

  test('compatible series enrichment retains both owners without peer cleanup', () async {
    final id = await seedHashedPair(version(11, episode: 2, hash: hashB, series: null));
    final digest = (await history()).first.metadata[digestField];
    expect(digest, isNotNull);
    raw.execute("INSERT INTO watch_history(record_id, opened_us, history) VALUES('bad',0,'bad-json')");
    final next = version(20, episode: 2, hash: hashB);
    await store.upsert(next);
    expect(paired(store, next), isTrue);
    raw.execute("DELETE FROM watch_history WHERE record_id='bad'");
    final rows = await history();
    expect(rows.singleWhere((r) => r.recordId == id).toHistoryRow(), {...next.toJson(), digestField: digest});
    expect(rows.map((r) => r.metadata[digestField]), [digest, digest]);
    expect(sides(), 2);
    expect(paired(await openReader(), next), isTrue);
  });

  test('remote manual rebind wins over a stale local mapping on progress', () async {
    final target = version(11);
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(target);
    ManualBangumiSeriesBinding binding(int id) => ManualBangumiSeriesBinding(
      seriesScopeKey: scope,
      bangumiSubjectId: id,
      bangumiChineseTitle: 'bound-$id',
      updatedAtUtcIso: target.lastOpenedAt.toIso8601String(),
    );
    await store.upsert(target);
    await store.applyManualBangumiBinding(target, binding(42));
    final id = (await history()).single.recordId;
    final remote = await openReader();
    expect(remote.manualBangumiBindings[scope], binding(42));
    await remote.applyManualBangumiBinding(remote.entries.single, binding(99));
    expect(store.manualBangumiBindings[scope], binding(42));
    await store.upsert(version(20, subject: 99));
    final expected = {...version(20, subject: 99).toJson(), 'bangumiChineseTitle': 'bound-99'};
    final row = (await history()).single;
    expect(row.recordId, id);
    expect(row.toHistoryRow(), expected);
    expect(store.entries.single.toJson(), expected);
    expect(store.manualBangumiBindings[scope], binding(99));
    expect((await openReader()).manualBangumiBindings[scope], binding(99));
  });

  test('2000 unrelated rows: production ID and range queries use the PK', () async {
    await seedUnrelated();
    raw.execute("UPDATE watch_history SET record_id='local-p-test~ab' WHERE record_id='id2'");
    await db.transaction<void>((tx) async {
      final ids = {'id1'};
      final prefixes = {'local-p-test'};
      final rows = await SqliteLibraryRepository.watchHistoryByIds(tx, ids, prefixes: prefixes);
      expect(rows.keys, unorderedEquals(['id1', 'local-p-test~ab']));
      late String plan;
      await historyByIds(tx, ids, (sql, [List<Object?> args = const []]) async {
        plan = raw.select('EXPLAIN QUERY PLAN $sql', args)
            .map((r) => r['detail']).join(' | ');
        return [];
      }, (_) => fail('unexpected decode'), prefixes: prefixes);
      const index = 'USING INDEX sqlite_autoindex_watch_history_1';
      expect(plan, contains('SEARCH watch_history $index (record_id=?)'));
      expect(plan, contains('SEARCH w $index (record_id>? AND record_id<?)'));
      expect(plan, isNot(matches(RegExp(r'SCAN (watch_history|w)\b'))));
    });
  });

  test('exact and range overlap decodes each physical watch record once', () async {
    await seed(2);
    raw.execute("UPDATE watch_history SET record_id='local-p-test~ab' WHERE record_id='id0'");
    final records = {for (final row in await history()) row.recordId: row};
    await db.transaction<void>((tx) async {
      final decoded = <String>[];
      final saved = await historyByIds(tx, records.keys.toSet(), (sql, [List<Object?> args = const []]) async {
        final matches = raw.select(sql, args);
        expect(matches, hasLength(3));
        return [for (final row in matches) Map<String, Object?>.of(row)];
      }, (row) {
        final id = row['record_id'] as String;
        decoded.add(id);
        return records[id]!;
      }, prefixes: {'local-p-test'});
      expect(saved, records);
      expect(decoded, unorderedEquals(records.keys));
    });
  });

  test('B29 cold saves among 2000 unrelated rows and bad JSON', () async {
    await seedUnrelated();
    await coldWrite([version(11, hash: hashA)]);
    final times = <int>[];
    final ids = <String>[];
    final actual = <Object?>[];
    final expected = <Map<String, Object?>>[];
    for (final (t, subject, hash) in [
      (20, null, null),
      (24, 42, hashB),
      (26, null, null),
      (27, 99, hashC),
      (28, null, hashB),
    ]) {
      final next = version(t, episode: 2, subject: subject, hash: hash);
      await withCold((writer) async {
        final before = debugVersionConfirmationDigestCalls;
        final clock = Stopwatch()..start();
        await writer.upsert(next);
        times.add(clock.elapsedMicroseconds);
        final calls = debugVersionConfirmationDigestCalls - before;
        // ignore: avoid_print
        print('history unrelated=2000 cold=$t us=${times.last} confirmation_sha256=$calls');
        expect(calls, 0);
        final row = raw.select('SELECT * FROM watch_history WHERE opened_us=?',
            [next.lastOpenedAt.microsecondsSinceEpoch]).single;
        ids.add(row['record_id'] as String);
        actual.add(jsonDecode(row['history'] as String));
        expected.add(t == 20 || t == 27 ? next.toJson() : version(t, episode: 2, hash: hashB).toJson());
        if (t == 28) await writer.remove(next.locator);
      });
    }
    expect(actual, expected);
    final id = ids.first;
    expect(ids, [id, id, id, isNot(id), id]);
    expect(raw.select('SELECT record_id FROM watch_history WHERE record_id=?', [id]), isEmpty);
    expect(raw.select('SELECT COUNT(*) FROM watch_history').single.values.single, 2003);
    expect(times, everyElement(lessThan(6000)));
  });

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

  // B27 covers interleaved connections and a late save after remote deletion.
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
    // B28: the failed digest change must still be dirty on the next save.
    raw.execute('DROP TRIGGER fail_second');
    await store.upsert(entry(2, t: 10));
    expect(sides(), 0);
    expect(confirmed(await openReader()), isFalse);
  });
  for (final n in [24, 100, 500, 1000, 2000]) {
    test(
      'save $n partitions with zero, one, multiple and revoked confirmations',
      () async {
        await seed(n);
        final samples = <String, int>{};
        Future<void> measure(String phase, int t) async {
          final before = debugVersionConfirmationDigestCalls;
          final clock = Stopwatch()..start();
          await store.upsert(entry(0, t: t));
          clock.stop();
          final calls = debugVersionConfirmationDigestCalls - before;
          final us = clock.elapsedMicroseconds;
          samples[phase] = us;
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
        if (n == 2000) {
          expect(samples.values, everyElement(lessThan(6000)), reason: '$samples');
        }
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

  Future<List<(String, List<Object?>)>> observeProgress(Future<void> Function() run) async {
    final queries = <(String, List<Object?>)>[];
    debugLibraryQueryObserver = (sql, args) => queries.add((sql, List.of(args)));
    try {
      await run();
    } finally {
      debugLibraryQueryObserver = null;
    }
    return queries;
  }

  LibraryWatchRecord watch(String id, int t, {bool remote = false}) => LibraryWatchRecord(
    recordId: id, lastOpenedAt: DateTime.utc(2026).add(Duration(seconds: t)),
    lastPositionMs: t, durationMs: 100, displayTitle: 'Entry $id',
    sourceKey: remote ? (endpointId: 'source', providerItemId: 'episode') : null,
    seriesCanonicalId: remote ? 'series' : null,
  );

  test('watch upsert preserves the primary index on a progress update', () async {
    final initial = watch('a', 20, remote: true);
    await db.transaction((tx) => tx.putWatch(initial));
    final next = watch('a', 24);
    final observed = await observeProgress(() => db.transaction((tx) => tx.putWatch(next)));
    final (sql, args) = observed.single;
    final root = raw.select("SELECT rootpage FROM sqlite_schema "
        "WHERE name='sqlite_autoindex_watch_history_1'").single['rootpage'];
    final plan = raw.select('EXPLAIN $sql', args);
    final cursor = plan.singleWhere((r) => r['opcode'] == 'OpenWrite' && r['p2'] == root)['p1'];
    final primary = plan.where((r) => r['p1'] == cursor).map((r) => r['opcode']);
    expect(primary, isNot(contains('IdxDelete')));
    expect(primary.where((op) => op == 'IdxInsert'), hasLength(1));
    final row = raw.select('SELECT * FROM watch_history').single;
    expect(row['record_id'], 'a');
    expect([row['endpoint_id'], row['provider_item_id'], row['series_id']], [null, null, null]);
    expect(row['opened_us'], next.lastOpenedAt.microsecondsSinceEpoch);
    expect(jsonDecode(row['history'] as String), next.toHistoryRow());
  });

  test('watch upsert exposes a void future even for an expired writer', () async {
    late Future<void> Function() expired;
    await db.transaction<void>((tx) async {
      expired = () => tx.putWatch(watch('a', 20));
    });
    var handled = false;
    await expired().catchError((Object e) {
      expect(e, isA<StateError>());
      handled = true;
    });
    expect(handled, isTrue);
  });

  test('watch upsert rejects a non-identity conflict and rolls back prior writes', () async {
    await db.transaction((tx) => tx.putWatch(watch('a', 20)));
    raw.execute('CREATE UNIQUE INDEX collision ON watch_history(opened_us)');
    await expectLater(db.transaction((tx) async {
      await tx.putWatch(watch('b', 21));
      await tx.putWatch(watch('c', 20));
    }), throwsA(isA<LibrarySqliteFailure>().having(
        (e) => e.extendedResultCode, 'SQLITE_CONSTRAINT_UNIQUE', 2067)));
    final retained = (await history()).single;
    expect(retained.recordId, 'a');
    expect(retained.lastPositionMs, 20);
    await db.transaction((tx) => tx.putWatch(watch('b', 21)));
    expect((await history()).map((r) => r.recordId), unorderedEquals(['a', 'b']));
  });

  for (final legacy in [false, true]) {
    test('cold allocation checks the global legacy range within the same read legacy=$legacy', () async {
      await seedUnrelated();
      await coldWrite([version(11, hash: hashA)]);
      const id = 'local-r-ece7838edd18ea79ccf755a5d0b63ac7e1f9afef3968f4355efea5096862f161';
      final old = version(11, episode: 2, rev: null, hash: hashB);
      if (legacy) {
        raw.execute('INSERT INTO watch_history(record_id, opened_us, history) VALUES(?,?,?)',
            [id, old.lastOpenedAt.microsecondsSinceEpoch, jsonEncode(old.toJson())]);
      }
      final next = version(20, episode: 2, subject: null);
      await withCold((writer) async {
        final queries = await observeProgress(() => writer.upsert(next));
        expect(writer.entries, hasLength(legacy ? 0 : 1));
        expect(queries.map((q) => q.$1.trim().split(' ').first),
            legacy ? ['SELECT', 'SELECT'] : ['SELECT', 'INSERT']);
        final (sql, args) = queries.first;
        final plan = raw.select('EXPLAIN QUERY PLAN $sql', args).map((r) => r['detail']).join(' | ');
        expect(plan, isNot(matches(RegExp(r'\bSCAN\b'))));
        expect(plan, contains('SEARCH watch_history USING COVERING INDEX sqlite_autoindex_watch_history_1'));
      });
      expect(raw.select('SELECT COUNT(*) FROM watch_history').single.values.single, 2003);
      if (legacy) {
        expect(raw.select('SELECT history FROM watch_history WHERE record_id=?', [id]).single['history'],
            jsonEncode(old.toJson()));
      } else {
        final row = raw.select('SELECT * FROM watch_history WHERE opened_us=?',
            [next.lastOpenedAt.microsecondsSinceEpoch]).single;
        expect(jsonDecode(row['history'] as String), next.toJson());
      }
    });
  }

  test('cold existing revision reads live bindings and both history indexes in one request', () async {
    await seedUnrelated();
    for (final sample in [
      version(11, hash: hashA),
      version(20, episode: 2, subject: null),
      version(24, episode: 2, hash: hashB),
      version(26, episode: 2, subject: null),
      version(27, episode: 2, subject: 99, hash: hashC),
    ]) {
      await coldWrite([sample]);
    }
    final saved = raw.select('SELECT record_id FROM watch_history WHERE opened_us=?',
        [entry(0, t: 26).lastOpenedAt.microsecondsSinceEpoch]).single['record_id'];
    final next = version(28, episode: 2, subject: null, hash: hashB);
    late List<(String, List<Object?>)> queries;
    await withCold((writer) async {
      queries = await observeProgress(() => writer.upsert(next));
    });
    final reopened = sqlite3.open(data.child('library/vela.db'));
    try {
      final row = reopened.select('SELECT * FROM watch_history WHERE record_id=?', [saved]).single;
      expect(jsonDecode(row['history'] as String), version(28, episode: 2, hash: hashB).toJson());
      expect(reopened.select('SELECT count(*) FROM watch_history').single.values.single, 2004);
    } finally {
      reopened.close();
    }
    expect(queries.map((q) => q.$1.trim().split(' ').first), ['SELECT', 'INSERT']);
    final (sql, args) = queries.first;
    expect('?'.allMatches(sql), hasLength(args.length));
    final plan = raw.select('EXPLAIN QUERY PLAN $sql', args).map((r) => r['detail']).join(' | ');
    expect(plan, isNot(matches(RegExp(r'\bSCAN\b'))));
    expect(plan, contains('SEARCH manual_bangumi_bindings USING INDEX sqlite_autoindex_manual_bangumi_bindings_1'));
    const pk = 'USING INDEX sqlite_autoindex_watch_history_1';
    expect(plan, contains('SEARCH watch_history $pk (record_id=?)'));
    expect(plan, contains('SEARCH w $pk (record_id>? AND record_id<?)'));
  });

  ManualBangumiSeriesBinding liveBinding(String scope) => ManualBangumiSeriesBinding(
    seriesScopeKey: scope,
    bangumiSubjectId: 99,
    bangumiChineseTitle: 'bound-99',
    updatedAtUtcIso: DateTime.utc(2026).toIso8601String(),
  );

  test('a live binding expands the legacy key set before choosing the physical row', () async {
    final bound = version(11, episode: 2, hash: hashB, subject: 99);
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(bound);
    final extra = historyBindingIds(historyEvidence(bound.locator, bound.localFileRevision, bound.episodeIdentity));
    await coldWrite([bound]);
    raw.execute('UPDATE watch_history SET record_id=?', [extra.first]);
    await db.transaction((tx) => tx.setManualBangumiBinding(scope, liveBinding(scope)));
    await withCold((writer) async {
      final next = version(28, episode: 2, hash: hashB, subject: null);
      final queries = await observeProgress(() => writer.upsert(next));
      expect(queries, hasLength(3));
      expect(queries.first.$1, contains('manual_bangumi_bindings'));
      expect(queries.first.$1, contains('watch_history'));
      expect(queries.first.$2, isNot(contains(extra.first)));
      expect(queries[1].$2, containsAll(extra));
      expect(queries.last.$1, startsWith('INSERT INTO watch_history'));
      expect(writer.entries.single.bangumiSubjectId, 99);
    });
    final row = (await history()).single;
    expect(row.recordId, extra.first);
    expect(row.lastPositionMs, 28000);
    final reopened = await openReader();
    expect(reopened.entries.single.bangumiChineseTitle, 'bound-99');
    expect(reopened.manualBangumiBindings[scope], liveBinding(scope));
  });

  test('an invalid live binding rolls back and the next progress write still commits', () async {
    final old = version(11, hash: hashB);
    await store.upsert(old);
    final saved = store.entries.single;
    final id = (await history()).single.recordId;
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(old);
    raw.execute("INSERT INTO manual_bangumi_bindings(scope,payload) VALUES(?,'{')", [scope]);
    final next = version(28, hash: hashB);
    await expectLater(store.upsert(next), throwsA(isA<FormatException>()));
    expect(store.entries.single, same(saved));
    expect(position(id), 11000);
    raw.execute('DELETE FROM manual_bangumi_bindings WHERE scope=?', [scope]);
    await store.upsert(next);
    expect(position(id), 28000);
    expect((await openReader()).entries.single.toJson(), next.toJson());
  });

  test('empty or oversized progress reads keep the separate scoped lookup', () async {
    const scope = 'folder:b';
    await db.transaction<void>((tx) async {
      await tx.setManualBangumiBinding(scope, liveBinding(scope));
      for (final scopes in [<String>{}, {''}, {scope}]) {
        final queries = await observeProgress(() async {
          final read = await SqliteLibraryRepository.progressInputs(
            tx, scopes, {for (var i = 0; i < 501; i++) 'key-$i'}, {'prefix'},
          );
          expect(read.history, isNull);
          expect(read.expanded, isNull);
          expect(read.legacyAbsent, isFalse);
          expect(read.bindings[scope], scopes.contains(scope) ? liveBinding(scope) : null);
        });
        if (scopes.contains(scope)) {
          expect(queries.single.$1, isNot(contains('watch_history')));
        } else {
          expect(queries, isEmpty);
        }
      }
    });
  });

  test('the combined statement decodes overlapping exact and range rows once', () async {
    await seed(2);
    raw.execute("UPDATE watch_history SET record_id='local-p-test~ab' WHERE record_id='id0'");
    final records = {for (final row in await history()) row.recordId: row};
    await db.transaction<void>((tx) async {
      final decoded = <String>[];
      final read = await readProgressInputs(tx, (sql, [List<Object?> args = const []]) async {
        final matches = raw.select(sql, args);
        expect(matches, hasLength(3));
        return [for (final row in matches) Map<String, Object?>.of(row)];
      }, {'folder:b'}, records.keys.toSet(), {'local-p-test'}, (row) {
        final id = row['record_id'] as String;
        decoded.add(id);
        return records[id]!;
      });
      expect(read.bindings, isEmpty);
      expect(read.legacyAbsent, isTrue);
      expect(decoded, isEmpty);
      expect(read.history!(), records);
      expect(decoded, unorderedEquals(records.keys));
    });
  });

  void Function() addUnrelatedLegacy() {
    const marker = 'local-r-unrelated';
    final other = entry(77);
    final payload = jsonEncode(other.toJson());
    raw.execute('INSERT INTO watch_history(record_id, opened_us, history) VALUES(?,?,?)',
        [marker, other.lastOpenedAt.microsecondsSinceEpoch, payload]);
    return () {
      final row = raw.select('SELECT opened_us, history FROM watch_history WHERE record_id=?', [marker]).single;
      expect(row.values, [other.lastOpenedAt.microsecondsSinceEpoch, payload]);
      raw.execute('DELETE FROM watch_history WHERE record_id=?', [marker]);
    };
  }

  test('cold rebind skips only proven absent legacy keys in the live snapshot', () async {
    final bound = version(10, subject: 99);
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(bound);
    await coldWrite([bound]);
    final id = (await history()).single.recordId;
    final extra = historyBindingIds(historyEvidence(bound.locator, bound.localFileRevision, bound.episodeIdentity));
    expect(id, startsWith('local-p-'));
    expect(raw.select("SELECT 1 FROM watch_history WHERE record_id GLOB 'local-r-*'"), isEmpty);
    await db.transaction((tx) => tx.setManualBangumiBinding(scope, liveBinding(scope)));
    for (final t in [24, 26]) {
      final next = version(t);
      final keys = historyIds(historyEvidence(next.locator, next.localFileRevision, next.episodeIdentity));
      await withCold((writer) async {
        final queries = await observeProgress(() => writer.upsert(next));
        expect(queries.map((q) => q.$1.trim().split(' ').first), ['SELECT', 'INSERT']);
        final (sql, args) = queries.first;
        expect(args.where(extra.contains), isEmpty);
        expect(args, containsAll(['${keys.prefix}~', '${keys.prefix}~~', ...keys.exact]));
        final plan = raw.select('EXPLAIN QUERY PLAN $sql', args).map((r) => r['detail']).join(' | ');
        expect(plan, isNot(matches(RegExp(r'\bSCAN\b'))));
        expect(plan, contains('SEARCH watch_history USING INDEX sqlite_autoindex_watch_history_1 (record_id=?)'));
        expect(plan, contains('SEARCH manual_bangumi_bindings USING INDEX sqlite_autoindex_manual_bangumi_bindings_1'));
        expect(plan, contains('SEARCH w USING INDEX sqlite_autoindex_watch_history_1 (record_id>? AND record_id<?)'));
        expect(plan, contains('SEARCH watch_history USING COVERING INDEX sqlite_autoindex_watch_history_1'));
        expect(raw.select(sql, args).where((r) => r['record_id'] == id), hasLength(1));
        expect(writer.entries.single.bangumiSubjectId, 99);
      });
      expect((await history()).single.recordId, id);
      final reopened = (await openReader()).entries.single;
      expect(reopened.lastPosition.inSeconds, t);
      expect(reopened.bangumiSubjectId, 99);
    }
  });

  test('cold rebind reads the physical range once while retaining all legacy keys', () async {
    final bound = version(10, subject: 99);
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(bound);
    final extra = historyBindingIds(historyEvidence(bound.locator, bound.localFileRevision, bound.episodeIdentity));
    await coldWrite([bound]);
    final id = (await history()).single.recordId;
    await db.transaction((tx) => tx.setManualBangumiBinding(scope, liveBinding(scope)));
    for (final t in [24, 26]) {
      final verifyLegacy = addUnrelatedLegacy();
      final next = version(t);
      final keys = historyIds(historyEvidence(next.locator, next.localFileRevision, next.episodeIdentity));
      await withCold((writer) async {
        final queries = await observeProgress(() => writer.upsert(next));
        expect(queries.map((q) => q.$1.trim().split(' ').first), ['SELECT', 'SELECT', 'INSERT']);
        final (initial, params) = queries.first;
        final (second, args) = queries[1];
        expect(params, containsAll(['${keys.prefix}~', '${keys.prefix}~~', ...keys.exact]));
        expect(args, containsAll([...keys.exact, ...extra]));
        for (final (sql, values) in queries.take(2)) {
          final plan = raw.select('EXPLAIN QUERY PLAN $sql', values).map((r) => r['detail']).join(' | ');
          expect(plan, isNot(matches(RegExp(r'\bSCAN\b'))));
          expect(plan, contains('SEARCH watch_history USING INDEX sqlite_autoindex_watch_history_1 (record_id=?)'));
        }
        expect(raw.select(initial, params).where((r) => r['record_id'] == id), hasLength(1));
        expect(raw.select(second, args), isEmpty);
        expect(args, unorderedEquals({...keys.exact, ...extra}));
        expect(second, isNot(contains('record_id >= ?')));
        expect(writer.entries.single.bangumiSubjectId, 99);
      });
      verifyLegacy();
      expect((await history()).single.recordId, id);
      expect((await openReader()).entries.single.lastPosition.inSeconds, t);
    }
  });

  test('an added exact key keeps its ID ahead of a matching physical copy in the range', () async {
    final bound = version(11, hash: hashB, subject: 99);
    final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(bound);
    final legacy = historyBindingIds(historyEvidence(bound.locator, bound.localFileRevision, bound.episodeIdentity)).first;
    await coldWrite([bound]);
    final range = (await history()).single.recordId;
    raw.execute(
      'INSERT INTO watch_history SELECT ?, endpoint_id, provider_item_id, series_id, opened_us, history '
      'FROM watch_history WHERE record_id=?',
      [legacy, range],
    );
    await db.transaction((tx) => tx.setManualBangumiBinding(scope, liveBinding(scope)));
    await withCold((writer) async {
      final queries = await observeProgress(() => writer.upsert(version(24, hash: hashB)));
      expect(queries.map((q) => q.$1.trim().split(' ').first), ['SELECT', 'SELECT', 'DELETE', 'INSERT']);
      expect(queries[2].$2, [range]);
    });
    expect((await history()).single.recordId, legacy);
    expect((await openReader()).entries.single.lastPosition.inSeconds, 24);
  });

  test('expanded reads preserve exact-first order and decode once across the batch boundary', () async {
    await seed(3);
    raw.execute("UPDATE watch_history SET record_id='local-p-test~a' WHERE record_id='id0'");
    raw.execute("UPDATE watch_history SET record_id='local-p-test~b' WHERE record_id='id2'");
    final records = {for (final row in await history()) row.recordId: row};
    await db.transaction<void>((tx) async {
      for (final mode in ['one batch', 'overflow', 'changed range', 'dropped key']) {
        final ids = {'local-p-test~a', for (var i = 0; i < 498; i++) 'missing-$i'};
        final decoded = <String>[];
        final statements = <String>[];
        final read = await readProgressInputs(tx, (sql, [List<Object?> args = const []]) async {
          statements.add(sql);
          return [for (final row in raw.select(sql, args)) Map<String, Object?>.of(row)];
        }, {'folder:b'}, ids, {'local-p-test'}, (row) {
          final id = row['record_id'] as String;
          decoded.add(id);
          return records[id]!;
        });
        expect(decoded, isEmpty);
        ids.add('id1');
        if (mode == 'overflow') ids.add('extra');
        if (mode == 'dropped key') ids.remove('local-p-test~a');
        final ranges = mode == 'changed range' ? {'other'} : {'local-p-test'};
        final actual = await read.expanded!(ids, ranges);
        final expected = await SqliteLibraryRepository.watchHistoryByIds(tx, ids, prefixes: ranges);
        expect(actual.keys.toList(), expected.keys.toList(), reason: mode);
        expect(decoded, expected.keys.toList(), reason: mode);
        expect(statements, hasLength(mode == 'overflow' ? 3 : 2), reason: mode);
        expect(statements[1].contains('record_id >= ?'), mode != 'one batch', reason: mode);
      }
    });
  });

  for (final failure in ['initial read', 'second read', 'range JSON', 'single range JSON', 'exact JSON']) {
    test('rebind rolls back on $failure failure and the next write recovers', () async {
      final bound = version(11, hash: hashB, subject: 99);
      final scope = LocalWatchHistoryStore.primaryScopeKeyForEntry(bound);
      await coldWrite([bound]);
      if (failure == 'exact JSON') {
        final keys = historyBindingIds(historyEvidence(bound.locator, bound.localFileRevision, bound.episodeIdentity));
        raw.execute('UPDATE watch_history SET record_id=?', [keys.first]);
      }
      final id = (await history()).single.recordId;
      final saved = raw.select('SELECT history FROM watch_history').single['history'];
      await db.transaction((tx) => tx.setManualBangumiBinding(scope, liveBinding(scope)));
      final verifyLegacy = failure == 'second read' || failure == 'range JSON' ? addUnrelatedLegacy() : null;
      final corrupt = failure.endsWith('JSON');
      if (corrupt) raw.execute("UPDATE watch_history SET history='{' WHERE record_id=?", [id]);
      List<List<Object?>> snapshot() => raw.select('SELECT * FROM watch_history ORDER BY record_id')
          .map((row) => row.values.toList()).toList();
      final before = snapshot();
      expect(before, hasLength(verifyLegacy == null ? 1 : 2));
      var reads = 0;
      debugLibraryQueryObserver = (sql, args) {
        if (!sql.startsWith('SELECT')) return;
        reads++;
        if (!corrupt && reads == (failure == 'initial read' ? 1 : 2)) throw StateError(failure);
      };
      try {
        await expectLater(store.upsert(version(24, hash: hashB)), corrupt ? throwsFormatException : throwsStateError);
      } finally {
        debugLibraryQueryObserver = null;
      }
      expect(reads, failure == 'initial read' || failure == 'single range JSON' ? 1 : 2);
      expect(store.entries, isEmpty);
      expect(store.manualBangumiBindings, isEmpty);
      expect(snapshot(), before);
      expect(raw.select('SELECT history FROM watch_history WHERE record_id=?', [id]).single['history'], corrupt ? '{' : saved);
      if (corrupt) raw.execute('UPDATE watch_history SET history=? WHERE record_id=?', [saved, id]);
      await store.upsert(version(26, hash: hashB));
      verifyLegacy?.call();
      expect((await history()).single.recordId, id);
      expect(position(id), 26000);
      expect((await openReader()).entries.single.bangumiSubjectId, 99);
    });
  }

  test('a busy progress BEGIN never enters the observer or writer', () async {
    var observed = 0, entered = 0;
    raw.execute('BEGIN IMMEDIATE');
    debugLibraryQueryObserver = (_, _) => observed++;
    try {
      final attempt = SqliteLibraryRepository.saveHistory(
        db, {'scope'}, {'id'}, {'prefix'}, (tx, read) async {
          entered++;
          return true;
        },
      );
      await expectLater(attempt, throwsA(isA<LibrarySqliteFailure>().having(
          (e) => e.resultCode, 'SQLITE_BUSY', 5)));
    } finally {
      debugLibraryQueryObserver = null;
      raw.execute('ROLLBACK');
    }
    expect([observed, entered], [0, 0]);
    await store.upsert(version(11, hash: hashA));
    expect((await history()).single.lastPositionMs, 11000);
  });

  test('the progress observer holds the write lock and can abort before decoding', () async {
    await store.upsert(version(11, hash: hashA));
    final saved = store.entries.single;
    final id = (await history()).single.recordId;
    final stop = StateError('stop at first read');
    var observed = 0;
    debugLibraryQueryObserver = (sql, args) {
      observed++;
      expect(sql, contains('manual_bangumi_bindings'));
      expect(sql, contains('watch_history'));
      expect('?'.allMatches(sql), hasLength(args.length));
      expect(() => raw.execute('BEGIN IMMEDIATE'),
          throwsA(isA<SqliteException>().having((e) => e.resultCode, 'SQLITE_BUSY', 5)));
      throw stop;
    };
    try {
      await expectLater(store.upsert(version(22, hash: hashA)), throwsA(same(stop)));
    } finally {
      debugLibraryQueryObserver = null;
      if (!raw.autocommit) raw.execute('ROLLBACK');
    }
    expect(observed, 1);
    expect(store.entries.single, same(saved));
    expect(position(id), 11000);
    await store.upsert(version(23, hash: hashA));
    expect(position(id), 23000);
  });

  for (final firstRead in [true, false]) {
    test('SQLite ${firstRead ? 'batch read' : 'upsert'} failure releases the progress lock', () async {
      await store.upsert(version(11, hash: hashB));
      final saved = store.entries.single;
      final id = (await history()).single.recordId;
      if (firstRead) {
        raw.execute('ALTER TABLE manual_bangumi_bindings RENAME COLUMN payload TO unavailable');
      } else {
        raw.execute("CREATE TRIGGER reject_progress BEFORE INSERT ON watch_history "
            "BEGIN SELECT RAISE(ABORT, 'reject progress'); END");
      }
      final queries = await observeProgress(() async {
        await expectLater(store.upsert(version(22, hash: hashB)), throwsA(
          isA<LibrarySqliteFailure>().having((e) => e.resultCode, 'SQLite result', firstRead ? 1 : 19),
        ));
      });
      expect(queries.map((q) => q.$1.split(' ').first), firstRead ? ['SELECT'] : ['SELECT', 'INSERT']);
      expect(store.entries.single, same(saved));
      expect(position(id), 11000);
      if (firstRead) {
        raw.execute('ALTER TABLE manual_bangumi_bindings RENAME COLUMN unavailable TO payload');
      } else {
        raw.execute('DROP TRIGGER reject_progress');
      }
      await store.upsert(version(23, hash: hashB));
      expect(position(id), 23000);
      expect((await openReader()).entries.single.lastPosition, const Duration(seconds: 23));
    });
  }

  test('a failed progress callback rolls back completed writes and expires both closures', () async {
    late Future<void> Function() writeAgain;
    late Future<Map<String, LibraryWatchRecord>> Function() expandAgain;
    final stop = StateError('after acknowledged write');
    await expectLater(SqliteLibraryRepository.saveHistory(
      db, {'scope'}, {'id'}, {'prefix'}, (tx, read) async {
        writeAgain = () => tx.putWatch(watch('id', 12));
        final expand = read!.expanded!;
        expandAgain = () => expand({'id', 'extra'}, {'prefix'});
        await expectLater(db.readSnapshot((v) => v.watchHistory()), throwsStateError);
        await tx.putWatch(watch('id', 11));
        expect((await tx.watchHistory()).single.lastPositionMs, 11);
        expect(raw.select('SELECT * FROM watch_history'), isEmpty);
        throw stop;
      },
    ), throwsA(same(stop)));
    expect(await history(), isEmpty);
    await expectLater(writeAgain(), throwsStateError);
    await expectLater(expandAgain(), throwsStateError);
    await store.upsert(version(23, hash: hashB));
    expect((await history()).single.lastPositionMs, 23000);
  });

  test('progress saves keep the original combined key limit', () async {
    for (final count in [499, 500]) {
      final ids = {for (var i = 0; i < count; i++) 'key-$i'};
      final queries = await observeProgress(() async {
        final saved = await SqliteLibraryRepository.saveHistory(db, {'scope'}, ids, {'prefix'}, (tx, read) async {
          expect(read!.history != null, count == 499);
          await tx.putWatch(watch('saved-$count', count));
          return true;
        });
        expect(saved, isTrue);
      });
      expect(queries.first.$1.contains('watch_history'), count == 499);
      expect(queries.last.$1, startsWith('INSERT INTO watch_history'));
    }
    expect((await history()).map((r) => r.recordId), unorderedEquals(['saved-499', 'saved-500']));
  });
}
