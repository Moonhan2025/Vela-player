import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const int currentLibrarySchemaVersion = 5;
const int preStreamLibrarySchemaVersion = 3;

const String profileImportJournalReason = 'profile_import_journal';
const String legacyProfileJournalReason = 'legacy_profile_journal';
const String legacyLibraryMigrationReason = 'legacy_library_migration';

final class UnsupportedLibrarySchema implements Exception {
  const UnsupportedLibrarySchema(this.version);
  final int version;
}

final class LibraryCheckFailed implements Exception {
  const LibraryCheckFailed();
}

final class LibraryMigrationDeferred implements Exception {
  const LibraryMigrationDeferred(this.reasons, {this.version = preStreamLibrarySchemaVersion});
  final List<String> reasons;
  final int version;

  @override
  String toString() => 'LibraryMigrationDeferred($version, ${reasons.join(',')})';
}

final class LibraryMigrationFault implements Exception {
  const LibraryMigrationFault(this.stage, {this.resultCode = 1});
  final String stage;
  final int resultCode;

  @override
  String toString() => 'LibraryMigrationFault($stage, $resultCode)';
}

final class LibrarySnapshotFailure implements Exception {
  const LibrarySnapshotFailure(this.stage, {this.resultCode = 1});
  final String stage;
  final int resultCode;

  @override
  String toString() => 'LibrarySnapshotFailure($stage, $resultCode)';
}

final class LibraryMigrationRace implements Exception {
  const LibraryMigrationRace(this.stage);
  final String stage;

  @override
  String toString() => 'LibraryMigrationRace($stage)';
}

final class LibrarySchemaStatus {
  const LibrarySchemaStatus({
    required this.version,
    this.deferredReasons = const <String>[],
    this.snapshotPath,
  });

  final int version;
  final List<String> deferredReasons;
  final String? snapshotPath;

  bool get isCurrent =>
      version == currentLibrarySchemaVersion && deferredReasons.isEmpty;
}

enum LibrarySchemaFault {
  firstLaunchInterrupted,
  upgradeInterrupted,
  upgradeAfterMapInterrupted,
  upgradeDiskFull,
}

enum LibraryBackupFault { afterTempWrite, beforeVerify, beforeRename }

final class LibrarySchemaFaultPlan {
  const LibrarySchemaFaultPlan({
    this.schema,
    this.backup,
    this.resultCode = 1,
    this.raceBeforeLockSql,
  });
  final LibrarySchemaFault? schema;
  final LibraryBackupFault? backup;
  final int resultCode;
  final String? raceBeforeLockSql;
}

void verifyLibrary(Database db) {
  final version = db.select('PRAGMA user_version').single.values.single as int;
  if (version < 0 || version > currentLibrarySchemaVersion) {
    throw UnsupportedLibrarySchema(version);
  }
  final check = db.select('PRAGMA quick_check(1)');
  if (check.length != 1 || check.single.values.single != 'ok') {
    throw const LibraryCheckFailed();
  }
}

LibrarySchemaStatus initializeLibrarySchema(
  Database db, {
  LibrarySchemaFaultPlan? faults,
}) {
  db.execute('PRAGMA foreign_keys = ON');
  if (db.select('PRAGMA journal_mode = WAL').single.values.single != 'wal' ||
      db.select('PRAGMA foreign_keys').single.values.single != 1) {
    throw StateError('WAL and foreign keys required');
  }
  db.execute('PRAGMA synchronous = NORMAL');

  final path = _mainDatabasePath(db);
  for (var attempt = 0; ; attempt++) {
    final initialVersion = _userVersion(db);
    if (initialVersion < 0 || initialVersion > currentLibrarySchemaVersion) {
      throw UnsupportedLibrarySchema(initialVersion);
    }
    if (initialVersion == currentLibrarySchemaVersion) {
      db.execute('BEGIN IMMEDIATE');
      try {
        if (_userVersion(db) != currentLibrarySchemaVersion) {
          db.execute('ROLLBACK');
          if (attempt >= _maxMigrationAttempts) {
            throw const LibraryMigrationRace('version_changed');
          }
          continue;
        }
        db.execute('UPDATE watch_history SET opened_us=opened_us WHERE 0');
        db.execute('COMMIT');
        return const LibrarySchemaStatus(version: currentLibrarySchemaVersion);
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    }
    if (initialVersion == 0) {
      _runSecondConnectionSqlOnce(path, faults, attempt);
      db.execute('BEGIN IMMEDIATE');
      try {
        if (_userVersion(db) != 0) {
          db.execute('ROLLBACK');
          if (attempt >= _maxMigrationAttempts) {
            throw const LibraryMigrationRace('version_changed');
          }
          continue;
        }
        db.execute(_schema);
        db.execute(_upgradeToV2);
        db.execute(_upgradeToV3);
        final blockers = _recoveryBlockers(db, path, 3);
        if (blockers.isNotEmpty) {
          db.execute('COMMIT');
          return LibrarySchemaStatus(
            version: 3,
            deferredReasons: List.unmodifiable(blockers),
          );
        }
        _upgrade(db, faults, freshDatabase: true);
        db.execute('COMMIT');
        return const LibrarySchemaStatus(version: currentLibrarySchemaVersion);
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    }

    final preliminaryBlockers = _recoveryBlockers(db, path, initialVersion);
    final dataVersionBefore = _dataVersion(db);
    final needsSnapshot = initialVersion < 3 || preliminaryBlockers.isEmpty;
    String? snapshotPath;
    if (needsSnapshot) {
      snapshotPath = _createPreMigrationSnapshot(db, path, initialVersion, faults);
    }
    _runSecondConnectionSqlOnce(path, faults, attempt);
    try {
      db.execute('BEGIN IMMEDIATE');
    } on SqliteException catch (error) {
      if (db.autocommit && _isBusyResultCode(error.resultCode)) {
        _deleteSnapshotFile(snapshotPath);
      }
      rethrow;
    }
    try {
      final version = _userVersion(db);
      final dataVersion = _dataVersion(db);
      final blockers = _recoveryBlockers(db, path, version);
      final versionChanged = version != initialVersion;
      final snapshotStale = needsSnapshot && dataVersion != dataVersionBefore;
      final blockersVanished = snapshotPath == null && blockers.isEmpty;
      if (versionChanged || snapshotStale || blockersVanished) {
        db.execute('ROLLBACK');
        _deleteSnapshotFile(snapshotPath);
        if (attempt >= _maxMigrationAttempts) {
          throw const LibraryMigrationRace('concurrent_upgrade_state_changed');
        }
        continue;
      }

      var current = version;
      if (current == 1) {
        db.execute(_upgradeToV2);
        current = 2;
      }
      if (current == 2) {
        db.execute(_upgradeToV3);
        current = 3;
      }
      final blockersNow = _recoveryBlockers(db, path, current);
      if (blockersNow.isNotEmpty) {
        db.execute('COMMIT');
        return LibrarySchemaStatus(
          version: current,
          deferredReasons: List.unmodifiable(blockersNow),
          snapshotPath: snapshotPath,
        );
      }
      if (snapshotPath == null) {
        db.execute('ROLLBACK');
        if (attempt >= _maxMigrationAttempts) {
          throw const LibraryMigrationRace('missing_verified_snapshot');
        }
        continue;
      }
      _upgrade(db, faults, freshDatabase: false);
      db.execute('COMMIT');
      return LibrarySchemaStatus(
        version: currentLibrarySchemaVersion,
        snapshotPath: snapshotPath,
      );
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
  }
}

const int _maxMigrationAttempts = 3;

void _deleteSnapshotFile(String? path) {
  if (path == null) return;
  try {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  } catch (_) {}
}

bool _isBusyResultCode(int resultCode) {
  final primary = resultCode & 0xff;
  return primary == 5 || primary == 6;
}

int _userVersion(Database db) =>
    db.select('PRAGMA user_version').single.values.single as int;

int _dataVersion(Database db) =>
    db.select('PRAGMA data_version').single.values.single as int;

void _runSecondConnectionSqlOnce(
  String dbPath,
  LibrarySchemaFaultPlan? faults,
  int attempt,
) {
  if (attempt != 0) return;
  final sql = faults?.raceBeforeLockSql;
  if (dbPath.isEmpty || sql == null || sql.trim().isEmpty) return;
  final other = sqlite3.open(dbPath);
  try {
    other.execute('PRAGMA busy_timeout = 5000');
    other.execute(sql);
  } finally {
    other.close();
  }
}

String _mainDatabasePath(Database db) {
  for (final row in db.select('PRAGMA database_list')) {
    if (row['name'] == 'main') return (row['file'] as String?) ?? '';
  }
  return '';
}

List<String> _recoveryBlockers(Database db, String dbPath, int version) {
  final blockers = <String>[];
  if (version >= 1) {
    final hasJournalTable = db.select(
      "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='profile_import_journal'",
    ).isNotEmpty;
    if (hasJournalTable &&
        db.select('SELECT 1 FROM profile_import_journal LIMIT 1').isNotEmpty) {
      blockers.add(profileImportJournalReason);
    }
  }
  if (dbPath.isEmpty) return blockers;
  final libraryDir = p.dirname(dbPath);
  if (File(p.join(libraryDir, '.profile-import.json')).existsSync()) {
    blockers.add(legacyProfileJournalReason);
  }
  final hasLegacyMarker = db.select(
    "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='legacy_migration'",
  ).isNotEmpty;
  final dataRoot = p.dirname(libraryDir);
  final hasLegacyFiles =
      File(p.join(dataRoot, 'vela_state.json')).existsSync() ||
      File(p.join(dataRoot, 'vela_danmaku_bindings.json')).existsSync();
  if (!hasLegacyMarker && hasLegacyFiles) {
    blockers.add(legacyLibraryMigrationReason);
  }
  return blockers;
}

String? _createPreMigrationSnapshot(
  Database db,
  String dbPath,
  int sourceVersion,
  LibrarySchemaFaultPlan? faults,
) {
  if (dbPath.isEmpty) return null;
  final directory = p.dirname(dbPath);
  final base = p.basename(dbPath);
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final name = '$base.pre-v${sourceVersion < 4 ? 4 : 5}-$stamp';
  final tempPath = p.join(directory, '.$name.tmp');
  final finalPath = p.join(directory, '$name.snapshot');
  try {
    Directory(directory).createSync(recursive: true);
    final escaped = tempPath.replaceAll("'", "''");
    db.execute("VACUUM INTO '$escaped'");
    if (faults?.backup == LibraryBackupFault.afterTempWrite) {
      throw LibrarySnapshotFailure(
        'after_temp_write',
        resultCode: faults!.resultCode,
      );
    }
    _normalizeSnapshotJournal(tempPath);
    if (faults?.backup == LibraryBackupFault.beforeVerify) {
      throw LibrarySnapshotFailure('before_verify', resultCode: faults!.resultCode);
    }
    _verifySnapshot(tempPath, sourceVersion, db);
    if (faults?.backup == LibraryBackupFault.beforeRename) {
      throw LibrarySnapshotFailure('before_rename', resultCode: faults!.resultCode);
    }
    File(tempPath).renameSync(finalPath);
    return finalPath;
  } catch (error) {
    for (final suffix in const ['', '-wal', '-shm', '-journal']) {
      try {
        final file = File('$tempPath$suffix');
        if (file.existsSync()) file.deleteSync();
      } catch (_) {}
    }
    if (error is SqliteException) {
      if (error.resultCode == 3 || error.resultCode == 8) rethrow;
      throw LibrarySnapshotFailure(
        'snapshot_sqlite',
        resultCode: error.resultCode,
      );
    }
    rethrow;
  }
}

void _normalizeSnapshotJournal(String path) {
  final db = sqlite3.open(path);
  try {
    final mode = db.select('PRAGMA journal_mode').single.values.single as String;
    if (mode != 'delete') {
      db.execute('PRAGMA journal_mode = DELETE');
    }
  } finally {
    db.close();
  }
  for (final suffix in const ['-wal', '-shm']) {
    final file = File('$path$suffix');
    if (file.existsSync()) file.deleteSync();
  }
}

void _verifySnapshot(String snapshotPath, int expectedVersion, Database source) {
  final snapshot = sqlite3.open(snapshotPath, mode: OpenMode.readOnly);
  try {
    final check = snapshot.select('PRAGMA quick_check(1)');
    if (check.length != 1 || check.single.values.single != 'ok') {
      throw const LibrarySnapshotFailure('verify_quick_check');
    }
    final version = snapshot.select('PRAGMA user_version').single.values.single as int;
    if (version != expectedVersion) {
      throw const LibrarySnapshotFailure('verify_version');
    }
    final sourceTables = _userTables(source);
    final snapshotTables = _userTables(snapshot);
    if (sourceTables.length != snapshotTables.length) {
      throw const LibrarySnapshotFailure('verify_schema');
    }
    for (var i = 0; i < sourceTables.length; i++) {
      if (sourceTables[i] != snapshotTables[i]) {
        throw const LibrarySnapshotFailure('verify_schema');
      }
      final table = sourceTables[i];
      final quoted = table.replaceAll('"', '""');
      final sourceCount = source
          .select('SELECT count(*) AS n FROM "$quoted"')
          .single['n'] as int;
      final snapshotCount = snapshot
          .select('SELECT count(*) AS n FROM "$quoted"')
          .single['n'] as int;
      if (sourceCount != snapshotCount) {
        throw const LibrarySnapshotFailure('verify_rows');
      }
      snapshot.select('SELECT * FROM "$quoted" LIMIT 1');
    }
  } on SqliteException catch (error) {
    throw LibrarySnapshotFailure('verify_sqlite', resultCode: error.resultCode);
  } finally {
    snapshot.close();
  }
}

List<String> _userTables(Database db) => db
    .select(
      "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    )
    .map((row) => row['name'] as String)
    .toList();

void _upgrade(
  Database db,
  LibrarySchemaFaultPlan? faults, {
  required bool freshDatabase,
}) {
  final installStream = _userVersion(db) < 4;
  if (installStream) db.execute(_upgradeToV4);
  db.execute('''
    CREATE INDEX idx_library_episodes_resume ON library_episodes(
      last_watched_at DESC, series_id, episode_key
    ) WHERE completed = 0 AND position_ms > 0 AND last_watched_at IS NOT NULL;
    CREATE INDEX idx_library_episodes_updated_cursor
      ON library_episodes(updated_at, series_id, episode_key);
  ''');
  if (faults?.schema == LibrarySchemaFault.upgradeInterrupted) {
    throw LibraryMigrationFault('upgrade_after_ddl', resultCode: faults!.resultCode);
  }
  if (installStream) _insertLegacyMap(db, DateTime.now().toUtc().toIso8601String());
  if (faults?.schema == LibrarySchemaFault.upgradeAfterMapInterrupted) {
    throw LibraryMigrationFault('upgrade_after_map', resultCode: faults!.resultCode);
  }
  if (faults?.schema == LibrarySchemaFault.firstLaunchInterrupted &&
      freshDatabase) {
    throw LibraryMigrationFault('first_launch_after_ddl', resultCode: faults!.resultCode);
  }
  if (faults?.schema == LibrarySchemaFault.upgradeDiskFull) {
    throw const LibraryMigrationFault('upgrade_disk_full', resultCode: 13);
  }
  db.execute('PRAGMA user_version = $currentLibrarySchemaVersion');
}

void _insertLegacyMap(Database db, String mappedAt) {
  db.execute(_legacyMapSql, [mappedAt, mappedAt, mappedAt]);
}

const _legacyMapSql = r'''
INSERT INTO stream_legacy_map(
  source_table, source_key, work_id, chapter_key,
  destination_kind, destination_table, destination_key,
  evidence_status, reason, mapped_at
)
SELECT
  'library_episodes',
  json_array(e.series_id, coalesce(e.episode_key, '')),
  e.series_id,
  e.episode_key,
  CASE
    WHEN e.series_id IS NULL OR e.series_id = '' OR
         e.episode_key IS NULL OR e.episode_key = ''
    THEN 'unmatched'
    ELSE 'legacy_preserved'
  END,
  'library_episodes',
  json_array(e.series_id, coalesce(e.episode_key, '')),
  'missing',
  CASE
    WHEN e.series_id IS NULL OR e.series_id = '' OR
         e.episode_key IS NULL OR e.episode_key = ''
    THEN 'missing_identity'
    ELSE 'missing_asset_evidence'
  END,
  ?
FROM library_episodes e
UNION ALL
SELECT
  'watch_history',
  json_array(w.record_id),
  w.series_id,
  CAST(CASE WHEN json_valid(w.history)
    THEN json_extract(w.history, '$.episodeKey') END AS TEXT),
  CASE
    WHEN w.series_id IS NULL OR w.series_id = '' OR
         coalesce(CAST(CASE WHEN json_valid(w.history)
           THEN json_extract(w.history, '$.episodeKey') END AS TEXT), '') = ''
    THEN 'unmatched'
    ELSE 'legacy_preserved'
  END,
  'watch_history',
  json_array(w.record_id),
  'missing',
  CASE
    WHEN w.series_id IS NULL OR w.series_id = '' OR
         coalesce(CAST(CASE WHEN json_valid(w.history)
           THEN json_extract(w.history, '$.episodeKey') END AS TEXT), '') = ''
    THEN 'missing_identity'
    ELSE 'missing_asset_evidence'
  END,
  ?
FROM watch_history w
UNION ALL
SELECT
  'pending_watch',
  json_array(pw.record_id),
  pw.series_id,
  CAST(CASE WHEN json_valid(pw.history)
    THEN json_extract(pw.history, '$.episodeKey') END AS TEXT),
  CASE
    WHEN pw.series_id IS NULL OR pw.series_id = '' OR
         coalesce(CAST(CASE WHEN json_valid(pw.history)
           THEN json_extract(pw.history, '$.episodeKey') END AS TEXT), '') = ''
    THEN 'unmatched'
    ELSE 'legacy_preserved'
  END,
  'pending_watch',
  json_array(pw.record_id),
  'missing',
  CASE
    WHEN pw.series_id IS NULL OR pw.series_id = '' OR
         coalesce(CAST(CASE WHEN json_valid(pw.history)
           THEN json_extract(pw.history, '$.episodeKey') END AS TEXT), '') = ''
    THEN 'missing_identity'
    ELSE 'missing_asset_evidence'
  END,
  ?
FROM pending_watch pw
''';

// Only live source rows depend on endpoint lifetime. Journal and history
// keys are historical facts, including after retirement or re-admission.
const _schema = '''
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
''';

// Fresh and existing databases share the same final DDL and version boundary.
const _upgradeToV2 = '''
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

const _upgradeToV3 = '''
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

const _upgradeToV4 = '''
CREATE TABLE stream_legacy_map(
  source_table TEXT NOT NULL CHECK(source_table IN ('library_episodes','watch_history','pending_watch')),
  source_key TEXT NOT NULL,
  work_id TEXT,
  chapter_key TEXT,
  destination_kind TEXT NOT NULL CHECK(destination_kind IN ('stream_progress','legacy_preserved','unmatched','conflict')),
  destination_table TEXT,
  destination_key TEXT,
  evidence_status TEXT NOT NULL CHECK(evidence_status IN ('missing','partial','present')),
  reason TEXT NOT NULL,
  mapped_at TEXT NOT NULL,
  PRIMARY KEY(source_table, source_key)
) STRICT;
CREATE INDEX stream_legacy_work ON stream_legacy_map(work_id, chapter_key);
CREATE INDEX stream_legacy_destination ON stream_legacy_map(destination_kind, destination_table);

CREATE TABLE stream_progress(
  work_id TEXT NOT NULL CHECK(work_id <> ''),
  chapter_key TEXT NOT NULL CHECK(chapter_key <> ''),
  timeline_kind TEXT NOT NULL CHECK(timeline_kind IN ('timeline','source_revision')),
  timeline_ref TEXT NOT NULL CHECK(timeline_ref <> ''),
  part_key TEXT NOT NULL CHECK(part_key <> ''),
  binding_revision INTEGER NOT NULL CHECK(binding_revision >= 0),
  position_ms INTEGER NOT NULL CHECK(position_ms >= 0),
  duration_ms INTEGER NOT NULL CHECK(duration_ms >= 0),
  watched_ms INTEGER NOT NULL CHECK(watched_ms >= 0),
  completed INTEGER NOT NULL CHECK(completed IN (0,1)),
  revision INTEGER NOT NULL CHECK(revision > 0),
  updated_at TEXT NOT NULL,
  PRIMARY KEY(work_id, chapter_key, timeline_kind, timeline_ref, part_key, binding_revision)
) STRICT;
CREATE INDEX stream_progress_recent ON stream_progress(updated_at DESC);

CREATE TABLE stream_bindings(
  binding_id TEXT PRIMARY KEY CHECK(binding_id <> ''),
  resource_id TEXT NOT NULL CHECK(resource_id <> ''),
  resource_revision TEXT NOT NULL CHECK(resource_revision <> ''),
  work_id TEXT NOT NULL CHECK(work_id <> ''),
  chapter_key TEXT NOT NULL CHECK(chapter_key <> ''),
  part_key TEXT NOT NULL CHECK(part_key <> ''),
  segment_start_ms INTEGER,
  segment_end_ms INTEGER,
  binding_revision INTEGER NOT NULL CHECK(binding_revision >= 0),
  evidence_kind TEXT NOT NULL CHECK(evidence_kind <> ''),
  evidence_ref TEXT NOT NULL DEFAULT '',
  evidence_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(evidence_json)),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  retired_at TEXT,
  CHECK (
    (segment_start_ms IS NULL AND segment_end_ms IS NULL)
    OR (
      segment_start_ms IS NOT NULL
      AND segment_end_ms IS NOT NULL
      AND segment_start_ms >= 0
      AND segment_end_ms >= segment_start_ms
    )
  ),
  UNIQUE(resource_id, resource_revision, work_id, chapter_key, part_key, binding_revision)
) STRICT;
CREATE INDEX stream_bindings_resource ON stream_bindings(resource_id, resource_revision);
CREATE INDEX stream_bindings_chapter ON stream_bindings(work_id, chapter_key, part_key);

CREATE TABLE stream_rule_snapshots(
  snapshot_id TEXT PRIMARY KEY CHECK(snapshot_id <> ''),
  scope_key TEXT NOT NULL CHECK(scope_key <> ''),
  rule_version TEXT NOT NULL CHECK(rule_version <> ''),
  digest TEXT NOT NULL CHECK(digest <> ''),
  rules_json TEXT NOT NULL CHECK(json_valid(rules_json)),
  source_label TEXT NOT NULL DEFAULT '',
  observed_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  UNIQUE(scope_key, rule_version, digest)
) STRICT;
CREATE INDEX stream_rule_snapshots_scope ON stream_rule_snapshots(scope_key, created_at DESC);

CREATE TABLE stream_favorites(
  favorite_id TEXT PRIMARY KEY CHECK(favorite_id <> ''),
  work_id TEXT NOT NULL CHECK(work_id <> ''),
  chapter_key TEXT NOT NULL DEFAULT '',
  label TEXT NOT NULL DEFAULT '',
  payload_json TEXT NOT NULL DEFAULT '{}' CHECK(json_valid(payload_json)),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(work_id, chapter_key)
) STRICT;
CREATE INDEX stream_favorites_recent ON stream_favorites(updated_at DESC);
''';
