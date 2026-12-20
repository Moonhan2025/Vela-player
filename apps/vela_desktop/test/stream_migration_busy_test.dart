import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/library_recovery.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

const Set<String> _v4Tables = <String>{
  'stream_legacy_map',
  'stream_progress',
  'stream_bindings',
  'stream_rule_snapshots',
  'stream_favorites',
};

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela-idb6-busy-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  ({VelaDataDir data, String dbPath}) newFixture(String name) {
    final base = Directory(p.join(root.path, name))..createSync(recursive: true);
    final data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': base.path});
    final dbPath = data.child(p.join('library', 'vela.db'));
    _createV3WalFixture(dbPath);
    return (data: data, dbPath: dbPath);
  }

  test('real competing writer on non-empty WAL leaves no snapshots until successful upgrade keeps one verified backup', () async {
    final fixture = newFixture('busy-no-residue');
    final path = fixture.dbPath;
    final wal = File('$path-wal');
    expect(wal.existsSync(), isTrue);
    expect(wal.lengthSync(), greaterThan(32));
    final before = _dumpV3(path);

    final writer = sqlite3.open(path);
    Object? busyError;
    try {
      writer.execute('PRAGMA journal_mode = WAL');
      writer.execute('PRAGMA busy_timeout = 0');
      writer.execute('BEGIN IMMEDIATE');
      writer.execute(
        "UPDATE library_episodes SET position_ms=99999 WHERE series_id='s1' AND episode_key='ep1'",
      );
      try {
        await SqliteLibraryRepository.open(fixture.data);
      } catch (error) {
        busyError = error;
      }
      expect(busyError, isNotNull);
      expect(classifyLibraryFailure(busyError!), LibraryFailureKind.busyLocked, reason: '$busyError');
      expect(_snapshotFiles(path), isEmpty, reason: 'busy BEGIN must clean only this call snapshot');
      expect(_corruptFiles(path), isEmpty);
      expect(writer.select('PRAGMA user_version').single.values.single, 3);
      expect(
        writer.select("SELECT count(*) AS n FROM sqlite_schema WHERE name='stream_progress'").single['n'],
        0,
      );
      writer.execute('ROLLBACK');
    } finally {
      writer.close();
    }

    final stillV3 = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(stillV3.userVersion, 3);
      expect(_v3Dump(stillV3), before);
      expect(
        stillV3.select("SELECT position_ms FROM library_episodes WHERE series_id='s1' AND episode_key='ep1'").single['position_ms'],
        30000,
      );
    } finally {
      stillV3.close();
    }
    expect(File('$path-wal').existsSync(), isTrue);

    final repo = await SqliteLibraryRepository.open(fixture.data);
    expect(repo.schemaVersion, 4);
    final snapshotPath = repo.preUpgradeSnapshotPath!;
    await repo.close();

    final snapshots = _snapshotFiles(path);
    expect(snapshots, <String>[snapshotPath]);
    final snap = sqlite3.open(snapshotPath, mode: OpenMode.readOnly);
    try {
      expect(snap.userVersion, 3);
      expect(snap.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(
        (snap.select('PRAGMA journal_mode').single.values.single as String).toLowerCase(),
        'delete',
      );
      expect(_v3Dump(snap), before);
    } finally {
      snap.close();
    }
    final after = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      expect(after.userVersion, 4);
      expect(_v3Dump(after), before);
      expect(
        after.select('SELECT count(*) AS n FROM stream_legacy_map').single['n'],
        3,
      );
    } finally {
      after.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });

  test('busy retry preserves pre-existing recovery point and successful upgrade adds one verified snapshot', () async {
    final fixture = newFixture('busy-existing-sentinel');
    final path = fixture.dbPath;
    final before = _dumpV3(path);
    final directory = Directory(p.dirname(path));
    final sentinel = File(p.join(directory.path, 'vela.db.pre-v4-111111.snapshot'));
    final snapshotSource = sqlite3.open(path);
    try {
      final escaped = sentinel.path.replaceAll("'", "''");
      snapshotSource.execute("VACUUM INTO '$escaped'");
    } finally {
      snapshotSource.close();
    }
    expect(sentinel.existsSync(), isTrue);
    final sentinelBytes = sentinel.readAsBytesSync();

    final writer = sqlite3.open(path);
    Object? busyError;
    try {
      writer.execute('PRAGMA journal_mode = WAL');
      writer.execute('PRAGMA busy_timeout = 0');
      writer.execute('BEGIN IMMEDIATE');
      writer.execute('UPDATE watch_history SET opened_us=opened_us WHERE 0');
      try {
        await SqliteLibraryRepository.open(fixture.data);
      } catch (error) {
        busyError = error;
      }
      expect(busyError, isNotNull);
      expect(classifyLibraryFailure(busyError!), LibraryFailureKind.busyLocked, reason: '$busyError');
      expect(sentinel.existsSync(), isTrue);
      expect(sentinel.readAsBytesSync(), sentinelBytes);
      expect(_snapshotFiles(path), <String>[sentinel.path]);
      writer.execute('ROLLBACK');
    } finally {
      writer.close();
    }

    final repo = await SqliteLibraryRepository.open(fixture.data);
    expect(repo.schemaVersion, 4);
    final newSnapshot = repo.preUpgradeSnapshotPath!;
    await repo.close();
    expect(newSnapshot, isNot(sentinel.path));
    expect(sentinel.readAsBytesSync(), sentinelBytes);
    final snapshots = _snapshotFiles(path);
    expect(snapshots, hasLength(2));
    expect(snapshots, containsAll(<String>[sentinel.path, newSnapshot]));
    final snap = sqlite3.open(newSnapshot, mode: OpenMode.readOnly);
    try {
      expect(snap.userVersion, 3);
      expect(snap.select('PRAGMA quick_check(1)').single.values.single, 'ok');
      expect(_v3Dump(snap), before);
    } finally {
      snap.close();
    }
    expect(_corruptFiles(path), isEmpty);
  });

  test('failure after upgrade began preserves recovery snapshot and retry does not delete it', () async {
    for (final fault in const <LibrarySchemaFault>[
      LibrarySchemaFault.upgradeInterrupted,
      LibrarySchemaFault.upgradeAfterMapInterrupted,
    ]) {
      final fixture = newFixture('failure-${fault.name}');
      final path = fixture.dbPath;
      final before = _dumpV3(path);
      Object? failure;
      try {
        await SqliteLibraryRepository.open(
          fixture.data,
          faults: LibrarySchemaFaultPlan(schema: fault),
        );
      } catch (error) {
        failure = error;
      }
      expect(failure, isA<LibraryMigrationFault>(), reason: '$fault');
      expect(classifyLibraryFailure(failure!), isNot(LibraryFailureKind.corruptDatabase));
      final snapshotsAfterFailure = _snapshotFiles(path);
      expect(snapshotsAfterFailure, hasLength(1), reason: '$fault');
      final recoveryPoint = snapshotsAfterFailure.single;
      final recoveryBytes = File(recoveryPoint).readAsBytesSync();
      final recoveryDb = sqlite3.open(recoveryPoint, mode: OpenMode.readOnly);
      try {
        expect(recoveryDb.userVersion, 3, reason: '$fault');
        expect(_v3Dump(recoveryDb), before, reason: '$fault');
      } finally {
        recoveryDb.close();
      }
      final checkV3 = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(checkV3.userVersion, 3, reason: '$fault');
        expect(_v3Dump(checkV3), before, reason: '$fault');
        expect(
          _allUserTables(checkV3).any(_v4Tables.contains),
          isFalse,
          reason: '$fault',
        );
      } finally {
        checkV3.close();
      }

      final retried = await SqliteLibraryRepository.open(fixture.data);
      expect(retried.schemaVersion, 4, reason: '$fault');
      final newSnapshot = retried.preUpgradeSnapshotPath!;
      await retried.close();
      expect(newSnapshot, isNot(recoveryPoint), reason: '$fault');
      expect(File(recoveryPoint).existsSync(), isTrue, reason: '$fault');
      expect(File(recoveryPoint).readAsBytesSync(), recoveryBytes, reason: '$fault');
      expect(
        _snapshotFiles(path),
        containsAll(<String>[recoveryPoint, newSnapshot]),
        reason: '$fault',
      );
      final after = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(after.userVersion, 4, reason: '$fault');
        expect(_v3Dump(after), before, reason: '$fault');
      } finally {
        after.close();
      }
      expect(_corruptFiles(path), isEmpty, reason: '$fault');
    }
  });
}

void _createV3WalFixture(String path) {
  File(path).parent.createSync(recursive: true);
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA wal_autocheckpoint = 0');
    db.config.setIntConfig(1006, 1);
    db.execute(_v1Schema);
    db.execute(_upgradeToV2);
    db.execute(_upgradeToV3);
    db.execute('CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT');
    db.execute('INSERT INTO legacy_migration VALUES (1)');
    db.execute(
      'INSERT INTO library_series(canonical_id, display_title, original_title, cover_uri, external_ids, created_at, updated_at) '
      'VALUES (?,?,?,?,?,?,?)',
      <Object?>['s1', 'Orbit', 'Original', null, '{}', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z'],
    );
    db.execute(
      'INSERT INTO library_episodes(series_id, episode_key, title, episode_number, position_ms, duration_ms, completed, updated_at, season_number, watched_ms, last_watched_at, revision) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
      <Object?>['s1', 'ep1', 'Episode 1', 1, 30000, 120000, 0, '2026-12-01T00:00:00Z', 1, 25000, '2026-12-10T00:00:00Z', 7],
    );
    db.execute(
      'INSERT INTO series_preferences(series_id, slot_ref, payload) VALUES (?,?,?)',
      <Object?>['s1', 'custom:alpha', '{"audioLanguage":"ja"}'],
    );
    final openedUs = DateTime.utc(2026, 12, 10, 12).microsecondsSinceEpoch;
    db.execute(
      'INSERT INTO watch_history(record_id, endpoint_id, provider_item_id, series_id, opened_us, history) '
      'VALUES (?,?,?,?,?,?)',
      <Object?>[
        'w1',
        'local',
        'item-1',
        's1',
        openedUs,
        jsonEncode(<String, Object?>{
          'displayTitle': 'Episode 1',
          'episodeKey': 'ep1',
          'lastPositionMs': 30000,
          'durationMs': 120000,
          'lastOpenedAt': '2026-12-10T12:00:00.000Z',
        }),
      ],
    );
    db.execute(
      'INSERT INTO pending_watch(record_id, series_id, history, status, endpoint_id, provider_item_id) '
      'VALUES (?,?,?,?,?,?)',
      <Object?>[
        'p1',
        's1',
        jsonEncode(<String, Object?>{
          'displayTitle': 'Episode 1',
          'episodeKey': 'ep1',
          'lastPositionMs': 45000,
          'durationMs': 120000,
          'lastOpenedAt': '2026-12-10T12:00:00.000Z',
        }),
        'pending',
        null,
        null,
      ],
    );
  } finally {
    db.close();
  }
}

List<String> _allUserTables(Database db) => db
    .select(
      "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    )
    .map((row) => row['name'] as String)
    .toList();

Map<String, List<Map<String, Object?>>> _v3Dump(Database db) {
  final result = <String, List<Map<String, Object?>>>{};
  for (final table in _allUserTables(db)) {
    if (_v4Tables.contains(table)) continue;
    final quoted = table.replaceAll('"', '""');
    result[table] = db
        .select('SELECT * FROM "$quoted" ORDER BY rowid')
        .map((row) => Map<String, Object?>.of(row))
        .toList();
  }
  return result;
}

Map<String, List<Map<String, Object?>>> _dumpV3(String path) {
  final db = sqlite3.open(path, mode: OpenMode.readOnly);
  try {
    return _v3Dump(db);
  } finally {
    db.close();
  }
}

List<String> _snapshotFiles(String path) => Directory(p.dirname(path))
    .listSync()
    .whereType<File>()
    .map((file) => file.path)
    .where((filePath) => p.basename(filePath).contains('.pre-v4-'))
    .toList()
  ..sort();

List<String> _corruptFiles(String path) => Directory(p.dirname(path))
    .listSync()
    .whereType<File>()
    .where((file) => p.basename(file.path).contains('.corrupt.'))
    .map((file) => p.basename(file.path))
    .toList();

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

const _upgradeToV2 = r'''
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

const _upgradeToV3 = r'''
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
