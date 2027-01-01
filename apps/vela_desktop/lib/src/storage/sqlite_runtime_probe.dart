import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../config/vela_data_dir.dart';

/// Explicit diagnostic only. Call after the first frame, never at startup.
Future<({String version, String journalMode, bool foreignKeys})>
    probeSqliteRuntime(VelaDataDir dataDir) {
  final path = p.normalize(dataDir.child(p.join('library', 'vela.db')));
  if (!p.isAbsolute(path)) {
    throw ArgumentError('SQLite requires an absolute data root');
  }
  return Isolate.run(() => _probe(path));
}

({String version, String journalMode, bool foreignKeys}) _probe(String path) {
  File(path).parent.createSync(recursive: true);
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA foreign_keys = ON');
    final mode = db.select('PRAGMA journal_mode').single.values.single as String;
    final foreignKeys = db.select('PRAGMA foreign_keys').single.values.single == 1;
    if (mode != 'wal' || !foreignKeys) {
      throw StateError('SQLite WAL or foreign key enforcement unavailable');
    }

    // Exercise the main database without leaving a table in the library.
    db.execute('BEGIN IMMEDIATE');
    try {
      db.execute('CREATE TABLE main.vela_runtime_probe (value INTEGER)');
      db.execute('INSERT INTO main.vela_runtime_probe VALUES (?)', [42]);
      final row = db.select('SELECT value FROM main.vela_runtime_probe').single;
      if (row['value'] != 42) throw StateError('SQLite round trip failed');
    } finally {
      db.execute('ROLLBACK');
    }
    return (
      version: sqlite3.version.libVersion,
      journalMode: mode,
      foreignKeys: foreignKeys,
    );
  } finally {
    db.close();
  }
}
