import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_runtime_probe.dart';

void main() {
  test('rejects relative data roots before opening SQLite', () {
    final data = VelaDataDir.resolve({'LOCALAPPDATA': '.'});
    expect(() => probeSqliteRuntime(data), throwsArgumentError);
  });

  test('native SQLite uses only the supplied data root and releases WAL files',
      () async {
    final temp = Directory.systemTemp.createTempSync('vela sqlite-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    final path = p.join(temp.path, 'Vela', 'library', 'vela.db');
    final forbidden = [
      for (final base in [Directory.current.path, p.dirname(Platform.resolvedExecutable)])
        for (final sub in ['', 'library', 'Vela/library'])
          for (final suffix in ['', '-wal', '-shm', '-journal'])
            File(p.join(base, sub, 'vela.db$suffix')),
    ];
    for (final file in forbidden) {
      expect(file.existsSync(), isFalse, reason: file.path);
    }

    final result = await probeSqliteRuntime(data);
    expect(result.version, matches(r'^3\.\d+\.\d+'));
    expect(result.journalMode, 'wal');
    expect(result.foreignKeys, isTrue);
    expect(File(path).existsSync(), isTrue);
    final db = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      expect(db.select('PRAGMA journal_mode').single.values.single, 'wal');
      expect(db.select('SELECT name FROM sqlite_schema'), isEmpty);
      db.execute('BEGIN');
      db.execute('CREATE TABLE sentinel (id INTEGER PRIMARY KEY)');
      db.execute('INSERT INTO sentinel VALUES (7)');
      db.execute('COMMIT');
      expect(File('$path-wal').lengthSync(), greaterThan(0));
    } finally {
      db.close();
    }

    expect(await probeSqliteRuntime(data), result);
    final reopened = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      expect(reopened.select('SELECT id FROM sentinel').single['id'], 7);
    } finally {
      reopened.close();
    }
    for (final file in [...forbidden, File('$path-wal'), File('$path-shm')]) {
      expect(file.existsSync(), isFalse, reason: file.path);
    }
    File(path).deleteSync();
  });
}
