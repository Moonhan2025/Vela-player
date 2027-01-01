import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_cursor_queries.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

const _scopeSearch = 'SEARCH manual_bangumi_bindings USING INDEX '
    'sqlite_autoindex_manual_bangumi_bindings_1 (scope=?)';
const _historyIndex = 'USING INDEX sqlite_autoindex_watch_history_1';
const _idSearch = 'SEARCH watch_history $_historyIndex (record_id=?)';
const _rangeSearch = 'SEARCH w $_historyIndex (record_id>? AND record_id<?)';

final class _Memory extends Fake implements LibraryTransaction {
  _Memory(this.bindings);
  final ManualBindings bindings;
  int reads = 0;
  @override
  Future<List<LibraryWatchRecord>> watchHistory() async { reads++; return []; }
  @override
  Future<ManualBindings> manualBangumiBindings() async { reads++; return bindings; }
}

ManualBangumiSeriesBinding _binding(String key, int id) => ManualBangumiSeriesBinding(
  seriesScopeKey: key, bangumiSubjectId: id, bangumiChineseTitle: 'Series $id',
  updatedAtUtcIso: '2026-01-01T00:00:00Z',
);
LibraryWatchRecord _watch(String id) => LibraryWatchRecord(
  recordId: id, displayTitle: id, lastOpenedAt: DateTime.utc(2026), lastPositionMs: 10, durationMs: 100,
);

void main() {
  late SqliteLibraryRepository repo;
  late Database db;
  final queries = <(String, List<Object?>)>[];
  final byKeys = SqliteLibraryRepository.manualBindingsByKeys;
  final history = SqliteLibraryRepository.watchHistoryByIds;

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('vela-scope-');
    SqliteLibraryRepository? opened;
    addTearDown(() async {
      try {
        await opened?.close();
      } finally {
        await root.delete(recursive: true);
      }
    });
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    opened = repo;
    db = sqlite3.open(data.child(p.join('library', 'vela.db')));
    addTearDown(db.close);
  });

  Future<T> observe<T>(Future<T> Function() read) async {
    queries.clear();
    debugLibraryQueryObserver = (sql, args) => queries.add((sql, args));
    try {
      return await read();
    } finally {
      debugLibraryQueryObserver = null;
    }
  }

  String checkPlan(int index, List<String> expectedArgs) {
    final (sql, args) = queries[index];
    expect(args, expectedArgs);
    expect('?'.allMatches(sql), hasLength(args.length));
    final plan = db.select('EXPLAIN QUERY PLAN $sql', args)
        .map((row) => row['detail'] as String).join(' | ');
    expect(plan, isNot(matches(RegExp(r'\bSCAN\b'))), reason: plan);
    return plan;
  }

  test('empty scopes skip SQL and fallback reads', () async {
    final memory = _Memory({});
    await repo.transaction<void>((tx) async {
      for (final keys in [<String>{}, {''}]) {
        expect(await observe(() => byKeys(tx, keys)), isEmpty);
        expect(queries, isEmpty);
        expect(await byKeys(memory, keys), isEmpty);
      }
    });
    expect(memory.reads, 0);
  });

  test('scope searches match the fallback and see uncommitted changes', () async {
    const folder = 'folder:a', title = 'title:b', item = 'item:c';
    final all = {
      folder: _binding(folder, 1), title: _binding(title, 2),
      item: _binding(item, 3), 'title:other': _binding('title:other', 4),
    };
    final memory = _Memory(all);
    await repo.transaction<void>((tx) async {
      for (final entry in all.entries) {
        await tx.setManualBangumiBinding(entry.key, entry.value);
      }
      expect(await tx.manualBangumiBindings(), all);
      for (final (keys, hits) in [
        ({folder}, [folder]),
        ({folder, title, item}, [folder, title, item]),
        ({'', item, 'title:missing'}, [item]),
        ({'title:missing'}, <String>[]),
      ]) {
        final result = await observe(() => byKeys(tx, keys));
        expect(result, {for (final key in hits) key: all[key]!});
        expect(await byKeys(memory, keys), result);
        expect(queries, hasLength(1));
        final args = keys.where((key) => key.isNotEmpty).toList();
        expect(checkPlan(0, args), contains(_scopeSearch));
      }
      expect(memory.reads, 4);
      final replacement = _binding(title, 99);
      await tx.setManualBangumiBinding(title, replacement);
      expect(await byKeys(tx, {title}), {title: replacement});
      await tx.setManualBangumiBinding(title, null);
      expect(await byKeys(tx, {title}), isEmpty);
    });
  });

  test('only requested scopes decode, even across batches', () async {
    const key = 'folder:target';
    final target = _binding(key, 42);
    await repo.transaction<void>((tx) => tx.setManualBangumiBinding(key, target));
    db.execute('''
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<2000)
      INSERT INTO manual_bangumi_bindings(scope, payload)
      SELECT 'title:' || i, payload FROM n CROSS JOIN manual_bangumi_bindings
      WHERE scope='folder:target'
    ''');
    db.execute("INSERT INTO manual_bangumi_bindings VALUES ('title:unrelated-broken', '{')");
    expect(db.select('SELECT count(*) FROM manual_bangumi_bindings').single.values.single, 2002);
    await repo.transaction<void>((tx) async {
      expect(await observe(() => byKeys(tx, {key})), {key: target});
      expect(queries, hasLength(1));
      expect(checkPlan(0, [key]), contains(_scopeSearch));
      final keys = {for (var i = 1; i <= 600; i++) 'title:$i'};
      final result = await observe(() => byKeys(tx, keys));
      expect(result, {for (final scope in keys) scope: target});
      expect(queries, hasLength(2));
      expect(checkPlan(0, keys.take(500).toList()), contains(_scopeSearch));
      expect(checkPlan(1, keys.skip(500).toList()), contains(_scopeSearch));
    });
  });

  test('legacy IDs use the transaction covering index without reading history JSON', () async {
    final legacy = SqliteLibraryRepository.legacyWatchIdsJson;
    final memory = _Memory({});
    expect(await observe(() => legacy(memory)), isNull);
    expect(queries, isEmpty);
    expect(memory.reads, 0);
    db.execute("INSERT INTO watch_history(record_id, opened_us, history) "
        "VALUES ('noise-broken', 0, '{')");
    await repo.transaction<void>((tx) async {
      expect(await legacy(tx), '[]');
      for (final id in ['local-r-z', 'local-p-a', 'noise', 'local-r-a']) {
        await tx.putWatch(_watch(id));
      }
      expect(await observe(() => legacy(tx)), '["local-r-a","local-r-z"]');
      expect(queries, hasLength(1));
      expect(checkPlan(0, ['']), contains('SEARCH watch_history USING COVERING INDEX '
          'sqlite_autoindex_watch_history_1 (record_id>? AND record_id<?)'));
    });
  });

  test('exact IDs and prefix ranges use one indexed query per batch', () async {
    await repo.transaction<void>((tx) async {
      for (final id in ['', 'id', 'p~a', 'p~~', 'q~b']) {
        await tx.putWatch(_watch(id));
      }
      for (final (ids, prefixes, hits) in [
        ({'id'}, <String>{}, ['id']),
        ({'', 'id'}, {''}, ['', 'id']),
        (<String>{}, {'p'}, ['p~a']),
        ({'id', 'p~a'}, {'p'}, ['id', 'p~a']),
        (<String>{}, {'p', 'q'}, ['p~a', 'q~b']),
        ({'id'}, {'p', '', 'q'}, ['id', 'p~a', 'q~b']),
      ]) {
        final result = await observe(() => history(tx, ids, prefixes: prefixes));
        expect(result.keys, unorderedEquals(hits));
        expect(queries, hasLength(1));
        final ranges = prefixes.where((p) => p.isNotEmpty);
        final plan = checkPlan(0, [...ids, for (final p in ranges) ...['$p~', '$p~~']]);
        expect(_idSearch.allMatches(plan), hasLength(ids.isEmpty ? 0 : 1));
        expect(_rangeSearch.allMatches(plan), hasLength(ranges.length));
      }
      final prefixes = {'p', for (var i = 1; i < 64; i++) 'x$i', 'q'};
      final rows = await observe(() => history(tx, {}, prefixes: prefixes));
      expect(rows.keys, unorderedEquals(['p~a', 'q~b']));
      expect(queries, hasLength(2));
      final args = [for (final p in prefixes.take(64)) ...['$p~', '$p~~']];
      expect(_rangeSearch.allMatches(checkPlan(0, args)), hasLength(64));
      expect(checkPlan(1, ['q~', 'q~~']), contains(_rangeSearch));
    });
  });

  test('600 IDs merge across batches and search an overlapping range once', () async {
    final ids = {for (var i = 1; i < 600; i++) 'id-$i', 'p~hit'};
    await repo.transaction<void>((tx) async {
      for (final id in [...ids, 'p~extra', 'p~~']) {
        await tx.putWatch(_watch(id));
      }
      for (final prefixes in [<String>{}, {'p'}]) {
        final result = await observe(() => history(tx, ids, prefixes: prefixes));
        expect(result.keys, unorderedEquals([...ids, if (prefixes.isNotEmpty) 'p~extra']));
        expect(queries, hasLength(2));
        final first = checkPlan(0, [...ids.take(500), if (prefixes.isNotEmpty) ...['p~', 'p~~']]);
        final last = checkPlan(1, ids.skip(500).toList());
        expect(first, contains(_idSearch));
        expect(last, contains(_idSearch));
        expect(_rangeSearch.allMatches(first), hasLength(prefixes.length));
        expect(last, isNot(contains(_rangeSearch)));
      }
    });
  });
}
