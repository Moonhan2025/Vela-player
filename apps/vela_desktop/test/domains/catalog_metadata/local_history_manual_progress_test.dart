import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi/local_history_merge.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_cursor_queries.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart' show LibrarySqliteFailure;
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

// Keep real commit/rollback, but force the public non-SQLite transaction path.
final class _Fallback extends Fake implements LibraryRepository {
  _Fallback(this.repo, {this.afterPut});
  final LibraryRepository repo;
  final void Function()? afterPut;
  @override Future<T> readSnapshot<T>(Future<T> Function(LibrarySnapshot) read) => repo.readSnapshot(read);
  @override Future<T> transaction<T>(Future<T> Function(LibraryTransaction) write) =>
      repo.transaction<T>((tx) => write(_Tx(tx, afterPut)));
}

final class _Tx extends Fake implements LibraryTransaction {
  _Tx(this.tx, [this.afterPut]);
  final LibraryTransaction tx;
  final void Function()? afterPut;
  int reads = 0;
  @override Future<ManualBindings> manualBangumiBindings() {
    reads++;
    return tx.manualBangumiBindings();
  }
  @override Future<List<LibraryWatchRecord>> watchHistory() => tx.watchHistory();
  @override Future<void> putWatch(LibraryWatchRecord watch) async {
    await tx.putWatch(watch);
    afterPut?.call();
  }
}

const _path = 'atlas/Atlas 01.mkv', _hash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
RecentWatchEntry _entry(int t, {int? subject = 42, String rev = 'rev1', String? hash,
    int episode = 1, String series = 'atlas', String path = _path, int? stamp}) =>
    RecentWatchEntry(locator: path, displayTitle: 'Atlas 01.mkv', episodeKey: 'atlas-1',
      lastPosition: Duration(seconds: t), duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026).add(Duration(seconds: stamp ?? t)),
      localFileRevision: rev, partialHash16Mb: hash, seriesKey: series,
      episodeNumber: episode, bangumiSubjectId: subject);

final _keys = LocalWatchHistoryStore.scopeKeysForEntry(_entry(1));
final _scope = _keys.first;
ManualBangumiSeriesBinding _binding(int id, [String? key]) => ManualBangumiSeriesBinding(
  seriesScopeKey: key ?? _scope, bangumiSubjectId: id, bangumiChineseTitle: 'Bound $id',
  updatedAtUtcIso: '2026-01-01T00:00:00Z',
);
Map<String, Object?> _bound(RecentWatchEntry e) =>
    {...e.toJson(), 'bangumiChineseTitle': 'Bound ${e.bangumiSubjectId}'};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SqliteLibraryRepository repo;
  late Database db;
  late LocalWatchHistoryStore a, b;
  LocalWatchHistoryStore cold() => LocalWatchHistoryStore(repository: repo);
  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-manual-');
    addTearDown(() => root.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    final remote = await SqliteLibraryRepository.open(data);
    addTearDown(remote.close);
    db = sqlite3.open(data.child('library/vela.db'));
    addTearDown(db.close);
    a = cold();
    b = LocalWatchHistoryStore(repository: remote);
    addTearDown(a.close);
    addTearDown(b.close);
  });

  test('identical titles share only parsed claims until replacement or close', () async {
    final first = _entry(1);
    final other = _entry(2, path: 'another/Atlas 01.mkv', subject: 88, rev: 'rev2');
    final claims = first.titleClaims;
    expect(other.titleClaims, same(claims));
    final left = LocalWatchHistoryStore.scopeKeysForEntry(first);
    final right = LocalWatchHistoryStore.scopeKeysForEntry(other);
    expect(left.first, isNot(right.first));
    await a.setManualBangumiBinding(_binding(42, left.first));
    await b.setManualBangumiBinding(_binding(88, right.first));
    await a.load();
    expect(a.findManualBangumiBindingForEntry(first)?.bangumiSubjectId, 42);
    expect(a.findManualBangumiBindingForEntry(other)?.bangumiSubjectId, 88);
    final next = RecentWatchEntry.fromJson({
      ...first.toJson(), 'displayTitle': 'Atlas S02E03.mkv',
    })!;
    expect(next.titleClaims.seasonNumber, 2);
    expect(next.titleClaims.episodeNumber, 3);
    final again = first.titleClaims;
    expect(again, isNot(same(claims)));
    expect(again.seasonNumber, claims.seasonNumber);
    expect(again.episodeNumber, claims.episodeNumber);
    await a.close();
    expect(first.titleClaims, isNot(same(again)));
  });

  void insert(String id, RecentWatchEntry e) => db.execute(
    'INSERT INTO watch_history(record_id,opened_us,history) VALUES(?,?,?)',
    [id, e.lastOpenedAt.microsecondsSinceEpoch, jsonEncode(e.toJson())]);
  Map<String, Object?> disk() => {for (final r in db.select('SELECT * FROM watch_history'))
    r['record_id'] as String: jsonDecode(r['history'] as String) as Map<String, Object?>};
  List<List<Object?>> rows(String table, [String where = '1']) =>
      db.select('SELECT * FROM $table WHERE $where ORDER BY 1').map((r) => r.values.toList()).toList();
  Future<String> seed({int t = 10, bool manual = true, String? hash}) async {
    await a.upsert(_entry(t, stamp: 1, hash: hash));
    if (manual) await a.applyManualBangumiBinding(a.entries.single, _binding(42));
    await Future.wait<void>([a.load(), b.load()]);
    return disk().keys.single;
  }
  Future<List<RecentWatchEntry>> rebind([bool clear = false]) => clear
      ? b.clearManualBangumiBindingForEntry(b.entries.single)
      : b.applyManualBangumiBinding(b.entries.single, _binding(99));
  void check(LocalWatchHistoryStore writer, String id, Map<String, Object?> expected) {
    expect(disk(), {id: expected});
    expect(writer.entries.single.toJson(), expected);
  }
  String plan(String sql, List<Object?> args) {
    final details = db.select('EXPLAIN QUERY PLAN $sql', args).map((r) => r['detail']).join(' | ');
    expect(details, isNot(matches(RegExp(r'\bSCAN\b'))), reason: '$sql $details');
    return details;
  }
  final queries = <(String, List<Object?>)>[];
  Future<String> observe(Future<void> Function() action) async {
    final plans = <String>[];
    queries.clear();
    debugLibraryQueryObserver = (sql, args) => queries.add((sql, List.of(args)));
    try {
      await action();
    } finally {
      debugLibraryQueryObserver = null;
      plans.addAll(queries.map((q) => plan(q.$1, q.$2)));
    }
    return plans.join(' | ');
  }

  Future<T> pending<T>(Future<T> Function() write, void Function() inspect, {String? removeId}) async {
    final ready = Completer<void>(), gate = Completer<void>();
    final holding = repo.m4Transaction((tx) async {
      ready.complete();
      await gate.future;
      if (removeId != null) await tx.removeWatch(removeId);
    });
    await ready.future;
    final result = write();
    try {
      await Future<void>.delayed(Duration.zero);
      inspect();
    } finally {
      gate.complete();
      await holding;
    }
    return result;
  }

  test('pending insert is visible only in the progress views until commit', () async {
    final input = _entry(120);
    await pending(() => a.upsert(input), () {
      expect(a.entries.single.toJson(), input.toJson());
      expect(a.seriesEntries.single, same(a.entries.single));
      expect(a.findByLocator(_path), isNull);
      expect(a.entriesInSameSeries(input), isEmpty);
      expect(disk(), isEmpty);
    });
    check(a, disk().keys.single, input.toJson());
    expect(a.findByLocator(_path), same(a.entries.single));
  });
  test('pending replacement inherits locally then converges to the disk binding', () async {
    final id = await seed(hash: _hash);
    final original = a.entries.single;
    await rebind();
    await pending(() => a.upsert(_entry(30, subject: 99)), () {
      expect(a.entries.single.toJson(), _bound(_entry(30, hash: _hash)));
      expect(a.findByLocator(_path, partialHash16Mb: _hash), same(original));
      expect(a.entriesInSameSeries(original).single, same(original));
      expect(a.manualBangumiBindings, {_scope: _binding(42)});
    });
    check(a, id, _bound(_entry(30, subject: 99, hash: _hash)));
    expect(a.findByLocator(_path, partialHash16Mb: _hash), same(a.entries.single));
    await a.clearManualBangumiBindingForEntry(a.entries.single);
    final cleared = _entry(31, subject: null, hash: _hash).toJson();
    await pending(() => a.upsert(_entry(31, subject: 99)), () => expect(a.entries.single.toJson(), cleared));
    check(a, id, cleared);
  });
  test('pending progress rolls back when the preceding transaction deletes its ID', () async {
    final id = await seed();
    final original = a.entries.single;
    final accepted = await pending(() => a.advanceProgress(_entry(30)), () {
      expect(a.entries.single.lastPosition.inSeconds, 30);
    }, removeId: id);
    expect(accepted, isFalse);
    expect(a.entries.single, same(original));
    expect(a.findByLocator(_path), same(original));
    expect(disk(), isEmpty);
  });
  test('pending progress rolls back on a SQLite error and the next write succeeds', () async {
    final id = await seed();
    final original = a.entries.single;
    final before = disk();
    db.execute("CREATE TRIGGER fail_progress BEFORE INSERT ON watch_history "
        "BEGIN SELECT RAISE(ABORT, 'reject progress'); END");
    await expectLater(pending(() => a.upsert(_entry(30)), () {
      expect(a.entries.single.lastPosition.inSeconds, 30);
    }), throwsA(isA<LibrarySqliteFailure>().having((e) => e.extendedResultCode, 'trigger', 1811)));
    expect(a.entries.single, same(original));
    expect(disk(), before);
    db.execute('DROP TRIGGER fail_progress');
    await a.upsert(_entry(40));
    check(a, id, _bound(_entry(40)));
  });
  test('pending forward-only progress never displays a lower or equal replacement', () async {
    await seed();
    final original = a.entries.single;
    for (final t in [9, 10]) {
      expect(await pending(() => a.advanceProgress(_entry(t)), () {
        expect(a.entries.single, same(original));
      }), isFalse);
      expect(a.entries.single, same(original));
    }
  });

  test('pending rev2 cannot schedule identity backfill onto rev1 after rollback', () async {
    final input = RecentWatchEntry.fromJson(_entry(10, subject: null).toJson()
      ..remove('seriesKey')..remove('episodeNumber'))!;
    await a.upsert(input);
    final id = disk().keys.single, original = a.entries.single;
    db.execute("CREATE TRIGGER reject_rev2 BEFORE INSERT ON watch_history "
        "WHEN json_extract(NEW.history, '\$.localFileRevision') = 'rev2' "
        "BEGIN SELECT RAISE(ABORT, 'reject rev2'); END");
    RecentWatchEntry? hit;
    Future<void>? backfill;
    await expectLater(pending(() => a.upsert(_entry(30, rev: 'rev2', subject: null)), () {
      expect(a.entries.first.localFileRevision, 'rev2');
      expect(a.findByLocator(_path, fileRevision: 'rev1'), same(original));
      hit = a.findByLocator(_path, fileRevision: 'rev2');
      if (hit != null) backfill = a.updateRecentMetadata(_path, bangumiSubjectId: 99);
    }), throwsA(isA<LibrarySqliteFailure>().having((e) => e.extendedResultCode, 'trigger', 1811)));
    await backfill;
    check(a, id, input.toJson());
    expect(hit, isNull);
    expect(a.entries.single, same(original));
  });
  test('pending revisionless replacement retains rev1 throughout the write', () async {
    final id = await seed(manual: false);
    final input = RecentWatchEntry.fromJson(_entry(30).toJson()..remove('localFileRevision'))!;
    void noRev2() => expect(a.findByLocator(_path, fileRevision: 'rev2'), isNull);
    expect(a.entries.single.localFileRevision, 'rev1');
    noRev2();
    await pending(() => a.upsert(input), () {
      expect(a.entries.single.lastPosition.inSeconds, 30);
      expect(a.entries.single.localFileRevision, 'rev1');
      expect(a.seriesEntries.single.localFileRevision, 'rev1');
      noRev2();
    });
    noRev2();
    expect(a.entries.single.localFileRevision, 'rev1');
    check(a, id, _entry(30).toJson());
  });

  for (final (code, inputs, loaded, clear) in [
    ('C01', [42], false, false), ('C02', [42, 42, 99], false, false),
    ('C03', [42], true, false), ('C04', <int?>[null], true, false),
    ('C07', [42], true, true), ('C08', <int?>[null], true, true),
  ]) {
    test('$code remote binding change', () async {
      final id = await seed(manual: loaded);
      await rebind(clear);
      if (loaded) expect(a.manualBangumiBindings, {_scope: _binding(42)});
      for (final (i, subject) in inputs.indexed) {
        final writer = loaded ? a : cold();
        final t = 24 + 2 * i;
        await writer.upsert(_entry(t, subject: subject));
        check(writer, id, clear ? _entry(t, subject: null).toJson() : _bound(_entry(t, subject: 99)));
        final expected = {if (!clear) _scope: _binding(99)};
        expect(writer.manualBangumiBindings, expected);
        expect(await repo.readSnapshot((v) => v.manualBangumiBindings()), expected);
      }
    });
  }

  for (final order in [[42, 99], [99, 42]]) {
    for (final mapped in [true, false]) {
      test('${mapped ? "C05" : "C06"} partitions $order', () async {
        for (final s in order) { await cold().upsert(_entry(1, subject: s)); }
        final ids = {for (final r in await repo.readSnapshot((v) => v.watchHistory()))
          r.metadata['bangumiSubjectId']: r.recordId};
        expect(ids.keys, unorderedEquals([42, 99]));
        final expected = disk();
        for (final s in mapped ? [99, 42] : [42]) {
          if (mapped) await b.setManualBangumiBinding(_binding(s));
          final other = s == 99 ? 42 : 99;
          final t = s == 99 ? 20 : 30;
          final untouched = "record_id='${ids[other]}'";
          final before = rows('watch_history', untouched);
          await cold().upsert(_entry(t, subject: mapped ? other : s));
          final entry = _entry(t, subject: s);
          expected[ids[s]!] = mapped ? _bound(entry) : entry.toJson();
          expect(disk(), expected);
          expect(rows('watch_history', untouched), before);
        }
        if (!mapped) {
          await a.upsert(_entry(40, subject: null));
          expect(a.entries, isEmpty);
          expect(disk(), expected);
        }
      });
    }
  }

  for (final (code, reject, progressFirst) in [
    ('C09', true, false), ('C10', true, true), ('C10', false, true),
  ]) {
    test('$code reject=$reject', () async {
      final id = await seed(manual: !reject);
      if (progressFirst) await a.upsert(_entry(60));
      if (reject) {
        expect(await b.updateRecentBangumi(b.entries.single, rejectedSubjectId: 42), isNotNull);
      } else {
        await rebind(true);
      }
      if (!progressFirst) await a.upsert(_entry(60));
      check(progressFirst ? b : a, id, {..._entry(60, subject: null).toJson(),
        if (reject) 'rejectedBangumiSubjectId': 42});
    });
  }
  test('C11 late progress cannot resurrect a removed ID', () async {
    await seed();
    await b.remove(_path);
    expect(disk(), isEmpty);
    await a.upsert(_entry(30));
    expect(disk(), isEmpty);
  });
  test('C12 duplicate hashless 99 is ambiguous', () async {
    final id = await seed();
    await rebind();
    insert('$id-copy', _entry(1, subject: 99));
    final before = rows('watch_history');
    expect(before, hasLength(2));
    final writer = cold();
    await writer.upsert(_entry(30));
    expect(writer.entries, isEmpty);
    expect(rows('watch_history'), before);
  });
  for (final (field, conflict) in [
    ('revision', _entry(2, rev: 'rev2', hash: _hash)), ('hash', _entry(2, hash: 'b' * 32)),
    ('episode', _entry(2, episode: 2, hash: _hash)), ('series', _entry(2, series: 'other', hash: _hash)),
  ]) {
    test('C13 independent $field partition', () async {
      final id = await seed(hash: _hash);
      await rebind();
      final original = disk();
      await cold().upsert(conflict);
      final next = {...conflict.toJson(), 'bangumiSubjectId': 99, 'bangumiChineseTitle': 'Bound 99'};
      final other = disk().keys.singleWhere((k) => k != id);
      expect(disk(), {...original, other: next});
      await cold().upsert(_entry(3, hash: _hash));
      expect(disk(), {id: _bound(_entry(3, subject: 99, hash: _hash)), other: next});
    });
  }
  Set<String> exact(RecentWatchEntry e) =>
      historyIds(historyEvidence(e.locator, e.localFileRevision, e.episodeIdentity)).exact;
  test('a live rebind adds exactly the missing legacy chapter keys', () {
    for (final hash in [null, _hash]) {
      for (final from in [null, 42, 99]) {
        final before = exact(_entry(1, subject: from, hash: hash));
        for (final to in [null, 42, 99]) {
          final next = _entry(1, subject: to, hash: hash);
          final prior = _entry(1, subject: from, hash: hash);
          final base = historyIds(historyEvidence(prior.locator, prior.localFileRevision, prior.episodeIdentity)).base;
          final evidence = historyEvidence(next.locator, next.localFileRevision, next.episodeIdentity);
          final delta = historyBindingIds(evidence, base: base);
          expect(delta, historyBindingIds(evidence));
          expect(delta, hasLength(3));
          expect(delta, everyElement(startsWith('local-r-')));
          expect(before.union(delta), before.union(exact(next)));
          if (from != to) expect(delta, exact(next).difference(before));
        }
      }
    }
  });
  for (final s in [42, 99]) {
    test('C14 subject-specific legacy IDs $s', () async {
      await b.setManualBangumiBinding(_binding(99));
      final ids = exact(_entry(1, subject: s)).difference(exact(_entry(1, subject: s == 99 ? 42 : 99)));
      expect(ids, hasLength(3));
      for (final id in ids) {
        insert(id, _entry(1, subject: 99));
        final writer = cold();
        await writer.upsert(_entry(2));
        check(writer, id, _bound(_entry(2, subject: 99)));
        db.execute('DELETE FROM watch_history WHERE record_id=?', [id]);
      }
    });
  }
  test('C15 failed put rolls back without publishing a rebind or digest change', () async {
    await seed();
    const peer = 'other/Atlas.mkv';
    await a.upsert(_entry(2, path: peer));
    await a.confirmSameVersion(firstLocator: _path, firstFileRevision: 'rev1',
        secondLocator: peer, secondFileRevision: 'rev1');
    final error = StateError('after put');
    late LocalWatchHistoryStore writer;
    late List<RecentWatchEntry> cache;
    void unchanged() {
      expect(writer.entries, cache);
      expect(writer.manualBangumiBindings, {_scope: _binding(42)});
      expect(writer.isSameVersionConfirmed(firstLocator: _path, firstFileRevision: 'rev1',
          secondLocator: peer, secondFileRevision: 'rev1'), isTrue);
    }
    writer = LocalWatchHistoryStore(repository: _Fallback(repo, afterPut: () {
      unchanged();
      throw error;
    }));
    await writer.load();
    cache = writer.entries;
    unchanged();
    await rebind();
    final before = rows('watch_history');
    await expectLater(writer.upsert(_entry(3, subject: 99)), throwsA(same(error)));
    unchanged();
    expect(rows('watch_history'), before);
    expect(await repo.readSnapshot((v) => v.manualBangumiBindings()), {_scope: _binding(99)});
  });

  for (final field in ['locator', 'displayTitle', 'episodeKey']) {
    test('progress scope keys follow changed $field and live rebind', () async {
      final first = _entry(1);
      final changed = RecentWatchEntry.fromJson({
        ..._entry(2).toJson(),
        field: switch (field) {
          'locator' => 'orion/Atlas 01.mkv',
          'displayTitle' => 'Orion 01.mkv',
          _ => 'orion-2',
        },
      })!;
      final keys = LocalWatchHistoryStore.scopeKeysForEntry;
      final oldKey = keys(first).singleWhere((k) => !keys(changed).contains(k));
      final newKey = keys(changed).singleWhere((k) => !keys(first).contains(k));
      await b.setManualBangumiBinding(_binding(71, oldKey));
      await b.setManualBangumiBinding(_binding(72, newKey));
      await a.upsert(first);
      expect(a.entries.first.bangumiSubjectId, 71);
      await b.setManualBangumiBinding(_binding(73, oldKey));
      await a.upsert(first);
      expect(a.entries.first.bangumiSubjectId, 73);
      await a.upsert(changed);
      expect(a.entries.first.bangumiSubjectId, 72);
      await a.upsert(first);
      expect(a.entries.first.bangumiSubjectId, 73);
    });
  }

  for (final drop in [0, 1, 2]) {
    test('${drop == 0 ? "C17" : "C18"} priority after dropping $drop scopes', () async {
      expect(_keys.map((k) => k.split(':').first), ['folder', 'title', 'item']);
      for (final (i, key) in _keys.indexed) {
        await b.setManualBangumiBinding(_binding(70 + i, key));
      }
      await a.load();
      for (final key in _keys.take(drop)) { await b.removeManualBangumiBinding(key); }
      await a.upsert(_entry(2));
      check(a, disk().keys.single, _bound(_entry(2, subject: 70 + drop)));
      expect(a.manualBangumiBindings, b.manualBangumiBindings);
    });
  }
  test('C19 C20 C21 empty, read-your-writes and fallback', () async {
    final read = SqliteLibraryRepository.manualBindingsByKeys;
    await repo.transaction<void>((tx) async {
      final fake = _Tx(tx);
      await observe(() async {
        for (final keys in [<String>{}, {''}]) {
          expect(await read(tx, keys), isEmpty);
          expect(await read(fake, keys), isEmpty);
        }
      });
      expect(queries, isEmpty);
      expect(fake.reads, 0);
      await tx.setManualBangumiBinding('other', _binding(1, 'other'));
      for (final value in [_binding(42), _binding(99), null]) {
        await tx.setManualBangumiBinding(_scope, value);
        final result = await read(tx, _keys.toSet());
        expect(result, {_scope: ?value});
        expect(await read(fake, _keys.toSet()), result);
      }
      expect(fake.reads, 3);
    });
  });
  test('C23 overlapping exact and prefix ranges deduplicate at both boundaries', () async {
    for (final id in ['id', 'p', 'p~', 'p~hit', 'p~~', 'q~']) { insert(id, _entry(1)); }
    await repo.transaction<void>((tx) async {
      for (final view in [tx, _Tx(tx)]) {
        final hits = await SqliteLibraryRepository.watchHistoryByIds(view, {'id', 'p~hit'}, prefixes: {'p'});
        expect(hits.values.map((w) => w.recordId), unorderedEquals(['id', 'p~', 'p~hit']));
      }
    });
  });
  for (final (code, cached, inputs) in [
    ('C25', 10, [(119, false), (120, false), (121, true)]),
    ('C26', 200, [(150, true)]), ('C27', 50, [(80, false)]),
  ]) {
    test('$code forward-only uses disk position', () async {
      final id = await seed(t: cached);
      await rebind();
      await b.upsert(_entry(120, subject: 99, stamp: 2));
      final base = _bound(_entry(120, subject: 99, stamp: 2));
      expect(disk(), {id: base});
      final writer = code == 'C25' ? cold() : a;
      for (final (t, accepted) in inputs) {
        expect(await writer.advanceProgress(_entry(t)), accepted);
        expect(disk(), {id: accepted ? _bound(_entry(t, subject: 99)) : base});
      }
    });
  }
  test('C28 queued rebind, reload, write, advance', () async {
    final id = await seed();
    final queue = Future.wait<void>([
      a.applyManualBangumiBinding(a.entries.single, _binding(99)).then((r) => expect(r.single.bangumiSubjectId, 99)),
      a.load(), a.upsert(_entry(30)),
    ]);
    final lower = a.advanceProgress(_entry(29)), higher = a.advanceProgress(_entry(31));
    await queue;
    expect(await lower, isFalse);
    expect(await higher, isTrue);
    check(a, id, _bound(_entry(31, subject: 99)));
  });
  for (final memory in [true, false]) {
    test(memory ? 'C29 in memory' : 'C30 fallback transaction', () async {
      final writer = LocalWatchHistoryStore(persistToDisk: false,
          repository: memory ? null : _Fallback(repo));
      if (memory) {
        await writer.upsert(_entry(1, hash: _hash));
        await writer.applyManualBangumiBinding(writer.entries.single, _binding(99));
      } else {
        await seed(hash: _hash);
        await rebind();
      }
      final id = memory ? '' : disk().keys.single;
      await writer.upsert(_entry(20));
      for (final t in [20, 21]) {
        if (t == 21) expect(await writer.advanceProgress(_entry(t)), isTrue);
        final expected = _bound(_entry(t, subject: 99, hash: _hash));
        expect(writer.entries.single.toJson(), expected);
        if (!memory) expect(disk(), {id: expected});
        expect(await writer.advanceProgress(_entry(t)), isFalse);
      }
    });
  }

  const series = 'WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<2000) ';
  void fill(String prefix) => db.execute("${series}INSERT INTO watch_history(record_id,opened_us,history) "
      "SELECT ?||printf('%04d',i),1,json_set(?,'\$.locator',?||'/'||i,"
      "'\$.displayTitle','Noise '||i,'\$.episodeKey','noise-'||i) FROM n",
      [prefix, jsonEncode(_entry(1, subject: 7, series: 'noise').toJson()), prefix]);
  void noise() {
    fill('noise');
    db.execute("${series}INSERT INTO manual_bangumi_bindings(scope,payload) "
        "SELECT 'title:'||i,json_set(?,'\$.seriesScopeKey','title:'||i) FROM n",
        [jsonEncode(_binding(7).toJson())]);
  }
  void corrupt() {
    db.execute("INSERT INTO watch_history(record_id,opened_us,history) VALUES('noise-broken',0,'{')");
    db.execute("INSERT INTO manual_bangumi_bindings(scope,payload) VALUES ('title:unrelated-broken','{')");
    db.execute('PRAGMA wal_checkpoint(PASSIVE)');
  }
  test('C22 incremental scope publication survives another edit', () async {
    await seed();
    noise();
    await a.load();
    final before = a.entries;
    expect(before, hasLength(2001));
    expect(before.first.locator, _path);
    final expected = Map.of(a.manualBangumiBindings)..[_scope] = _binding(99);
    expect(expected, hasLength(2001));
    await rebind();
    corrupt();
    await a.upsert(_entry(30));
    expect(a.entries.first.toJson(), _bound(_entry(30, subject: 99)));
    final after = a.entries;
    expect(after, hasLength(before.length));
    expect(after.first, same(a.findByLocator(_path)));
    expect(after.skip(1), orderedEquals(before.skip(1)));
    expect(a.manualBangumiBindings, expected);
    expected['title:12'] = _binding(8, 'title:12');
    await a.setManualBangumiBinding(expected['title:12']!);
    expect(a.manualBangumiBindings, expected);
    expect({for (final r in rows('manual_bangumi_bindings')) r.first: r.last}, {
      for (final e in expected.entries) e.key: jsonEncode(e.value.toJson()), 'title:unrelated-broken': '{',
    });
  });
  // The legacy probe runs on a separate read-only connection outside the observer.
  void legacyPlan() => expect(plan(legacyHistoryProbeSql, ['[]']),
      contains('SEARCH watch_history USING COVERING INDEX sqlite_autoindex_watch_history_1'));
  test('C24 legacy covering index', legacyPlan);
  for (final missing in ['all', 'none', '0001', '2000', 'ghost']) {
    test('C24 missing=$missing', () async {
      fill('local-r-');
      // Hide a real ID during load and optionally replace it with a nonexistent known ID.
      final gap = missing == 'ghost' ? '2000' : missing;
      if (missing == 'ghost') insert('local-r-ghost', _entry(1, path: 'ghost'));
      db.execute("UPDATE watch_history SET record_id='hidden' WHERE record_id=?", ['local-r-$gap']);
      if (missing != 'all') await a.load();
      db.execute("DELETE FROM watch_history WHERE record_id='local-r-ghost'");
      db.execute("UPDATE watch_history SET record_id=? WHERE record_id='hidden'", ['local-r-$gap']);
      final before = rows('watch_history');
      await a.upsert(_entry(3));
      expect(rows('watch_history', "record_id LIKE 'local-r-%'"), before);
      expect(rows('watch_history', "record_id LIKE 'local-p-%'"), hasLength(missing == 'none' ? 1 : 0));
    });
  }

  for (final eqp in [false, true]) {
    for (final mode in ['C16', 'repeat', 'null', 'explicit', 'loaded', 'clear',
        'accept', 'reject', 'new', 'old', 'many', if (eqp) 'delete']) {
      test('$mode §9 ${eqp ? "EQP" : "time"}', () async {
        final duplicate = mode == 'delete', clear = mode == 'clear', explicit = mode == 'explicit';
        final id = await seed(manual: !explicit, hash: duplicate ? _hash : null);
        noise();
        if (mode == 'many') fill('local-r-');
        final loaded = clear || mode == 'loaded' || mode == 'many';
        if (loaded) await a.load();
        if (!explicit) await rebind(clear);
        if (mode == 'old') insert('local-r-hidden', _entry(1, path: 'hidden'));
        if (duplicate) insert('$id-copy', _entry(1, subject: 99, hash: _hash));
        corrupt();
        List<List<Object?>> unrelated() => [
          ...rows('watch_history', "record_id GLOB 'noise*' OR record_id GLOB 'local-r-*'"),
          ...rows('manual_bangumi_bindings', "scope LIKE 'title:%'"),
        ];
        final before = unrelated();
        expect(before, hasLength(4002 + (mode == 'many' ? 2000 : mode == 'old' ? 1 : 0)));
        final allocate = ['new', 'old', 'many'].contains(mode);
        final advance = mode == 'accept' || mode == 'reject';
        for (final t in mode == 'repeat' ? [24, 26] : [mode == 'reject' ? 9 : 24]) {
          final writer = loaded ? a : cold();
          final input = _entry(t, subject: mode == 'null' ? null : 42,
              episode: allocate ? 2 : 1, hash: duplicate ? _hash : null);
          bool? accepted;
          Future<void> run() => advance
              ? writer.advanceProgress(input).then<void>((ok) { accepted = ok; }) : writer.upsert(input);
          final calls = debugVersionConfirmationDigestCalls;
          if (eqp) {
            final plans = await observe(run);
            final sql = queries.map((q) => q.$1.trim().replaceAll(RegExp(r'\s+'), ' ')).join('\n');
            expect(sql, isNot(matches(RegExp(r'SELECT \* FROM manual_bangumi_bindings(?! WHERE)'))));
            expect(sql, isNot(contains('SELECT * FROM watch_history ORDER BY')));
            expect(plans, contains('SEARCH manual_bangumi_bindings USING INDEX '
                'sqlite_autoindex_manual_bangumi_bindings_1 (scope=?)'));
            const pk = 'USING INDEX sqlite_autoindex_watch_history_1';
            expect(plans, contains('SEARCH watch_history $pk (record_id=?)'));
            expect(plans, contains('SEARCH w $pk (record_id>? AND record_id<?)'));
            if (duplicate) expect(sql, contains('DELETE FROM watch_history'));
            if (mode != 'old' && mode != 'reject') expect(sql, contains('INSERT INTO watch_history'));
            if (allocate) legacyPlan();
          } else {
            final watch = Stopwatch()..start();
            await run();
            final us = watch.elapsedMicroseconds;
            expect(us, lessThan(6000), reason: '$mode $t');
          }
          expect(debugVersionConfirmationDigestCalls - calls, 0);
          if (advance) expect(accepted, mode == 'accept');
          final targets = rows('watch_history', "record_id NOT GLOB 'noise*' AND record_id NOT GLOB 'local-r-*'");
          final extra = allocate && mode != 'old';
          expect(targets, hasLength(extra ? 2 : 1));
          if (!duplicate) expect(targets.map((r) => r.first), contains(id));
          final result = targets.singleWhere((r) => !extra || r.first != id);
          final saved = (mode == 'old' || mode == 'reject') ? _entry(10, subject: 99, stamp: 1)
              : _entry(t, subject: clear ? null : explicit ? 42 : 99,
                  episode: extra ? 2 : 1, hash: duplicate ? _hash : null);
          expect(jsonDecode(result.last as String), clear || explicit ? saved.toJson() : _bound(saved));
          expect(unrelated(), before);
        }
      });
    }
  }
  for (final (subject, deleted) in [(42, true), (null, true), (99, true), (42, false)]) {
    test('R2-P1-01 rebind deleted=$deleted late subject=$subject', () async {
      final id = await seed();
      final cached = a.entries.single.toJson();
      await rebind();
      if (deleted) await b.remove(_path);
      expect(await repo.readSnapshot((v) => v.manualBangumiBindings()), {_scope: _binding(99)});
      await a.upsert(_entry(24, subject: subject));
      final expected = _bound(_entry(24, subject: 99));
      expect(disk(), deleted ? isEmpty : {id: expected});
      expect(a.entries.single.toJson(), deleted ? cached : expected);
    });
  }
  for (final (mode, bind) in [('remote', true), ('local', true), ('new', false), ('cold', false)]) {
    test('R2-P1-02 queued stale inputs and sibling after clear, then $mode', () async {
      final id = await seed();
      await rebind(true);
      await Future.wait<void>([
        a.upsert(_entry(24)).then<void>((_) => check(a, id, _entry(24, subject: null).toJson())),
        a.upsert(_entry(26)),
      ]);
      check(a, id, _entry(26, subject: null).toJson());
      await a.upsert(_entry(27, episode: 2, path: 'atlas/02.mkv'));
      final sibling = _entry(27, subject: null, episode: 2, path: 'atlas/02.mkv').toJson();
      expect(disk().values, unorderedEquals([_entry(26, subject: null).toJson(), sibling]));
      final editor = mode == 'local' ? a : b;
      if (bind) await editor.applyManualBangumiBinding(editor.entries.last, _binding(42));
      final next = _entry(28, subject: mode == 'new' ? 77 : 42);
      await (mode == 'cold' ? cold() : a).upsert(next);
      expect(disk()[id], bind ? _bound(next) : next.toJson());
    });
  }
  test('R2-P2-01 stale rejection cannot displace 42', () async {
    final id = await seed(manual: false);
    await b.updateRecentBangumi(b.entries.single, rejectedSubjectId: 42);
    await a.upsert(RecentWatchEntry.fromJson({..._entry(24, subject: null).toJson(), 'rejectedBangumiSubjectId': 7})!);
    check(a, id, {..._entry(24, subject: null).toJson(), 'rejectedBangumiSubjectId': 42});
    await a.upsert(_entry(26));
    check(a, id, {..._entry(26, subject: null).toJson(), 'rejectedBangumiSubjectId': 42});
  });
  for (final (local, subject) in [(false, 77), (false, 42), (true, 77)]) {
    test('R3-P1-02 reload after clear local=$local then subject=$subject', () async {
      final id = await seed();
      await (local ? a.clearManualBangumiBindingForEntry(a.entries.single) : rebind(true));
      await Future.wait<void>([a.load(), a.upsert(_entry(24)).then<void>((_) =>
          check(a, id, _entry(24, subject: null).toJson())), a.upsert(_entry(26))]);
      check(a, id, _entry(26, subject: null).toJson());
      await a.upsert(_entry(27, episode: 2, path: 'atlas/02.mkv'));
      expect(disk().values, contains(equals(_entry(27, episode: 2, path: 'atlas/02.mkv', subject: null).toJson())));
      if (subject == 42) await b.applyManualBangumiBinding(b.entries.single, _binding(42));
      await a.load();
      await a.upsert(_entry(28, subject: subject));
      expect(disk()[id], subject == 42 ? _bound(_entry(28)) : _entry(28, subject: 77).toJson());
    });
  }

  group('SQLite lastOpenedAt ownership', () {
    DateTime opened() => a.findByLocator(_path)!.lastOpenedAt;

    test('hashless first write survives a thumbnail until reload', () async {
      final now = DateTime(2026, 1, 1, 12, 0, 0, 123, 456);
      final first = RecentWatchEntry(
        locator: _path, displayTitle: 'Atlas 01.mkv', episodeKey: _path,
        lastPosition: const Duration(milliseconds: 41), duration: const Duration(minutes: 24),
        lastOpenedAt: now, localFileRevision: 'rev1',
      );
      await a.upsert(first);
      expect(identical(opened(), now), isTrue);
      await a.updateRecentMetadata(_path, thumbnailKey: 'frame');
      check(a, disk().keys.single, {...first.toJson(), 'thumbnailKey': 'frame'});
      expect(identical(opened(), now), isTrue);
      await a.load();
      expect(opened(), now);
      expect(identical(opened(), now), isFalse);
    });

    test('advanceProgress takes ownership and a binding edit keeps it', () async {
      final first = _entry(1), next = _entry(2);
      await a.upsert(first);
      expect(await a.advanceProgress(next), isTrue);
      expect(opened(), same(next.lastOpenedAt));
      await a.applyManualBangumiBinding(a.entries.single, _binding(99));
      expect(a.entries.single.bangumiSubjectId, 99);
      expect(opened(), same(next.lastOpenedAt));
    });

    test('another upsert takes ownership even at the same microsecond', () async {
      final first = _entry(1), other = _entry(1);
      await a.upsert(first);
      expect(opened(), same(first.lastOpenedAt));
      expect(other.lastOpenedAt, first.lastOpenedAt);
      await a.upsert(other);
      expect(opened(), isNot(same(first.lastOpenedAt)));
      expect(opened(), same(other.lastOpenedAt));
    });

    for (final field in ['lastPositionMs', 'episodeKey', 'lastOpenedAt']) {
      test('thumbnail loses ownership after remote $field change', () async {
        final first = _entry(1);
        await a.upsert(first);
        expect(opened(), same(first.lastOpenedAt));
        final other = RecentWatchEntry.fromJson({
          ...first.toJson(),
          field: switch (field) {
            'lastPositionMs' => 2000,
            'episodeKey' => 'alternate-1',
            _ => _entry(2).lastOpenedAt.toIso8601String(),
          },
        })!;
        await b.upsert(other);
        check(b, disk().keys.single, other.toJson());
        expect(b.findByLocator(_path)!.lastOpenedAt, same(other.lastOpenedAt));
        await a.updateRecentMetadata(_path, thumbnailKey: 'late');
        expect(opened(), other.lastOpenedAt);
        expect(opened(), isNot(same(first.lastOpenedAt)));
        expect(opened(), isNot(same(other.lastOpenedAt)));
      });
    }

    for (final kind in ['thumbnail', 'metadata', 'rejection', 'manual']) {
      test('same instant late $kind keeps the current physical row after reopen', () async {
        final first = _entry(1, subject: null);
        await a.upsert(first);
        final id = disk().keys.single;
        await b.load();
        await b.upsert(RecentWatchEntry.fromJson({
          ...first.toJson(), 'lastPositionMs': 600000, 'lastSlot': 3, 'durationMs': 1800000,
        })!);
        if (kind == 'rejection') {
          await b.updateRecentBangumi(b.entries.single, rejectedSubjectId: 99);
        } else if (kind == 'manual') {
          await b.applyManualBangumiBinding(b.entries.single, _binding(73));
        }
        final before = b.entries.single.toJson();
        check(b, id, before);
        final thumb = kind == 'thumbnail';
        await a.updateRecentMetadata(_path,
          thumbnailKey: thumb ? 'late' : null,
          bangumiSubjectId: thumb ? null : 99,
          bangumiChineseTitle: thumb ? null : 'Stale',
        );
        final expected = {
          ...before,
          if (thumb) 'thumbnailKey': 'late',
          if (kind == 'metadata') ...{'bangumiSubjectId': 99, 'bangumiChineseTitle': 'Stale'},
        };
        expect(disk(), {id: expected});
        final reopened = cold();
        addTearDown(reopened.close);
        await reopened.load();
        check(reopened, id, expected);
        if (kind == 'manual') {
          expect(reopened.findManualBangumiBindingForEntry(reopened.entries.single)?.bangumiSubjectId, 73);
        }
      });
    }

    test('same path and partial hash with a new revision cannot take the old image', () async {
      final first = _entry(1, hash: _hash);
      final other = _entry(2, hash: _hash, rev: 'rev2');
      await a.upsert(first);
      await a.upsert(other);
      await a.updateRecentMetadata(_path, expectedThumbnailSourceKey: first.thumbnailSourceKey,
          thumbnailKey: 'old-frame');
      await b.load();
      expect(b.findByLocator(_path, fileRevision: 'rev2')!.toJson(), other.toJson());
      expect(b.entries, hasLength(2));
    });

    test('same hash and different chapter cannot inherit a direct bookmark', () async {
      final first = _entry(1, hash: _hash), other = _entry(2, hash: _hash, episode: 2);
      await a.upsert(first);
      expect(first.conflictsWithEpisodeIdentity(other.episodeIdentity), isTrue);
    });

    test('a stale upsert cannot claim newer disk progress', () async {
      final stale = _entry(1), newer = _entry(2);
      await b.upsert(newer);
      await a.upsert(stale);
      check(a, disk().keys.single, newer.toJson());
      expect(opened(), isNot(same(stale.lastOpenedAt)));
      expect(opened(), isNot(same(newer.lastOpenedAt)));
    });

    test('rejection and trigger rollback never publish the attempted owner', () async {
      final first = _entry(1), rejected = _entry(1), failed = _entry(2, stamp: 1);
      await a.upsert(first);
      expect(await a.advanceProgress(rejected), isFalse);
      expect(opened(), isNot(same(rejected.lastOpenedAt)));
      expect(opened(), same(first.lastOpenedAt));
      db.execute("CREATE TRIGGER fail_owner BEFORE INSERT ON watch_history "
          "BEGIN SELECT RAISE(ABORT, 'reject owner'); END");
      await expectLater(a.upsert(failed), throwsA(isA<LibrarySqliteFailure>()
          .having((e) => e.extendedResultCode, 'trigger', 1811)));
      check(a, disk().keys.single, first.toJson());
      expect(opened(), isNot(same(failed.lastOpenedAt)));
      expect(opened(), same(first.lastOpenedAt));
    });

    for (final (field, value) in [('lastSlot', 1), ('durationMs', 1440001)]) {
      for (final edit in ['Bangumi', 'thumbnail']) {
        test('$edit loses ownership after same-microsecond remote $field change', () async {
          final first = RecentWatchEntry(
            locator: _path, displayTitle: 'Atlas 01.mkv', episodeKey: _path,
            lastPosition: const Duration(milliseconds: 41), duration: const Duration(minutes: 24),
            lastOpenedAt: DateTime.utc(2026, 1, 1, 12, 0, 0, 123, 456), localFileRevision: 'rev1',
          );
          await a.upsert(first);
          final id = disk().keys.single;
          final prior = a.findByLocator(_path)!;
          expect(prior.lastOpenedAt, same(first.lastOpenedAt));
          final changed = {...first.toJson(), field: value};
          final other = RecentWatchEntry.fromJson(changed)!;
          expect(other.lastOpenedAt, first.lastOpenedAt);
          expect(other.lastOpenedAt, isNot(same(first.lastOpenedAt)));
          await b.upsert(other);
          check(b, id, changed);

          if (edit == 'Bangumi') {
            final updated = await a.updateRecentBangumi(prior, rejectedSubjectId: 99);
            expect(updated, same(a.findByLocator(_path)));
            check(a, id, {...changed, 'rejectedBangumiSubjectId': 99});
          } else {
            await a.updateRecentMetadata(_path, thumbnailKey: 'late');
            expect(a.findByLocator(_path)!.thumbnailKey, 'late');
            check(a, id, {...changed, 'thumbnailKey': 'late'});
          }
          expect(opened(), first.lastOpenedAt);
          expect(opened(), isNot(same(first.lastOpenedAt)));
          expect(opened(), isNot(same(other.lastOpenedAt)));
        });
      }
    }

    test('a local Bangumi update keeps ownership after a thumbnail', () async {
      final first = _entry(1, subject: null);
      await a.upsert(first);
      await a.updateRecentMetadata(_path, thumbnailKey: 'frame');
      final updated = await a.updateRecentBangumi(a.findByLocator(_path)!, rejectedSubjectId: 99);
      expect(updated!.rejectedBangumiSubjectId, 99);
      expect(opened(), same(first.lastOpenedAt));
    });
  });

  test('partition evidence is evaluated once per candidate per selection', () {
    HistoryEvidence evidence(RecentWatchEntry e) =>
        historyEvidence(e.locator, e.localFileRevision, e.episodeIdentity);
    final query = evidence(_entry(1, hash: _hash));
    final entries = [
      _entry(2, episode: 2, hash: _hash),
      _entry(3),
      _entry(4, hash: _hash, series: ' ＡＴＬＡＳ '),
      _entry(5, hash: _hash),
    ];
    final calls = List.filled(entries.length, 0);
    HistoryEvidence lookup(int i) {
      calls[i]++;
      return evidence(entries[i]);
    }

    final match = selectHistory(query, [0, 1, 3, 2], lookup);
    expect(match.decision, HistoryDecision.reuse);
    expect(match.target, 3);
    expect(match.duplicates, [2]);
    expect(calls, [1, 1, 1, 1]);

    entries[3] = _entry(6, hash: _hash, subject: 99);
    final rebound = selectHistory(query, [0, 1, 3, 2], lookup);
    expect(rebound.decision, HistoryDecision.reuse);
    expect(rebound.target, 2);
    expect(rebound.duplicates, isEmpty);
    expect(calls, [2, 2, 2, 2]);
  });
}
