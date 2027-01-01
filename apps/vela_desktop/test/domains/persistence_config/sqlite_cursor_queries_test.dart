import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/workspace_catalog_and_sources.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_cursor_queries.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

const stamp = '2026-01-01T00:00:00.000000Z';
const indexes = [
  'idx_library_episodes_resume',
  'idx_library_episodes_updated_cursor',
];

final class _HistoryTransaction extends Fake implements LibraryTransaction {
  _HistoryTransaction(this.rows);

  final List<LibraryWatchRecord> rows;
  int reads = 0;

  @override
  Future<List<LibraryWatchRecord>> watchHistory() async {
    reads++;
    return rows;
  }
}

void main() {
  late Directory root;
  late VelaDataDir data;
  late String path;
  late Database db;
  late SqliteLibraryRepository repo;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-cursor-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    path = data.child(p.join('library', 'vela.db'));
    repo = await SqliteLibraryRepository.open(data);
    db = sqlite3.open(path);
  });
  tearDown(() async {
    db.close();
    await repo.close();
    await root.delete(recursive: true);
  });

  LibraryWatchRecord watch(String id) => LibraryWatchRecord(
    recordId: id,
    displayTitle: id,
    lastOpenedAt: DateTime.parse(stamp),
    lastPositionMs: 10,
    durationMs: 100,
  );

  test('history IDs and half-open ranges agree with the fallback', () async {
    final records = [
      'p',
      'p-1',
      'p~',
      'p~0a1b',
      'p~ff',
      'p~~',
      'p~~0',
      'p~\u0080',
      'p2~0a',
      'q~ab',
      '~0a',
    ].map(watch).toList();
    final memory = _HistoryTransaction(records);
    await repo.transaction<void>((tx) async {
      for (final row in records) {
        await tx.putWatch(row);
      }
      for (final (ids, prefixes, expected) in [
        ({'p', 'missing'}, <String>{}, ['p']),
        ({'p-1'}, {''}, ['p-1']),
        (<String>{}, {'p'}, ['p~', 'p~0a1b', 'p~ff']),
        (<String>{}, {'', 'q'}, ['q~ab']),
        (
          {'p', 'p~0a1b'},
          {'p', 'q'},
          ['p', 'p~', 'p~0a1b', 'p~ff', 'q~ab'],
        ),
      ]) {
        for (final source in <LibraryTransaction>[tx, memory]) {
          final result = await SqliteLibraryRepository.watchHistoryByIds(
            source,
            ids,
            prefixes: prefixes,
          );
          expect(result.keys, unorderedEquals(expected));
          for (final id in expected) {
            expect(result[id]!.recordId, id);
            expect(result[id]!.displayTitle, id);
          }
        }
      }
    });
  });

  test('empty history requests skip SQL and fallback reads', () async {
    final memory = _HistoryTransaction([]);
    for (final prefixes in [<String>{}, {''}]) {
      final result = await historyByIds(
        memory,
        {},
        (sql, [List<Object?> args = const []]) => fail('unexpected query: $sql'),
        (_) => fail('unexpected decode'),
        prefixes: prefixes,
      );
      expect(result, isEmpty);
      expect(
        await SqliteLibraryRepository.watchHistoryByIds(
          memory,
          {},
          prefixes: prefixes,
        ),
        isEmpty,
      );
    }
    expect(memory.reads, 0);
  });

  test('history requests use primary key searches for every branch', () async {
    for (final (ids, prefixes) in [
      ({'legacy'}, <String>{}),
      ({'legacy'}, {''}),
      (<String>{}, {'p'}),
      ({'legacy'}, {'p'}),
    ]) {
      var queries = 0;
      final memory = _HistoryTransaction([]);
      await historyByIds(
        memory,
        ids,
        (sql, [List<Object?> args = const []]) async {
          queries++;
          final plan = db
              .select('EXPLAIN QUERY PLAN $sql', args)
              .map((row) => row['detail'] as String)
              .join(' | ');
          const index = 'USING INDEX sqlite_autoindex_watch_history_1';
          final scan = RegExp(r'SCAN (watch_history|w)\b');
          expect(scan.hasMatch(plan), isFalse, reason: plan);
          final byId = contains('SEARCH watch_history $index (record_id=?)');
          final byRange = contains(
            'SEARCH w $index (record_id>? AND record_id<?)',
          );
          expect(plan, ids.isEmpty ? isNot(byId) : byId);
          expect(plan, prefixes.contains('p') ? byRange : isNot(byRange));
          return [];
        },
        (_) => fail('EXPLAIN returned a history row'),
        prefixes: prefixes,
      );
      expect(queries, 1);
      expect(memory.reads, 0);
    }
  });

  test('history ranges skip 2000 unrelated rows and malformed JSON', () async {
    await repo.transaction<void>((tx) => tx.putWatch(watch('p~0a1b')));
    db.execute('''
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<2000)
      INSERT INTO watch_history(record_id, opened_us, history)
      SELECT 'other-' || i, i, history FROM n CROSS JOIN watch_history
      WHERE record_id='p~0a1b'
    ''');
    db.execute(
      "INSERT INTO watch_history(record_id, opened_us, history) VALUES('p~~', 0, '{')",
    );
    expect(
      db.select('SELECT count(*) FROM watch_history').single.values.single,
      2002,
    );
    await repo.transaction<void>((tx) async {
      for (final ids in [<String>{}, {'p~0a1b'}]) {
        final result = await SqliteLibraryRepository.watchHistoryByIds(
          tx,
          ids,
          prefixes: {'p'},
        );
        expect(result.values.single.recordId, 'p~0a1b');
      }
    });
  });

  void seed(
    String id,
    int number, {
    int position = 30000,
    int completed = 0,
    String? at = stamp,
    int revision = 0,
  }) {
    db.execute(
      "INSERT OR IGNORE INTO library_series VALUES (?, ?, NULL, NULL, '{}', ?, ?)",
      [id, id, stamp, stamp],
    );
    db.execute(
      '''INSERT INTO library_episodes(series_id,episode_key,title,episode_number,
      position_ms,duration_ms,completed,updated_at,last_watched_at,revision)
      VALUES(?,?,?,?,?,300000,?,?,?,?)''',
      [id, 'ep$number', id, number, position, completed, stamp, at, revision],
    );
    db.execute(
      "INSERT OR IGNORE INTO media_source_endpoints(endpoint_id,kind,display_name,base_uri,read_only,supports_search,supports_browse) VALUES('local','localFile','local','file:///media',1,0,1)",
    );
    db.execute(
      "INSERT INTO source_items(endpoint_id,provider_item_id,kind,locator,series_id,episode_key) VALUES('local',?,'localFile',?,?,?)",
      ['$id-$number', '/media/$id-$number.mkv', id, 'ep$number'],
    );
  }

  test('fresh schema uses both production index plans', () {
    expect(db.userVersion, 5);
    for (final (i, sql, args) in [
      (0, resumeSql, <Object?>[]),
      (1, updatedBoundarySql, <Object?>[stamp, 'a', 'ep1', 20]),
    ]) {
      final plan = db
          .select('EXPLAIN QUERY PLAN $sql', args)
          .map((r) => r['detail'])
          .join(' | ');
      stdout.writeln(plan);
      expect(plan, contains(indexes[i]));
      expect(plan, isNot(contains('TEMP B-TREE FOR ORDER BY')));
    }
  });

  test('v6 refuses verify and open without quarantine', () async {
    await repo.close();
    seed('future', 1);
    db.userVersion = 6;
    db.select('PRAGMA wal_checkpoint(TRUNCATE)');
    final file = File(path);
    final before = file.readAsBytesSync();
    final refused = throwsA(
      isA<UnsupportedLibrarySchema>().having((e) => e.version, 'version', 6),
    );
    expect(() => verifyLibrary(db), refused);
    db.close();
    try {
      await expectLater(SqliteLibraryRepository.open(data), refused);
      expect(file.readAsBytesSync(), before);
      expect(
        file.parent.listSync().where(
          (f) =>
              f.path.startsWith('$path.corrupt.') ||
              f.path.endsWith('.snapshot'),
        ),
        isEmpty,
      );
    } finally {
      db = sqlite3.open(path, mode: OpenMode.readOnly);
    }
    expect(db.userVersion, 6);
    expect(
      db.select('SELECT series_id FROM library_episodes').single['series_id'],
      'future',
    );
  });

  Future<void> prepareV4() async {
    await repo.close();
    seed('prior', 1);
    for (final name in indexes) {
      db.execute('DROP INDEX $name');
    }
    db.userVersion = 4;
  }

  test('v4 waits for recovery and retries a stale pre-lock snapshot', () async {
    await prepareV4();
    db.execute(
      "INSERT INTO profile_import_journal VALUES (1,'op','{}','applying',NULL)",
    );
    final blocked = initializeLibrarySchema(db);
    expect(blocked.version, 4);
    expect(db.userVersion, 4);
    expect(blocked.deferredReasons, [profileImportJournalReason]);
    expect(blocked.snapshotPath, isNull);
    const indexNames =
        "SELECT name FROM sqlite_schema WHERE name GLOB 'idx_library_episodes_*'";
    expect(db.select(indexNames), isEmpty);
    db.execute('DELETE FROM profile_import_journal');

    const key = "WHERE series_id='prior' AND episode_key='ep1'";
    const read = 'SELECT position_ms FROM library_episodes $key';
    expect(db.select(read).single['position_ms'], 30000);
    final status = initializeLibrarySchema(
      db,
      faults: const LibrarySchemaFaultPlan(
        raceBeforeLockSql:
            'UPDATE library_episodes SET position_ms=position_ms+1 $key',
      ),
    );
    expect(status.version, 5);
    expect(db.userVersion, 5);
    expect(db.select(read).single['position_ms'], 30001);
    expect(
      db.select(indexNames).map((r) => r['name']),
      unorderedEquals(indexes),
    );
    final snapshot = sqlite3.open(
      status.snapshotPath!,
      mode: OpenMode.readOnly,
    );
    try {
      expect(snapshot.userVersion, 4);
      expect(snapshot.select(indexNames), isEmpty);
      expect(snapshot.select(read).single['position_ms'], 30001);
    } finally {
      snapshot.close();
    }
  });

  for (final version in [3, 4]) {
    test(
      'v$version preserves data and snapshot, DDL and disk-full failures roll back',
      () async {
        await prepareV4();
        if (version == 3) {
          for (final row in db.select(
            "SELECT name FROM sqlite_schema WHERE type='table' AND name GLOB 'stream_*'",
          )) {
            db.execute('DROP TABLE "${row['name']}"');
          }
        } else {
          db.execute(
            "INSERT INTO stream_favorites(favorite_id,work_id,created_at,updated_at) VALUES('f','w',?,?)",
            [stamp, stamp],
          );
        }
        db.userVersion = version;
        for (final fault in [
          LibrarySchemaFault.upgradeInterrupted,
          LibrarySchemaFault.upgradeDiskFull,
        ]) {
          expect(
            () => initializeLibrarySchema(
              db,
              faults: LibrarySchemaFaultPlan(schema: fault),
            ),
            throwsA(isA<LibraryMigrationFault>()),
          );
          expect(db.userVersion, version);
          expect(
            db.select(
              "SELECT name FROM sqlite_schema WHERE name GLOB 'idx_library_episodes_*'",
            ),
            isEmpty,
          );
          expect(
            db.select(
              "SELECT name FROM sqlite_schema WHERE name='stream_favorites'",
            ),
            hasLength(version == 3 ? 0 : 1),
          );
        }
        final status = initializeLibrarySchema(db);
        expect(status.version, 5);
        expect(db.userVersion, 5);
        final snapshot = sqlite3.open(
          status.snapshotPath!,
          mode: OpenMode.readOnly,
        );
        try {
          expect(snapshot.userVersion, version);
          expect(
            db.select('SELECT * FROM library_episodes').single.values.toList(),
            snapshot
                .select('SELECT * FROM library_episodes')
                .single
                .values
                .toList(),
          );
        } finally {
          snapshot.close();
        }
        expect(
          db.select('SELECT * FROM stream_legacy_map'),
          hasLength(version == 3 ? 1 : 0),
        );
        if (version == 4) {
          expect(
            db.select('SELECT work_id FROM stream_favorites').single['work_id'],
            'w',
          );
        }
        expect(
          db
              .select(
                "SELECT name FROM sqlite_schema WHERE name GLOB 'idx_library_episodes_*'",
              )
              .map((r) => r['name']),
          unorderedEquals(indexes),
        );
      },
    );
  }

  void favorites(int count) {
    db.execute(
      '''WITH RECURSIVE n(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM n WHERE i<?)
        INSERT INTO stream_favorites(favorite_id,work_id,chapter_key,created_at,updated_at)
        SELECT printf('f%04d',i),printf('w%04d',i),CASE WHEN i=? THEN 'chapter' ELSE '' END,?,?
        FROM n''',
      [count, count, stamp, stamp],
    );
  }

  for (final n in [0, 1, 499, 500, 501, 1000, 1007]) {
    test(
      'favorites count=$n, identical timestamps, chapter excluded',
      () async {
        favorites(n);
        final ids = <String>[];
        String? cursor;
        do {
          final page = await repo.queryFavoritesPage(
            cursor: cursor,
            limit: 500,
          );
          expect(page.invalidated, isFalse);
          expect(() => page.items.clear(), throwsUnsupportedError);
          ids.addAll(page.items.map((e) => e.favoriteId));
          cursor = page.nextCursor;
          expect(cursor != null, ids.length < n);
          if (cursor != null) expect(page.items, hasLength(500));
        } while (cursor != null);
        expect(
          ids,
          List.generate(n, (i) => 'f${i.toString().padLeft(4, '0')}'),
        );
      },
    );
  }

  test(
    'scope, signature, repository, own and external commit fence both cursors',
    () async {
      favorites(3);
      seed('z', 1);
      seed('a', 2);
      seed('a', 1);
      final first = await repo.queryUpdatedEpisodesPage(limit: 1);
      expect(first.items.single.episodeKey, 'ep1');
      final second = await repo.queryUpdatedEpisodesPage(
        cursor: first.nextCursor,
        limit: 1,
      );
      expect(second.items.single.episodeKey, 'ep2');
      final end = await repo.queryUpdatedEpisodesPage(
        cursor: second.nextCursor,
        limit: 1,
      );
      expect(end.items.single.seriesCanonicalId, 'z');
      expect(end.nextCursor, isNull);
      final token = (await repo.queryFavoritesPage(limit: 1)).nextCursor!;
      Future<void> invalid(String cursor) async {
        final page = await repo.queryFavoritesPage(cursor: cursor);
        expect(page.invalidated, isTrue);
        expect(page.items, isEmpty);
        expect(page.nextCursor, isNull);
      }

      await invalid(first.nextCursor!);
      await invalid('${token}x');
      await invalid('malformed');
      await expectLater(repo.queryFavoritesPage(limit: 0), throwsArgumentError);
      await expectLater(
        repo.transaction<void>((tx) async {
          await tx.removeWatch('x');
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      expect(
        (await repo.queryFavoritesPage(cursor: token)).items,
        hasLength(2),
      );
      final other = await SqliteLibraryRepository.open(data);
      try {
        expect(
          (await other.queryFavoritesPage(cursor: token)).invalidated,
          isTrue,
        );
        final current = (await repo.queryFavoritesPage(limit: 1)).nextCursor!;
        await other.addStreamFavorite(
          workId: 'new',
          now: DateTime.parse(stamp).add(const Duration(microseconds: 1)),
        );
        await invalid(current);
      } finally {
        await other.close();
      }
      final current = await repo.queryFavoritesPage(limit: 1);
      expect(current.items.single.workId, 'new');
      expect(
        (await repo.queryFavoritesPage(cursor: current.nextCursor)).items,
        hasLength(3),
      );
      await repo.removeStreamFavorite('new');
      await invalid(current.nextCursor!);
      expect(
        (await repo.queryUpdatedEpisodesPage(cursor: first.nextCursor))
            .invalidated,
        isTrue,
      );
      db.execute('DROP TABLE stream_favorites');
      await expectLater(repo.queryFavoritesPage(), throwsA(isA<Exception>()));
    },
  );

  test('continue projection matches workspace across merges, old progress, credits, gaps and completed works', () async {
    seed('done', 1, completed: 1);
    seed('next', 1, completed: 1);
    seed('next', 2, position: 0, at: null);
    seed('legacy', 1, at: null);
    seed('zero', 1, position: 0);
    seed('target', 1, position: 0, at: null);
    seed('alias', 1, revision: 2);
    seed('target', 2, position: 0, at: null);
    seed('ed', 1);
    seed('ed', 2, position: 0, at: null);
    seed('pristine', 1, position: 0, at: null);
    seed('gap', 1, completed: 1);
    seed('gap', 4, position: 0, at: null);
    seed('split', 1);
    db.execute(
      "INSERT INTO identity_overrides VALUES ('m',1,'merge','alias','target',?,NULL,NULL,NULL)",
      [stamp],
    );
    db.execute(
      "INSERT INTO identity_overrides VALUES ('s',2,'split','split','ed',?,'local','split-1',NULL)",
      [stamp],
    );
    final data = (await readWorkspaceCatalog(repo)).data;
    final engine = IdentityResolutionEngine(data.overrides);
    final selection = SourceSelectionPolicy(
      identity: engine,
      facts: data.facts,
    );
    List<LibraryEpisodeRecord> ed(List<LibraryEpisodeRecord> rows) => [
      for (final row in rows)
        if (row.seriesCanonicalId == 'ed' && row.episodeNumber == 1)
          LibraryEpisodeRecord(
            seriesCanonicalId: 'ed',
            episodeKey: row.episodeKey,
            title: row.title,
            updatedAt: row.updatedAt,
            lastWatchedAt: row.lastWatchedAt,
            episodeNumber: 1,
            lastPositionMs: 30000,
            durationMs: 300000,
            recommendNext: true,
          )
        else
          row,
    ];
    List<Object?> fields(ContinueEntry e) {
      final a = e.action;
      return [
        e.seriesCanonicalId,
        e.watchedAt,
        a.state,
        a.episode?.episodeKey,
        a.startPositionMs,
        a.progress,
        a.remainingMs,
        a.label,
        a.skippedGapFromEpisode,
        a.skippedGapToEpisode,
        a.skippedGapCount,
        a.candidates.map((s) => s.key).toList(),
      ];
    }

    for (final overlay in [false, true]) {
      final baseline = <ContinueEntry>[];
      for (final s in data.allSeries) {
        final id = s.canonicalId;
        if (engine.resolveSeries(id) != id) continue;
        final raw = data.episodesByResolvedSeries[id]!;
        final rows = overlay ? ed(raw) : raw;
        final action = SeriesPlaybackActionResolver.resolve(
          resolvedSeriesId: id,
          episodes: rows,
          sources: data.allSourceItems.where(
            (item) => engine.resolve(item) == id,
          ),
          selection: selection,
          isMovie: SeriesPlaybackActionResolver.inferIsMovie(
            episodes: rows,
            seriesTitle: s.displayTitle,
          ),
        );
        if (action.showInContinueWatching) {
          final times =
              rows.map((e) => e.lastWatchedAt).whereType<DateTime>().toList()
                ..sort();
          baseline.add((
            seriesCanonicalId: id,
            watchedAt: times.lastOrNull ?? s.updatedAt,
            action: action,
          ));
        }
      }
      baseline.sort((a, b) => b.watchedAt.compareTo(a.watchedAt));
      final actual = await repo.queryContinueWatchingIndexed(
        projectMergedEpisodes:
            WorkspaceLibraryCoordinator.projectMergedEpisodes,
        resumeProjection: overlay ? ed : null,
        resumeSeriesIds: const {'ed'},
      );
      expect(actual.map(fields), baseline.map(fields));
      expect(
        actual.map((e) => e.seriesCanonicalId),
        unorderedEquals(['next', 'legacy', 'zero', 'target', 'ed', 'gap']),
      );
      expect(
        actual
            .singleWhere((e) => e.seriesCanonicalId == 'ed')
            .action
            .episode
            ?.episodeNumber,
        overlay ? 2 : 1,
      );
      expect(
        actual
            .singleWhere((e) => e.seriesCanonicalId == 'target')
            .action
            .episode
            ?.revision,
        2,
      );
      final top = await repo.queryContinueWatchingIndexed(
        projectMergedEpisodes:
            WorkspaceLibraryCoordinator.projectMergedEpisodes,
        resumeProjection: overlay ? ed : null,
        resumeSeriesIds: const {'ed'},
        limit: 1,
      );
      expect(top.map(fields), baseline.take(1).map(fields));
    }
  });
}
