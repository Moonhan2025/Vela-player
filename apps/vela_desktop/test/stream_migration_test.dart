import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/config/profile_backup_recovery_adapter.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/library_recovery.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

const _legacyTables = <String>[
  'library_series',
  'library_episodes',
  'media_source_endpoints',
  'source_items',
  'source_item_facts',
  'identity_evidence',
  'identity_overrides',
  'watch_history',
  'pending_watch',
  'danmaku_episode_bindings',
  'danmaku_series_bindings',
  'display_overrides',
  'manual_bangumi_bindings',
  'series_preferences',
  'offline_danmaku_index',
  'legacy_migration',
];

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-stream-migration-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  VelaDataDir newData(String name) {
    final base = Directory(p.join(root.path, name))..createSync(recursive: true);
    return VelaDataDir.resolve({'LOCALAPPDATA': base.path});
  }

  String dbPathOf(VelaDataDir data) =>
      data.child(p.join('library', 'vela.db'));

  String createSchema(String name, int version, {bool wal = false, bool seed = true}) {
    final data = newData(name);
    final path = dbPathOf(data);
    File(path).parent.createSync(recursive: true);
    final db = sqlite3.open(path);
    try {
      if (wal) {
        db.execute('PRAGMA journal_mode = WAL');
        db.execute('PRAGMA wal_autocheckpoint = 0');
        db.config.setIntConfig(1006, 1);
      }
      _applySchemaVersion(db, version);
      if (seed) _seedLegacy(db);
    } finally {
      db.close();
    }
    return path;
  }

  test('fresh database reaches v4 with stream schema and empty legacy map', () async {
    final data = newData('fresh');
    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, currentLibrarySchemaVersion);
    expect(repo.deferredUpgradeReasons, isEmpty);
    expect(repo.preUpgradeSnapshotPath, isNull);
    expect(repo.needsSchemaUpgrade, isFalse);
    await repo.close();

    final db = sqlite3.open(dbPathOf(data), mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(db.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(_tableNames(db), containsAll([
        'stream_legacy_map',
        'stream_progress',
        'stream_bindings',
        'stream_rule_snapshots',
        'stream_favorites',
      ]));
      expect(_columns(db, 'stream_progress'), [
        'work_id',
        'chapter_key',
        'timeline_kind',
        'timeline_ref',
        'part_key',
        'binding_revision',
        'position_ms',
        'duration_ms',
        'watched_ms',
        'completed',
        'revision',
        'updated_at',
      ]);
      expect(_columns(db, 'stream_bindings'), containsAll([
        'binding_id',
        'resource_id',
        'resource_revision',
        'work_id',
        'chapter_key',
        'part_key',
        'segment_start_ms',
        'segment_end_ms',
        'binding_revision',
        'evidence_kind',
        'evidence_ref',
        'evidence_json',
      ]));
      expect(_columns(db, 'stream_legacy_map'), containsAll([
        'source_table',
        'source_key',
        'work_id',
        'chapter_key',
        'destination_kind',
        'destination_table',
        'destination_key',
        'evidence_status',
        'reason',
      ]));
      expect(db.select('SELECT * FROM stream_progress'), isEmpty);
      expect(db.select('SELECT * FROM stream_bindings'), isEmpty);
      expect(db.select('SELECT * FROM stream_legacy_map'), isEmpty);
      expect(db.select('SELECT * FROM stream_rule_snapshots'), isEmpty);
      expect(db.select('SELECT * FROM stream_favorites'), isEmpty);
    } finally {
      db.close();
    }
  });

  test('v3 migration preserves every legacy row, unmatched rows and preferences and maps keys conservatively', () async {
    final data = newData('v3-preserve');
    final path = createSchema('v3-preserve', 3);
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    final keyCounts = _progressKeyCounts(beforeDb);
    beforeDb.close();

    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 4);
    expect(repo.deferredUpgradeReasons, isEmpty);
    final snapshotPath = repo.preUpgradeSnapshotPath;
    expect(snapshotPath, isNotNull);
    expect(File(snapshotPath!).existsSync(), isTrue);
    await repo.close();

    final afterDb = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(afterDb.userVersion, 4);
      expect(afterDb.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(afterDb.select('PRAGMA foreign_key_check'), isEmpty);
      expect(_dumpLegacy(afterDb), beforeRows);
      expect(afterDb.select('SELECT count(*) AS n FROM stream_progress').single['n'], 0);
      expect(afterDb.select('SELECT count(*) AS n FROM stream_bindings').single['n'], 0);
      final total = keyCounts.values.fold<int>(0, (a, b) => a + b);
      expect(afterDb.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'], total);
      for (final entry in keyCounts.entries) {
        expect(
          afterDb.select(
            'SELECT count(*) AS n FROM stream_legacy_map WHERE source_table=?',
            [entry.key],
          ).single['n'],
          entry.value,
          reason: entry.key,
        );
      }
      final episodeMap = afterDb.select(
        'SELECT * FROM stream_legacy_map WHERE source_table=?',
        ['library_episodes'],
      );
      expect(episodeMap, isNotEmpty);
      expect(episodeMap.every((r) => r['destination_kind'] == 'legacy_preserved'), isTrue);
      expect(episodeMap.every((r) => r['destination_table'] == 'library_episodes'), isTrue);
      expect(episodeMap.every((r) => r['evidence_status'] == 'missing'), isTrue);
      expect(episodeMap.every((r) => r['reason'] == 'missing_asset_evidence'), isTrue);
      final unmatched = afterDb.select(
        'SELECT * FROM stream_legacy_map WHERE destination_kind=?',
        ['unmatched'],
      );
      expect(unmatched, isNotEmpty);
      expect(unmatched.every((r) => r['reason'] == 'missing_identity'), isTrue);
      expect(unmatched.every((r) => r['work_id'] == null), isTrue);
      final pref = afterDb.select('SELECT * FROM series_preferences').single;
      expect(pref['slot_ref'], 'custom:alpha');
      expect(jsonDecode(pref['payload'] as String), {'audioLanguage': 'ja'});
      final unmatchedWatch = afterDb.select(
        "SELECT * FROM watch_history WHERE record_id='w-unmatched'",
      ).single;
      expect(jsonDecode(unmatchedWatch['history'] as String)['lastPositionMs'], 321);
      final pending = afterDb.select(
        "SELECT * FROM pending_watch WHERE record_id='p-unmatched'",
      ).single;
      expect(pending['status'], 'pending');
      expect(jsonDecode(pending['history'] as String)['lastPositionMs'], 777);
    } finally {
      afterDb.close();
    }

    final snapshotDb = sqlite3.open(snapshotPath, mode: OpenMode.readOnly);
    try {
      expect(snapshotDb.userVersion, 3);
      expect(snapshotDb.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(snapshotDb.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
      expect(snapshotDb.select('SELECT count(*) AS n FROM series_preferences').single['n'], 1);
      expect(_tableNames(snapshotDb), isNot(contains('stream_progress')));
    } finally {
      snapshotDb.close();
    }
  });

  test('v1 v2 v3 and fresh paths all migrate to v4 while conserving rows', () async {
    for (final version in [0, 1, 2, 3]) {
      final name = 'path-v$version';
      final data = newData(name);
      final path = dbPathOf(data);
      if (version > 0) {
        createSchema(name, version);
      }
      final before = version > 0
          ? () {
              final db = sqlite3.open(path, mode: OpenMode.readOnly);
              try {
                return _dumpLegacy(db);
              } finally {
                db.close();
              }
            }()
          : const <String, List<Map<String, Object?>>>{};
      final repo = await SqliteLibraryRepository.open(data);
      expect(repo.schemaVersion, 4, reason: 'from v$version');
      await repo.close();
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(db.userVersion, 4, reason: 'from v$version');
        expect(_tableNames(db), contains('stream_legacy_map'));
        if (version > 0) {
          if (version == 3) {
            expect(_dumpLegacy(db), before, reason: 'from v$version');
          } else {
            expect(
              db.select('SELECT * FROM series_preferences').single['slot_ref'],
              'custom:alpha',
              reason: 'from v$version',
            );
            expect(
              db.select("SELECT display_title FROM library_series WHERE canonical_id='s1'").single['display_title'],
              'Orbit',
              reason: 'from v$version',
            );
            expect(
              db.select("SELECT provider_item_id FROM source_items WHERE endpoint_id='local'").single['provider_item_id'],
              'item-1',
              reason: 'from v$version',
            );
            expect(
              db.select("SELECT count(*) AS n FROM pending_watch WHERE record_id='p-unmatched'").single['n'],
              1,
              reason: 'from v$version',
            );
          }
          final n = db.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'] as int;
          final counts = [for (final t in ['library_episodes', 'watch_history', 'pending_watch'])
            db.select('SELECT count(*) AS n FROM $t').single['n'] as int];
          expect(n, counts.fold<int>(0, (a, b) => a + b), reason: 'from v$version');
        }
      } finally {
        db.close();
      }
    }
  });

  test('non-empty WAL v3 snapshot is self-contained and migration keeps WAL rows', () async {
    final data = newData('wal');
    final path = createSchema('wal', 3, wal: true);
    final wal = File('$path-wal');
    expect(wal.existsSync(), isTrue);
    expect(wal.lengthSync(), greaterThan(32));

    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 4);
    final snapshotPath = repo.preUpgradeSnapshotPath!;
    expect(File(snapshotPath).existsSync(), isTrue);
    await repo.close();

    final isolated = await Directory.systemTemp.createTemp('vela-wal-snapshot-');
    addTearDown(() async {
      if (await isolated.exists()) await isolated.delete(recursive: true);
    });
    final copied = File(p.join(isolated.path, 'snapshot.db'));
    await File(snapshotPath).copy(copied.path);
    final snapDb = sqlite3.open(copied.path, mode: OpenMode.readOnly);
    try {
      expect(snapDb.userVersion, 3);
      expect(snapDb.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(snapDb.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
      expect(snapDb.select('SELECT count(*) AS n FROM watch_history').single['n'], 2);
    } finally {
      snapDb.close();
    }
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(db.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
      expect(db.select('SELECT count(*) AS n FROM watch_history').single['n'], 2);
      expect(db.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'], greaterThan(0));
    } finally {
      db.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });

  test('backup interruption keeps v3 intact without quarantine and retry succeeds', () async {
    final data = newData('backup-fail');
    final path = createSchema('backup-fail', 3);
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    beforeDb.close();

    for (final fault in [
      LibraryBackupFault.afterTempWrite,
      LibraryBackupFault.beforeVerify,
      LibraryBackupFault.beforeRename,
    ]) {
      Object? error;
      try {
        await SqliteLibraryRepository.open(
          data,
          faults: LibrarySchemaFaultPlan(backup: fault),
        );
      } catch (e) {
        error = e;
      }
      expect(error, isA<LibrarySnapshotFailure>(), reason: '$fault');
      expect(classifyLibraryFailure(error!), isNot(LibraryFailureKind.corruptDatabase));
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(db.userVersion, 3, reason: '$fault');
        expect(_dumpLegacy(db), beforeRows, reason: '$fault');
        expect(_tableNames(db), isNot(contains('stream_progress')));
      } finally {
        db.close();
      }
      expect(_corruptFiles(path), isEmpty, reason: '$fault');
      expect(_snapshotFiles(path), isEmpty, reason: '$fault');
    }

    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 4);
    expect(repo.preUpgradeSnapshotPath, isNotNull);
    await repo.close();
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(_dumpLegacy(db), beforeRows);
    } finally {
      db.close();
    }
  });

  test('migration interruption rolls back v4 schema atomically and retry succeeds', () async {
    for (final fault in [
      LibrarySchemaFault.upgradeInterrupted,
      LibrarySchemaFault.upgradeAfterMapInterrupted,
    ]) {
      final name = 'migration-fail-${fault.name}';
      final data = newData(name);
      final path = createSchema(name, 3);
      final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
      final beforeRows = _dumpLegacy(beforeDb);
      beforeDb.close();

      Object? error;
      try {
        await SqliteLibraryRepository.open(
          data,
          faults: LibrarySchemaFaultPlan(schema: fault),
        );
      } catch (e) {
        error = e;
      }
      expect(error, isA<LibraryMigrationFault>(), reason: '$fault');
      expect(classifyLibraryFailure(error!), isNot(LibraryFailureKind.corruptDatabase));
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(db.userVersion, 3, reason: '$fault');
        expect(_dumpLegacy(db), beforeRows, reason: '$fault');
        expect(_tableNames(db), isNot(contains('stream_progress')), reason: '$fault');
        expect(_tableNames(db), isNot(contains('stream_legacy_map')), reason: '$fault');
      } finally {
        db.close();
      }
      expect(_corruptFiles(path), isEmpty, reason: '$fault');
      final snapshots = _snapshotFiles(path);
      expect(snapshots, hasLength(1), reason: '$fault');

      final snapshotDb = sqlite3.open(snapshots.single, mode: OpenMode.readOnly);
      try {
        expect(snapshotDb.userVersion, 3, reason: '$fault');
      } finally {
        snapshotDb.close();
      }

      final repo = await SqliteLibraryRepository.open(data);
      expect(repo.schemaVersion, 4, reason: '$fault');
      await repo.close();
      final after = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(after.userVersion, 4, reason: '$fault');
        expect(_dumpLegacy(after), beforeRows, reason: '$fault');
        expect(
          after.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'],
          _progressKeyCounts(after).values.fold<int>(0, (a, b) => a + b),
          reason: '$fault',
        );
      } finally {
        after.close();
      }
    }
  });

  test('disk full during backup or migration keeps v3, never quarantines and retry succeeds', () async {
    final backupData = newData('disk-full-backup');
    final backupPath = createSchema('disk-full-backup', 3);
    final backupBefore = () {
      final db = sqlite3.open(backupPath, mode: OpenMode.readOnly);
      try {
        return _dumpLegacy(db);
      } finally {
        db.close();
      }
    }();
    Object? backupError;
    try {
      await SqliteLibraryRepository.open(
        backupData,
        faults: const LibrarySchemaFaultPlan(
          backup: LibraryBackupFault.beforeRename,
          resultCode: 13,
        ),
      );
    } catch (e) {
      backupError = e;
    }
    expect(backupError, isA<LibrarySnapshotFailure>());
    expect(classifyLibraryFailure(backupError!), LibraryFailureKind.permissionOrIo);
    final backupDb = sqlite3.open(backupPath, mode: OpenMode.readOnly);
    try {
      expect(backupDb.userVersion, 3);
      expect(_dumpLegacy(backupDb), backupBefore);
    } finally {
      backupDb.close();
    }
    expect(_corruptFiles(backupPath), isEmpty);
    expect(_snapshotFiles(backupPath), isEmpty);

    final migrationData = newData('disk-full-migration');
    final migrationPath = createSchema('disk-full-migration', 3);
    final migrationBefore = () {
      final db = sqlite3.open(migrationPath, mode: OpenMode.readOnly);
      try {
        return _dumpLegacy(db);
      } finally {
        db.close();
      }
    }();
    Object? migrationError;
    try {
      await SqliteLibraryRepository.open(
        migrationData,
        faults: const LibrarySchemaFaultPlan(
          schema: LibrarySchemaFault.upgradeDiskFull,
          resultCode: 13,
        ),
      );
    } catch (e) {
      migrationError = e;
    }
    expect(migrationError, isA<LibraryMigrationFault>());
    expect(classifyLibraryFailure(migrationError!), LibraryFailureKind.permissionOrIo);
    final migrationDb = sqlite3.open(migrationPath, mode: OpenMode.readOnly);
    try {
      expect(migrationDb.userVersion, 3);
      expect(_dumpLegacy(migrationDb), migrationBefore);
      expect(_tableNames(migrationDb), isNot(contains('stream_progress')));
    } finally {
      migrationDb.close();
    }
    expect(_corruptFiles(migrationPath), isEmpty);

    final retry = await SqliteLibraryRepository.open(backupData);
    expect(retry.schemaVersion, 4);
    await retry.close();
    final retry2 = await SqliteLibraryRepository.open(migrationData);
    expect(retry2.schemaVersion, 4);
    await retry2.close();
  });

  test('unfinished v3 profile import blocks v4 until old-semantics recovery completes', () async {
    final data = newData('old-import');
    final path = dbPathOf(data);
    File(path).parent.createSync(recursive: true);
    final originalOpened = DateTime.utc(2026, 12, 10, 12);
    final originalWatch = LibraryWatchRecord(
      recordId: 'w-import',
      seriesCanonicalId: 's1',
      episodeKey: 'ep1',
      displayTitle: 'Orbit 01',
      lastOpenedAt: originalOpened,
      lastPositionMs: 30000,
      durationMs: 120000,
      metadata: {
        'displayTitle': 'Orbit 01',
        'episodeKey': 'ep1',
        'lastPositionMs': 30000,
        'durationMs': 120000,
        'lastOpenedAt': originalOpened.toIso8601String(),
      },
    );
    final rollback = ProfileSqliteRollbackSnapshot(watchHistory: [originalWatch]);
    final profile = const VelaProfileBackup(
      exportedAtUtcIso: '2026-12-13T00:00:00Z',
      appVersion: '1.0.0',
    );
    final db = sqlite3.open(path);
    try {
      _applySchemaVersion(db, 3);
      db.execute('''
        CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT;
        INSERT INTO legacy_migration VALUES (1);
      ''');
      db.execute(
        'INSERT INTO watch_history(record_id, endpoint_id, provider_item_id, series_id, opened_us, history) '
        'VALUES (?,?,?,?,?,?)',
        [
          'w-import',
          null,
          null,
          's1',
          originalOpened.microsecondsSinceEpoch,
          jsonEncode({
            'displayTitle': 'Orbit 01',
            'episodeKey': 'ep1',
            'lastPositionMs': 99999,
            'durationMs': 120000,
            'lastOpenedAt': originalOpened.toIso8601String(),
          }),
        ],
      );
      db.execute(
        'INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) '
        'VALUES (1, ?, ?, ?, ?)',
        ['op-old', profile.encodePrettyJson(), 'applying', rollback.toJsonString()],
      );
    } finally {
      db.close();
    }

    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    expect(repo.schemaVersion, 3);
    expect(repo.deferredUpgradeReasons, contains(profileImportJournalReason));
    expect(repo.preUpgradeSnapshotPath, isNull);
    final rawWhileOpen = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(rawWhileOpen.userVersion, 3);
      expect(_tableNames(rawWhileOpen), isNot(contains('stream_progress')));
    } finally {
      rawWhileOpen.close();
    }
    await expectLater(
      repo.ensureCurrentSchema(),
      throwsA(isA<LibraryMigrationDeferred>().having(
        (e) => e.reasons,
        'reasons',
        contains(profileImportJournalReason),
      )),
    );
    expect(classifyLibraryFailure(
      const LibraryMigrationDeferred([profileImportJournalReason]),
    ), LibraryFailureKind.recoveryRequired);

    final service = VelaProfileBackupService(
      directory: Directory(data.rootPath),
      repository: repo,
    );
    final recovery = await service.recoverPendingImport();
    expect(recovery.success, isTrue);
    await repo.readSnapshot((v) async {
      expect(await v.pendingImport(), isNull);
      final watch = (await v.watchHistory()).single;
      expect(watch.lastPositionMs, 30000);
    });
    expect(repo.schemaVersion, 3);

    await repo.ensureCurrentSchema();
    expect(repo.schemaVersion, 4);
    expect(repo.preUpgradeSnapshotPath, isNotNull);
    await repo.close();
    final after = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(after.userVersion, 4);
      expect(_tableNames(after), containsAll(['stream_progress', 'stream_legacy_map']));
      expect(after.select('SELECT * FROM profile_import_journal'), isEmpty);
      expect(after.select('SELECT * FROM watch_history').single['record_id'], 'w-import');
      expect(after.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'], 1);
    } finally {
      after.close();
    }
  });

  test('legacy journal file blocks v4, failed recovery keeps v3 with recoverable error', () async {
    final data = newData('legacy-journal');
    final path = createSchema('legacy-journal', 3);
    final journal = File(p.join(p.dirname(path), '.profile-import.json'));
    journal.writeAsStringSync('{}');
    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 3);
    expect(repo.deferredUpgradeReasons, contains(legacyProfileJournalReason));
    final raw = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(raw.userVersion, 3);
      expect(_tableNames(raw), isNot(contains('stream_legacy_map')));
    } finally {
      raw.close();
    }
    final service = VelaProfileBackupService(
      directory: Directory(data.rootPath),
      repository: repo,
    );
    expect((await service.recoverPendingImport()).success, isTrue);
    expect(journal.existsSync(), isFalse);
    await repo.ensureCurrentSchema();
    expect(repo.schemaVersion, 4);
    await repo.close();

    final blockedData = newData('broken-import');
    final blockedPath = dbPathOf(blockedData);
    File(blockedPath).parent.createSync(recursive: true);
    final db = sqlite3.open(blockedPath);
    try {
      _applySchemaVersion(db, 3);
      db.execute('''
        CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT;
        INSERT INTO legacy_migration VALUES (1);
      ''');
      final profile = const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-13T00:00:00Z',
        appVersion: '1.0.0',
      );
      db.execute(
        'INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) '
        'VALUES (1, ?, ?, ?, NULL)',
        ['op-broken', profile.encodePrettyJson(), 'applying'],
      );
    } finally {
      db.close();
    }
    final blocked = await SqliteLibraryRepository.open(blockedData);
    expect(blocked.schemaVersion, 3);
    final failed = await VelaProfileBackupService(
      directory: Directory(blockedData.rootPath),
      repository: blocked,
    ).recoverPendingImport();
    expect(failed.success, isFalse);
    expect(blocked.schemaVersion, 3);
    await expectLater(
      blocked.ensureCurrentSchema(),
      throwsA(isA<LibraryMigrationDeferred>()),
    );
    await blocked.close();
    final check = sqlite3.open(blockedPath, mode: OpenMode.readOnly);
    try {
      expect(check.userVersion, 3);
      expect(_tableNames(check), isNot(contains('stream_progress')));
      expect(check.select('SELECT count(*) AS n FROM profile_import_journal').single['n'], 1);
    } finally {
      check.close();
    }
    expect(_corruptFiles(blockedPath), isEmpty);
  });

  test('DesktopLibrary recovers pending import before completing v4 upgrade', () async {
    final data = newData('desktop-order');
    final path = dbPathOf(data);
    createSchema('desktop-order', 3, seed: false);
    final db = sqlite3.open(path);
    try {
      final profile = const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-13T00:00:00Z',
        appVersion: '1.0.0',
      );
      db.execute(
        'INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) '
        'VALUES (1, ?, ?, ?, NULL)',
        ['op-prepared', profile.encodePrettyJson(), 'prepared'],
      );
    } finally {
      db.close();
    }
    final timing = StartupTimingRecorder()..startMain();
    timing.markAppFirstFrame();
    final library = DesktopLibrary(
      data,
      recorder: timing,
      endOfFrame: () async {},
    );
    try {
      await library.ready();
      expect(timing.snapshot().libraryFailure, isNull);
      expect(library.repository, isNotNull);
      expect(library.backup, isNotNull);
      expect(library.repository!.schemaVersion, 4);
      expect(await library.repository!.readSnapshot((v) => v.pendingImport()), isNull);
    } finally {
      await library.close();
    }
    final after = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(after.userVersion, 4);
      expect(_tableNames(after), contains('stream_progress'));
      expect(after.select('SELECT * FROM profile_import_journal'), isEmpty);
    } finally {
      after.close();
    }
  });

  test('repeated upgrade is idempotent and future schema is rejected without writes', () async {
    final data = newData('repeat');
    final path = createSchema('repeat', 3);
    final first = await SqliteLibraryRepository.open(data);
    expect(first.schemaVersion, 4);
    final snapshot = first.preUpgradeSnapshotPath!;
    await first.close();
    final snapshotsAfterFirst = _snapshotFiles(path);
    expect(snapshotsAfterFirst, [snapshot]);

    final rawBefore = sqlite3.open(path, mode: OpenMode.readOnly);
    final mapBefore = rawBefore.select('SELECT * FROM stream_legacy_map ORDER BY source_table, source_key');
    rawBefore.close();

    final second = await SqliteLibraryRepository.open(data);
    expect(second.schemaVersion, 4);
    expect(second.preUpgradeSnapshotPath, isNull);
    await second.close();
    expect(_snapshotFiles(path), snapshotsAfterFirst);
    final rawAfter = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(rawAfter.userVersion, 4);
      expect(
        rawAfter.select('SELECT * FROM stream_legacy_map ORDER BY source_table, source_key'),
        mapBefore,
      );
    } finally {
      rawAfter.close();
    }

    final future = sqlite3.open(path);
    try {
      future.execute('PRAGMA user_version = 5');
    } finally {
      future.close();
    }
    final bytesBefore = File(path).readAsBytesSync();
    await expectLater(
      SqliteLibraryRepository.open(data),
      throwsA(isA<UnsupportedLibrarySchema>().having((e) => e.version, 'version', 5)),
    );
    expect(File(path).readAsBytesSync(), bytesBefore);
    expect(_corruptFiles(path), isEmpty);
    expect(_snapshotFiles(path), snapshotsAfterFirst);
  });

  test('v3 snapshot restore yields readable old schema and can upgrade again', () async {
    final data = newData('restore');
    final path = createSchema('restore', 3);
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    beforeDb.close();

    final repo = await SqliteLibraryRepository.open(data);
    final snapshotPath = repo.preUpgradeSnapshotPath!;
    await repo.close();
    final v4 = sqlite3.open(path);
    try {
      v4.execute(
        'INSERT INTO stream_progress(work_id, chapter_key, timeline_kind, timeline_ref, '
        'part_key, binding_revision, position_ms, duration_ms, watched_ms, completed, revision, updated_at) '
        "VALUES ('s1','ep1','timeline','t1','part1',0,1000,2000,1000,0,1,'2026-12-14T00:00:00Z')",
      );
    } finally {
      v4.close();
    }

    final invalid = File(p.join(p.dirname(path), 'not-a-snapshot.db'));
    invalid.writeAsStringSync('broken snapshot payload');
    final bytesBeforeInvalid = File(path).readAsBytesSync();
    await expectLater(
      restoreLibraryMigrationSnapshot(
        databasePath: path,
        snapshotPath: invalid.path,
      ),
      throwsA(isA<LibrarySnapshotRestoreError>()),
    );
    expect(File(path).readAsBytesSync(), bytesBeforeInvalid);

    final restoredVersion = await restoreLibraryMigrationSnapshot(
      databasePath: path,
      snapshotPath: snapshotPath,
    );
    expect(restoredVersion, 3);
    expect(File(snapshotPath).existsSync(), isTrue);
    final restored = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(restored.userVersion, 3);
      expect(restored.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(_tableNames(restored), isNot(contains('stream_progress')));
      expect(_dumpLegacy(restored), beforeRows);
      expect(restored.select('SELECT position_ms FROM library_episodes').single['position_ms'], 30000);
      expect(restored.select('SELECT slot_ref FROM series_preferences').single['slot_ref'], 'custom:alpha');
      expect(_tableNames(restored), isNot(contains('stream_legacy_map')));
    } finally {
      restored.close();
    }
    expect(_corruptFiles(path), isEmpty);

    final upgraded = await SqliteLibraryRepository.open(data);
    expect(upgraded.schemaVersion, 4);
    await upgraded.close();
    final after = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(after.userVersion, 4);
      expect(_dumpLegacy(after), beforeRows);
      expect(after.select('SELECT * FROM stream_progress'), isEmpty);
      expect(after.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'], greaterThan(0));
    } finally {
      after.close();
    }
  });

  test('second connection same-row update after snapshot forces re-backup', () async {
    final data = newData('race-same-row');
    final path = createSchema('race-same-row', 3);
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    final episodeCountBefore =
        beforeDb.select('SELECT count(*) AS n FROM library_episodes').single['n'];
    beforeDb.close();

    final repo = await SqliteLibraryRepository.open(
      data,
      faults: const LibrarySchemaFaultPlan(
        raceBeforeLockSql:
            "UPDATE library_episodes SET position_ms=44444 WHERE series_id='s1' AND episode_key='ep1'",
      ),
    );
    expect(repo.schemaVersion, 4);
    final snapshotPath = repo.preUpgradeSnapshotPath;
    expect(snapshotPath, isNotNull);
    await repo.close();

    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(
        db.select("SELECT position_ms FROM library_episodes WHERE series_id='s1'").single['position_ms'],
        44444,
      );
      final afterRows = _dumpLegacy(db);
      expect(afterRows.length, beforeRows.length);
      expect(
        db.select("SELECT count(*) AS n FROM library_episodes").single['n'],
        episodeCountBefore,
      );
    } finally {
      db.close();
    }
    final snapshot = sqlite3.open(snapshotPath!, mode: OpenMode.readOnly);
    try {
      expect(snapshot.userVersion, 3);
      expect(
        snapshot.select("SELECT position_ms FROM library_episodes WHERE series_id='s1'").single['position_ms'],
        44444,
      );
    } finally {
      snapshot.close();
    }
    expect(_snapshotFiles(path), [snapshotPath]);
    expect(_corruptFiles(path), isEmpty);
  });

  test('blocker disappearing after precheck re-snapshots before upgrade', () async {
    final data = newData('race-blocker-gone');
    final path = createSchema('race-blocker-gone', 3);
    final seeded = sqlite3.open(path);
    try {
      final profile = const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-13T00:00:00Z',
        appVersion: '1.0.0',
      );
      seeded.execute(
        'INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) '
        'VALUES (1, ?, ?, ?, NULL)',
        ['op-race', profile.encodePrettyJson(), 'prepared'],
      );
    } finally {
      seeded.close();
    }

    final repo = await SqliteLibraryRepository.open(
      data,
      faults: const LibrarySchemaFaultPlan(
        raceBeforeLockSql: 'DELETE FROM profile_import_journal',
      ),
    );
    expect(repo.schemaVersion, 4);
    final snapshotPath = repo.preUpgradeSnapshotPath;
    expect(snapshotPath, isNotNull);
    await repo.close();

    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(db.select('SELECT * FROM profile_import_journal'), isEmpty);
      expect(_tableNames(db), contains('stream_progress'));
    } finally {
      db.close();
    }
    final snapshot = sqlite3.open(snapshotPath!, mode: OpenMode.readOnly);
    try {
      expect(snapshot.userVersion, 3);
      expect(snapshot.select('SELECT * FROM profile_import_journal'), isEmpty);
      expect(snapshot.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
    } finally {
      snapshot.close();
    }
    expect(_snapshotFiles(path), [snapshotPath]);
    expect(_corruptFiles(path), isEmpty);
  });

  test('v2 with unfinished import backs up before any schema DDL and stays deferred at v3', () async {
    final data = newData('v2-blocked');
    createSchema('v2-blocked', 2);
    final path = dbPathOf(data);
    final seeded = sqlite3.open(path);
    try {
      seeded.execute(
        "INSERT INTO profile_import_journal(singleton, operation_id, payload, phase) "
        "VALUES (1, 'op-v2', '{}', 'prepared')",
      );
    } finally {
      seeded.close();
    }
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    final beforeOfflineColumns = _columns(beforeDb, 'offline_danmaku_index');
    beforeDb.close();

    final repo = await SqliteLibraryRepository.open(data);
    expect(repo.schemaVersion, 3);
    expect(repo.deferredUpgradeReasons, contains(profileImportJournalReason));
    final snapshotPath = repo.preUpgradeSnapshotPath;
    expect(snapshotPath, isNotNull);
    await repo.close();
    addTearDown(repo.close);

    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 3);
      expect(_tableNames(db), isNot(contains('stream_progress')));
      expect(db.select('SELECT operation_id FROM profile_import_journal').single['operation_id'], 'op-v2');
      expect(
        _columns(db, 'offline_danmaku_index').length,
        greaterThan(beforeOfflineColumns.length),
      );
    } finally {
      db.close();
    }
    final snapshot = sqlite3.open(snapshotPath!, mode: OpenMode.readOnly);
    try {
      expect(snapshot.userVersion, 2);
      expect(_dumpLegacy(snapshot), beforeRows);
      expect(_columns(snapshot, 'offline_danmaku_index'), beforeOfflineColumns);
      expect(snapshot.select('SELECT count(*) AS n FROM profile_import_journal').single['n'], 1);
    } finally {
      snapshot.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });

  test('v2 blocker disappearing race keeps verified v2 snapshot and reaches v4', () async {
    final data = newData('race-v2-blocker-gone');
    createSchema('race-v2-blocker-gone', 2);
    final path = dbPathOf(data);
    final seeded = sqlite3.open(path);
    try {
      seeded.execute(
        "INSERT INTO profile_import_journal(singleton, operation_id, payload, phase) "
        "VALUES (1, 'op-v2-race', '{}', 'prepared')",
      );
    } finally {
      seeded.close();
    }

    final repo = await SqliteLibraryRepository.open(
      data,
      faults: const LibrarySchemaFaultPlan(
        raceBeforeLockSql: 'DELETE FROM profile_import_journal',
      ),
    );
    expect(repo.schemaVersion, 4);
    final snapshotPath = repo.preUpgradeSnapshotPath;
    expect(snapshotPath, isNotNull);
    await repo.close();

    final snapshot = sqlite3.open(snapshotPath!, mode: OpenMode.readOnly);
    try {
      expect(snapshot.userVersion, 2);
      expect(_columns(snapshot, 'profile_import_journal'),
          ['singleton', 'operation_id', 'payload', 'phase']);
      expect(_columns(snapshot, 'offline_danmaku_index').length, 6);
      expect(snapshot.select('SELECT * FROM profile_import_journal'), isEmpty);
      expect(
        snapshot.select('SELECT slot_ref FROM series_preferences').single['slot_ref'],
        'custom:alpha',
      );
    } finally {
      snapshot.close();
    }
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(_tableNames(db), contains('stream_progress'));
      expect(db.select('SELECT * FROM profile_import_journal'), isEmpty);
    } finally {
      db.close();
    }
    expect(_snapshotFiles(path), [snapshotPath]);
    expect(_corruptFiles(path), isEmpty);
  });

  test('blocker appearing before lock keeps v3 deferred and does not write v4', () async {
    final data = newData('race-blocker-appear');
    final path = createSchema('race-blocker-appear', 3);
    final beforeDb = sqlite3.open(path, mode: OpenMode.readOnly);
    final beforeRows = _dumpLegacy(beforeDb);
    beforeDb.close();

    final repo = await SqliteLibraryRepository.open(
      data,
      faults: const LibrarySchemaFaultPlan(
        raceBeforeLockSql:
            "INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) "
            "VALUES (1, 'op-race-in', '{}', 'prepared', NULL)",
      ),
    );
    expect(repo.schemaVersion, 3);
    expect(repo.deferredUpgradeReasons, contains(profileImportJournalReason));
    await repo.close();

    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 3);
      expect(_dumpLegacy(db), beforeRows);
      expect(
        db.select('SELECT operation_id FROM profile_import_journal').single['operation_id'],
        'op-race-in',
      );
      expect(_tableNames(db), isNot(contains('stream_progress')));
      expect(_tableNames(db), isNot(contains('stream_legacy_map')));
    } finally {
      db.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });

  test('stream_bindings allows both null segment endpoints and rejects one-sided or reversed ranges', () async {
    final data = newData('binding-segments');
    final repo = await SqliteLibraryRepository.open(data);
    await repo.close();
    final db = sqlite3.open(dbPathOf(data));
    try {
      void insert(String id, Object? start, Object? end) {
        db.execute(
          'INSERT INTO stream_bindings(binding_id, resource_id, resource_revision, work_id, chapter_key, '
          'part_key, segment_start_ms, segment_end_ms, binding_revision, evidence_kind, evidence_ref, '
          'evidence_json, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
          [
            id, 'res', 'rev1', 's1', 'ep1', id, start, end, 1, 'probe', 'ev',
            '{}', '2026-12-14T00:00:00Z', '2026-12-14T00:00:00Z',
          ],
        );
      }

      insert('b-none', null, null);
      insert('b-point-range', 100, 100);
      insert('b-range', 100, 500);
      for (final (id, start, end) in const <(String, Object?, Object?)>[
        ('b-start-null', null, 100),
        ('b-end-null', 0, null),
        ('b-reversed', 200, 100),
        ('b-negative', -1, 100),
      ]) {
        Object? error;
        try {
          insert(id, start, end);
        } catch (e) {
          error = e;
        }
        expect(error, isNotNull, reason: id);
      }
      final rows = db.select(
        'SELECT binding_id, segment_start_ms, segment_end_ms FROM stream_bindings ORDER BY binding_id',
      );
      expect(rows.map((r) => r['binding_id']).toList(), ['b-none', 'b-point-range', 'b-range']);
      expect(rows.first['segment_start_ms'], isNull);
      expect(rows.first['segment_end_ms'], isNull);
    } finally {
      db.close();
    }
  });

  test('DesktopLibrary legacy import recovery failure keeps v3 database intact without quarantine', () async {
    final data = newData('desktop-recovery-fail');
    final path = createSchema('desktop-recovery-fail', 3);
    final seeded = sqlite3.open(path);
    try {
      final profile = const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-13T00:00:00Z',
        appVersion: '1.0.0',
      );
      seeded.execute(
        'INSERT INTO profile_import_journal(singleton, operation_id, payload, phase, rollback_snapshot) '
        'VALUES (1, ?, ?, ?, NULL)',
        ['op-broken-desktop', profile.encodePrettyJson(), 'applying'],
      );
    } finally {
      seeded.close();
    }
    final timing = StartupTimingRecorder()..startMain();
    timing.markAppFirstFrame();
    final library = DesktopLibrary(
      data,
      recorder: timing,
      endOfFrame: () async {},
    );
    await library.ready();
    expect(timing.snapshot().libraryFailure, startsWith('recoverImport.'));
    expect(library.repository, isNull);
    expect(library.backup, isNull);
    expect(library.takeTemporaryStorageWarning(), isTrue);
    await library.close();

    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 3);
      expect(db.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(db.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
      expect(db.select('SELECT count(*) AS n FROM series_preferences').single['n'], 1);
      expect(
        db.select('SELECT operation_id FROM profile_import_journal').single['operation_id'],
        'op-broken-desktop',
      );
      expect(_tableNames(db), isNot(contains('stream_progress')));
    } finally {
      db.close();
    }
    expect(_corruptFiles(path), isEmpty);
    expect(_snapshotFiles(path), isEmpty);
  });

  test('DesktopLibrary cleans legacy journal file before upgrading to v4', () async {
    final data = newData('desktop-legacy-file');
    final path = createSchema('desktop-legacy-file', 3, seed: false);
    final seedDb = sqlite3.open(path);
    try {
      seedDb.execute(
        'INSERT INTO library_series(canonical_id, display_title, original_title, cover_uri, '
        'external_ids, created_at, updated_at) VALUES (?,?,?,?,?,?,?)',
        ['s1', 'Orbit', null, null, '{}', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z'],
      );
      seedDb.execute(
        'INSERT INTO library_episodes(series_id, episode_key, title, episode_number, position_ms, '
        'duration_ms, completed, updated_at) VALUES (?,?,?,?,?,?,?,?)',
        ['s1', 'ep1', 'Episode 1', 1, 30000, 120000, 0, '2026-12-02T00:00:00Z'],
      );
    } finally {
      seedDb.close();
    }
    final journal = File(p.join(p.dirname(path), '.profile-import.json'));
    journal.writeAsStringSync('{}');
    final timing = StartupTimingRecorder()..startMain();
    timing.markAppFirstFrame();
    final library = DesktopLibrary(
      data,
      recorder: timing,
      endOfFrame: () async {},
    );
    try {
      await library.ready();
      expect(timing.snapshot().libraryFailure, isNull);
      expect(library.repository, isNotNull);
      expect(library.repository!.schemaVersion, 4);
      expect(journal.existsSync(), isFalse);
    } finally {
      await library.close();
    }
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(db.userVersion, 4);
      expect(db.select('SELECT count(*) AS n FROM library_episodes').single['n'], 1);
      expect(_tableNames(db), contains('stream_progress'));
    } finally {
      db.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });
}

List<String> _tableNames(Database db) => db
    .select("SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name")
    .map((r) => r['name'] as String)
    .toList();

List<String> _columns(Database db, String table) =>
    db.select('PRAGMA table_info($table)').map((r) => r['name'] as String).toList();

List<Map<String, Object?>> _corruptFiles(String path) => Directory(p.dirname(path))
    .listSync()
    .whereType<File>()
    .where((f) => p.basename(f.path).contains('.corrupt.'))
    .map((f) => {'name': p.basename(f.path)})
    .toList();

List<String> _snapshotFiles(String path) => Directory(p.dirname(path))
    .listSync()
    .whereType<File>()
    .map((f) => f.path)
    .where((f) => p.basename(f).contains('.pre-v4-'))
    .toList()
  ..sort();

Map<String, List<Map<String, Object?>>> _dumpLegacy(Database db) {
  final tables = _tableNames(db).where(_legacyTables.contains).toList()..sort();
  return {
    for (final table in tables)
      table: db
          .select('SELECT * FROM "$table" ORDER BY rowid')
          .map((r) => Map<String, Object?>.of(r))
          .toList(),
  };
}

Map<String, int> _progressKeyCounts(Database db) => {
  for (final table in ['library_episodes', 'watch_history', 'pending_watch'])
    table: db.select('SELECT count(*) AS n FROM $table').single['n'] as int,
};

void _applySchemaVersion(Database db, int version) {
  db.execute(_v1Schema);
  if (version >= 2) db.execute(_upgradeV2);
  if (version >= 3) db.execute(_upgradeV3);
}

void _seedLegacy(Database db) {
  db.execute('''
    CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT;
    INSERT INTO legacy_migration VALUES (1);
  ''');
  db.execute(
    'INSERT INTO library_series(canonical_id, display_title, original_title, cover_uri, external_ids, created_at, updated_at) '
    'VALUES (?,?,?,?,?,?,?)',
    ['s1', 'Orbit', 'Orbit Original', 'https://example.invalid/cover.jpg', '{"bangumi":"42"}',
      '2026-12-01T00:00:00Z', '2026-12-02T00:00:00Z'],
  );
  db.execute(
    'INSERT INTO library_episodes(series_id, episode_key, title, episode_number, position_ms, duration_ms, completed, updated_at) '
    'VALUES (?,?,?,?,?,?,?,?)',
    ['s1', 'ep1', 'Episode 1', 1, 30000, 120000, 0, '2026-12-02T00:00:00Z'],
  );
  db.execute(
    'INSERT INTO media_source_endpoints(endpoint_id, kind, display_name, base_uri, read_only, supports_search, supports_browse, credential_ref) '
    'VALUES (?,?,?,?,?,?,?,?)',
    ['local', 'localFile', 'Local', 'file:///media', 1, 0, 1, null],
  );
  db.execute(
    'INSERT INTO source_items(endpoint_id, provider_item_id, kind, locator, series_id, episode_key) '
    'VALUES (?,?,?,?,?,?)',
    ['local', 'item-1', 'localFile', '/media/orbit-01.mkv', 's1', 'ep1'],
  );
  db.execute(
    'INSERT INTO identity_evidence(evidence_id, endpoint_id, provider_item_id, origin, observed_at, episode, directory_hint, season_number, is_special) '
    'VALUES (?,?,?,?,?,?,?,?,?)',
    ['ev-1', 'local', 'item-1', 'scan', '2026-12-02T00:00:00Z', '{"episodeKey":"ep1"}', 'Orbit', 1, 0],
  );
  db.execute(
    'INSERT INTO identity_overrides(override_id, sequence, kind, from_id, to_id, created_at, endpoint_id, provider_item_id, reverted_at) '
    'VALUES (?,?,?,?,?,?,?,?,?)',
    ['ov-1', 1, 'merge', 's0', 's1', '2026-12-02T00:00:00Z', null, null, null],
  );
  db.execute(
    'INSERT INTO watch_history(record_id, endpoint_id, provider_item_id, series_id, opened_us, history) '
    'VALUES (?,?,?,?,?,?)',
    [
      'w1',
      'local',
      'item-1',
      's1',
      DateTime.utc(2026, 12, 10, 12).microsecondsSinceEpoch,
      jsonEncode({
        'displayTitle': 'Episode 1',
        'episodeKey': 'ep1',
        'lastPositionMs': 30000,
        'durationMs': 120000,
        'lastOpenedAt': '2026-12-10T12:00:00.000Z',
      }),
    ],
  );
  db.execute(
    'INSERT INTO watch_history(record_id, endpoint_id, provider_item_id, series_id, opened_us, history) '
    'VALUES (?,?,?,?,?,?)',
    [
      'w-unmatched',
      null,
      null,
      null,
      DateTime.utc(2026, 12, 11).microsecondsSinceEpoch,
      jsonEncode({
        'displayTitle': 'Unknown',
        'lastPositionMs': 321,
        'durationMs': 0,
        'lastOpenedAt': '2026-12-11T00:00:00.000Z',
      }),
    ],
  );
  db.execute(
    'INSERT INTO pending_watch(record_id, series_id, history, status, endpoint_id, provider_item_id) '
    'VALUES (?,?,?,?,?,?)',
    [
      'p-unmatched',
      null,
      jsonEncode({
        'displayTitle': 'Mystery',
        'lastPositionMs': 777,
        'durationMs': 0,
        'lastOpenedAt': '2026-12-10T12:00:00.000Z',
      }),
      'pending',
      null,
      null,
    ],
  );
  db.execute(
    'INSERT INTO pending_watch(record_id, series_id, history, status, endpoint_id, provider_item_id) '
    'VALUES (?,?,?,?,?,?)',
    [
      'p-matched',
      's1',
      jsonEncode({
        'displayTitle': 'Episode 1',
        'episodeKey': 'ep1',
        'lastPositionMs': 45000,
        'durationMs': 120000,
        'lastOpenedAt': '2026-12-10T12:00:00.000Z',
      }),
      'pending',
      'local',
      'item-1',
    ],
  );
  db.execute(
    'INSERT INTO danmaku_episode_bindings(media_id, episode_key, payload) VALUES (?,?,?)',
    ['s1', 'ep1', '{"episodeId":401}'],
  );
  db.execute(
    'INSERT INTO danmaku_series_bindings(series_key, payload) VALUES (?,?)',
    ['s1', '{"bangumiId":301}'],
  );
  db.execute('INSERT INTO display_overrides(scope, title) VALUES (?,?)', ['ep1', 'Pilot']);
  db.execute(
    'INSERT INTO manual_bangumi_bindings(scope, payload) VALUES (?,?)',
    ['s1', '{"bangumiSubjectId":301}'],
  );
  db.execute(
    'INSERT INTO series_preferences(series_id, slot_ref, payload) VALUES (?,?,?)',
    ['s1', 'custom:alpha', '{"audioLanguage":"ja"}'],
  );
  db.execute(
    'INSERT INTO offline_danmaku_index(media_id, episode_key, source_id, sha256, byte_count, archived_at) '
    'VALUES (?,?,?,?,?,?)',
    ['s1', 'ep1', 'danmu_api', 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa', 128, '2026-12-01T00:00:00.000Z'],
  );
}

const _v1Schema = r'''
CREATE TABLE library_series(
  canonical_id TEXT PRIMARY KEY, display_title TEXT NOT NULL,
  original_title TEXT, cover_uri TEXT, external_ids TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
) STRICT;
CREATE TABLE library_episodes(
  series_id TEXT REFERENCES library_series(canonical_id), episode_key TEXT,
  title TEXT NOT NULL, episode_number INTEGER, position_ms INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL, completed INTEGER NOT NULL, updated_at TEXT NOT NULL,
  PRIMARY KEY(series_id, episode_key)
) STRICT;
CREATE TABLE media_source_endpoints(
  endpoint_id TEXT PRIMARY KEY, kind TEXT NOT NULL, display_name TEXT NOT NULL,
  base_uri TEXT NOT NULL, read_only INTEGER NOT NULL, supports_search INTEGER NOT NULL,
  supports_browse INTEGER NOT NULL, credential_ref TEXT
) STRICT;
CREATE TABLE source_items(
  endpoint_id TEXT REFERENCES media_source_endpoints(endpoint_id) ON DELETE CASCADE,
  provider_item_id TEXT, kind TEXT NOT NULL, locator TEXT, series_id TEXT, episode_key TEXT,
  PRIMARY KEY(endpoint_id, provider_item_id)
) STRICT;
CREATE INDEX source_series ON source_items(series_id, episode_key);
CREATE TABLE identity_evidence(
  evidence_id TEXT PRIMARY KEY, endpoint_id TEXT NOT NULL, provider_item_id TEXT NOT NULL,
  origin TEXT NOT NULL, observed_at TEXT NOT NULL, episode TEXT NOT NULL,
  directory_hint TEXT, season_number INTEGER, is_special INTEGER NOT NULL
) STRICT;
CREATE INDEX evidence_source ON identity_evidence(endpoint_id, provider_item_id);
CREATE TABLE identity_overrides(
  override_id TEXT PRIMARY KEY, sequence INTEGER NOT NULL UNIQUE, kind TEXT NOT NULL,
  from_id TEXT NOT NULL, to_id TEXT NOT NULL, created_at TEXT NOT NULL,
  endpoint_id TEXT, provider_item_id TEXT, reverted_at TEXT
) STRICT;
CREATE TABLE watch_history(
  record_id TEXT PRIMARY KEY, endpoint_id TEXT, provider_item_id TEXT,
  series_id TEXT, opened_us INTEGER NOT NULL, history TEXT NOT NULL
) STRICT;
CREATE INDEX recent_history ON watch_history(opened_us DESC);
CREATE TABLE pending_watch(
  record_id TEXT PRIMARY KEY, series_id TEXT, history TEXT NOT NULL,
  status TEXT NOT NULL, endpoint_id TEXT, provider_item_id TEXT
) STRICT;
CREATE INDEX pending_status ON pending_watch(status);
CREATE TABLE danmaku_episode_bindings(
  media_id TEXT, episode_key TEXT, payload TEXT NOT NULL,
  PRIMARY KEY(media_id, episode_key)
) STRICT;
CREATE TABLE danmaku_series_bindings(series_key TEXT PRIMARY KEY, payload TEXT NOT NULL) STRICT;
CREATE TABLE display_overrides(scope TEXT PRIMARY KEY, title TEXT NOT NULL) STRICT;
CREATE TABLE manual_bangumi_bindings(scope TEXT PRIMARY KEY, payload TEXT NOT NULL) STRICT;
CREATE TABLE series_preferences(series_id TEXT PRIMARY KEY, slot_ref TEXT, payload TEXT NOT NULL) STRICT;
CREATE TABLE offline_danmaku_index(
  media_id TEXT, episode_key TEXT, source_id TEXT, sha256 TEXT NOT NULL,
  byte_count INTEGER NOT NULL CHECK(byte_count >= 0), archived_at TEXT NOT NULL,
  PRIMARY KEY(media_id, episode_key, source_id)
) STRICT;
CREATE INDEX offline_hash ON offline_danmaku_index(sha256);
CREATE TABLE profile_import_journal(
  singleton INTEGER PRIMARY KEY CHECK(singleton = 1), operation_id TEXT NOT NULL,
  payload TEXT NOT NULL CHECK(json_valid(payload)),
  phase TEXT NOT NULL CHECK(phase IN ('prepared','applied'))
) STRICT;
PRAGMA user_version = 1;
''';

const _upgradeV2 = r'''
ALTER TABLE media_source_endpoints ADD COLUMN protocol TEXT;
ALTER TABLE media_source_endpoints ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1;
ALTER TABLE media_source_endpoints ADD COLUMN last_scanned_at TEXT;
UPDATE media_source_endpoints SET protocol = CASE
  WHEN kind='localFile' AND base_uri LIKE 'file:%' THEN 'localDirectory'
  WHEN kind='privateCloud' AND lower(substr(base_uri,1,instr(base_uri,':')-1))
    IN ('dav','davs','webdav','webdavs') THEN 'webdav' END;
ALTER TABLE library_episodes ADD COLUMN season_number INTEGER;
ALTER TABLE library_episodes ADD COLUMN watched_ms INTEGER;
ALTER TABLE library_episodes ADD COLUMN last_watched_at TEXT;
ALTER TABLE library_episodes ADD COLUMN revision INTEGER NOT NULL DEFAULT 0;
ALTER TABLE source_items ADD COLUMN last_seen_scan_id TEXT;

CREATE TABLE source_item_facts(
  endpoint_id TEXT, provider_item_id TEXT, availability TEXT NOT NULL,
  container TEXT, video_width INTEGER, video_height INTEGER, bitrate_bps INTEGER,
  resolution_hint TEXT, file_size_bytes INTEGER, modified_at TEXT, etag TEXT,
  direct_play INTEGER, season_number INTEGER, episode_number INTEGER,
  subtitles TEXT NOT NULL DEFAULT '[]' CHECK(json_valid(subtitles)),
  PRIMARY KEY(endpoint_id, provider_item_id),
  FOREIGN KEY(endpoint_id, provider_item_id)
    REFERENCES source_items(endpoint_id, provider_item_id) ON DELETE CASCADE
) STRICT;
CREATE TABLE pending_playback_reports(
  report_key TEXT PRIMARY KEY, endpoint_id TEXT NOT NULL, provider_item_id TEXT NOT NULL,
  series_id TEXT NOT NULL, episode_key TEXT NOT NULL, event TEXT NOT NULL,
  position_ms INTEGER NOT NULL, duration_ms INTEGER NOT NULL,
  played INTEGER NOT NULL, paused INTEGER NOT NULL,
  revision INTEGER NOT NULL CHECK(revision > 0),
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
) STRICT;
CREATE INDEX report_endpoint ON pending_playback_reports(endpoint_id, created_at, report_key);
CREATE INDEX series_title ON library_series(display_title COLLATE NOCASE, canonical_id);
CREATE INDEX series_added ON library_series(created_at DESC, canonical_id);
CREATE INDEX episode_scope ON library_episodes(episode_key, series_id);
CREATE INDEX episode_recency ON library_episodes(series_id, last_watched_at DESC);
CREATE INDEX endpoint_protocol ON media_source_endpoints(protocol, endpoint_id);
CREATE INDEX source_endpoint_series ON source_items(endpoint_id, series_id, episode_key);
CREATE INDEX source_episode ON source_items(episode_key, series_id);
CREATE INDEX active_merge ON identity_overrides(from_id, sequence DESC)
  WHERE reverted_at IS NULL AND kind='merge';
CREATE INDEX active_split ON identity_overrides(endpoint_id, provider_item_id, sequence DESC)
  WHERE reverted_at IS NULL AND kind='split';
PRAGMA user_version = 2;
''';

const _upgradeV3 = r'''
ALTER TABLE offline_danmaku_index ADD COLUMN body_version INTEGER NOT NULL DEFAULT 1 CHECK(body_version >= 1);
ALTER TABLE offline_danmaku_index ADD COLUMN encoding TEXT NOT NULL DEFAULT 'raw' CHECK(encoding IN ('raw','gzip'));
ALTER TABLE offline_danmaku_index ADD COLUMN last_accessed_at TEXT;
ALTER TABLE offline_danmaku_index ADD COLUMN validated_at TEXT;
ALTER TABLE offline_danmaku_index ADD COLUMN comment_count INTEGER NOT NULL DEFAULT 0 CHECK(comment_count >= 0);
ALTER TABLE offline_danmaku_index ADD COLUMN provider_key TEXT NOT NULL DEFAULT '';
ALTER TABLE offline_danmaku_index ADD COLUMN binding_fingerprint TEXT NOT NULL DEFAULT '';
CREATE INDEX offline_lru ON offline_danmaku_index(last_accessed_at, archived_at);

CREATE TABLE profile_import_journal_v3(
  singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
  operation_id TEXT NOT NULL,
  payload TEXT NOT NULL CHECK(json_valid(payload)),
  phase TEXT NOT NULL CHECK(phase IN ('prepared','applying','applied','committed','rollingBack')),
  rollback_snapshot TEXT
) STRICT;
INSERT INTO profile_import_journal_v3(singleton, operation_id, payload, phase, rollback_snapshot)
  SELECT singleton, operation_id, payload, phase, NULL FROM profile_import_journal;
DROP TABLE profile_import_journal;
ALTER TABLE profile_import_journal_v3 RENAME TO profile_import_journal;

PRAGMA user_version = 3;
''';
