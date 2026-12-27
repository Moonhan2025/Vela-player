import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

void main() {
  test('measure v4 to v5 snapshot, index creation and episode write cost', () {
    final root = Directory.systemTemp.createTempSync('vela-index-cost-');
    addTearDown(() => root.deleteSync(recursive: true));
    final db = sqlite3.open(p.join(root.path, 'library.db'));
    addTearDown(db.close);
    initializeLibrarySchema(db);
    // The two indexes are the only schema delta. Measure the same database,
    // rows and update on both sides of the actual production upgrade.
    db.execute('''
      DROP INDEX idx_library_episodes_resume;
      DROP INDEX idx_library_episodes_updated_cursor;
      PRAGMA user_version = 4;
      INSERT INTO library_series VALUES ('s', 'Series', NULL, NULL, '{}',
        '2026-01-01T00:00:00.000000Z', '2026-01-01T00:00:00.000000Z');
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<10000)
      INSERT INTO library_episodes(series_id, episode_key, title, episode_number,
        position_ms, duration_ms, completed, last_watched_at, updated_at)
      SELECT 's', printf('ep_%05d',i), 'Episode', i, i, 1200000, i%2,
        printf('2026-01-01T00:00:00.%06dZ',i),
        printf('2026-01-01T00:00:00.%06dZ',i) FROM n;
    ''');

    int medianWriteUs() {
      final samples = <int>[];
      for (var i = 0; i < 11; i++) {
        db.execute('BEGIN IMMEDIATE');
        try {
          final timer = Stopwatch()..start();
          db.execute('''
            UPDATE library_episodes SET position_ms=position_ms+1000,
              last_watched_at='2026-01-02T00:00:00.000000Z',
              updated_at='2026-01-02T00:00:00.000000Z'
            WHERE series_id='s' AND episode_key BETWEEN 'ep_00001' AND 'ep_01000'
          ''');
          timer.stop();
          expect(db.select('SELECT changes()').single.values.single, 1000);
          if (i >= 2) samples.add(timer.elapsedMicroseconds);
        } finally {
          db.execute('ROLLBACK');
        }
      }
      samples.sort();
      return samples[samples.length ~/ 2];
    }

    final before = medianWriteUs();
    final timer = Stopwatch()..start();
    final upgrade = initializeLibrarySchema(db);
    timer.stop();
    expect(upgrade.version, 5);
    expect(File(upgrade.snapshotPath!).existsSync(), isTrue);
    final after = medianWriteUs();
    final totals = db.select(
      'SELECT count(*),sum(position_ms) FROM library_episodes',
    );
    expect(totals.single.values, [10000, 50005000]);
    // ignore: avoid_print
    print(
      'rows=10000 upgradeWithSnapshotUs=${timer.elapsedMicroseconds} '
      'update1000MedianUs (9 samples, excluding commit) v4=$before v5=$after',
    );
  });
}
