import 'package:sqlite3/sqlite3.dart';

final class UnsupportedLibrarySchema implements Exception {
  const UnsupportedLibrarySchema(this.version);
  final int version;
}

final class LibraryCheckFailed implements Exception {
  const LibraryCheckFailed();
}

void verifyLibrary(Database db) {
  final version = db.select('PRAGMA user_version').single.values.single as int;
  if (version != 0 && version != 1) throw UnsupportedLibrarySchema(version);
  final check = db.select('PRAGMA quick_check(1)');
  if (check.length != 1 || check.single.values.single != 'ok') {
    throw const LibraryCheckFailed();
  }
}

void initializeLibrarySchema(Database db) {
  db.execute('PRAGMA busy_timeout = 150');
  db.execute('PRAGMA foreign_keys = ON');
  if (db.select('PRAGMA journal_mode = WAL').single.values.single != 'wal' ||
      db.select('PRAGMA foreign_keys').single.values.single != 1) {
    throw StateError('WAL and foreign keys required');
  }
  db.execute('PRAGMA synchronous = NORMAL');
  db.execute('BEGIN IMMEDIATE');
  try {
    final version = db.select('PRAGMA user_version').single.values.single as int;
    if (version == 0) {
      db.execute(_schema);
    } else if (version != 1) {
      throw UnsupportedLibrarySchema(version);
    } else {
      // WAL may allow BEGIN IMMEDIATE even on a read-only connection.
      db.execute('UPDATE watch_history SET opened_us=opened_us WHERE 0');
    }
    db.execute('COMMIT');
    db.execute('PRAGMA busy_timeout = 5000');
  } catch (_) {
    if (!db.autocommit) db.execute('ROLLBACK');
    rethrow;
  }
}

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
PRAGMA user_version = 1;
''';
