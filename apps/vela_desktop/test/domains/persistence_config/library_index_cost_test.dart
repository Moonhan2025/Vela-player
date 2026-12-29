import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/stream_discovery/session_models.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

void main() {
  test(
    'v5 per-series episode order protects the first same-number choice',
    () async {
      var rawDiff = 0;
      final different = <String>{};
      var exact = 0, scanExact = 0, factsExact = 0;
      for (var variant = 0; variant < 8; variant++) {
        final dir = await Directory.systemTemp.createTemp('vela-detail-');
        final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
        final repo = await SqliteLibraryRepository.open(data);
        final db = sqlite3.open(data.child(p.join('library', 'vela.db')));
        try {
          expect(db.userVersion, 5);
          _seedDetail(db, variant);
          await repo.readM4Snapshot((view) async {
            final all = await view.allEpisodes();
            expect(all, hasLength(9));
            final members = <String, List<String>>{};
            final engine = IdentityResolutionEngine(await view.overrides());
            final byId = <String, List<LibraryEpisodeRecord>>{};
            for (final series in await view.series()) {
              final id = series.canonicalId;
              (members[engine.resolveSeries(id)] ??= []).add(id);
              final rows = byId[id] = await view.episodes(id);
              final scan = all.where((e) => e.seriesCanonicalId == id);
              if (jsonEncode(rows.map(_episode).toList()) !=
                  jsonEncode(scan.map(_episode).toList())) {
                rawDiff++;
              }
            }
            final states = await readSubjectStates(
              view,
              77,
              PlaybackEpisodeCatalog(const [], season: null),
            );
            expect(states.map((s) => s.rootId), members.keys);
            expect(states, hasLength(2));
            final sources = await view.sourceItems();
            final facts = await view.factsForKeys(sources.map((s) => s.key));
            expect(facts, hasLength(15));
            for (final state in states) {
              final root = state.rootId;
              final ids = members[root]!;
              final perSeries =
                  WorkspaceLibraryCoordinator.projectMergedEpisodes(root, [
                    for (final id in ids) ...byId[id]!,
                  ]);
              final scanned = WorkspaceLibraryCoordinator.projectMergedEpisodes(
                root,
                [
                  for (final id in ids)
                    ...all.where((e) => e.seriesCanonicalId == id),
                ],
              );
              final expected = perSeries.map(_episode).toList();
              expect(state.episodes.map(_episode), expected);
              expect(state.episodesByKey.values.map(_episode), expected);
              exact++;
              if (jsonEncode(scanned.map(_episode).toList()) ==
                  jsonEncode(expected)) {
                scanExact++;
              }
              final first = state.episodes.firstWhere(
                (e) => e.episodeNumber == 1,
              );
              final other = scanned.firstWhere((e) => e.episodeNumber == 1);
              if (first.episodeKey != other.episodeKey) {
                different.add('$variant/$root');
                if (variant == 0 && root == 'a') {
                  expect(
                    (first.episodeKey, first.completed, first.lastPositionMs),
                    ('s01e01', true, 120000),
                  );
                  expect(
                    (other.episodeKey, other.completed, other.lastPositionMs),
                    ('s1e1', false, 31000),
                  );
                }
              }
              // Only the sources are sorted, exactly as in readSubjectStates.
              final projected =
                  sources.where((s) => engine.resolve(s) == root).toList()
                    ..sort(compareLocalSources);
              final keys = projected.map((s) => s.key);
              final separate = await view.factsForKeys(keys);
              final combined = {for (final key in keys) key: ?facts[key]};
              expect(state.facts.values.map(_fact), separate.values.map(_fact));
              if (jsonEncode(combined.values.map(_fact).toList()) ==
                  jsonEncode(separate.values.map(_fact).toList())) {
                factsExact++;
              }
            }
          });
        } finally {
          db.close();
          await repo.close();
          await dir.delete(recursive: true);
        }
      }
      // ignore: avoid_print
      print(
        'detail v5 rawDiff=$rawDiff/24 perSeries=$exact/16 scan=$scanExact/16 '
        'firstDiff=$different factsBySourceOrder=$factsExact/16',
      );
      expect(exact, 16);
      expect(factsExact, 16);
      expect(rawDiff, 6);
      expect(scanExact, 12);
      expect(different, {'0/a', '0/b', '5/a', '5/b'});
    },
  );

  test('v5 facts order changes across a 400-key batch boundary', () async {
    final dir = await Directory.systemTemp.createTemp('vela-facts-');
    addTearDown(() => dir.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    final db = sqlite3.open(data.child(p.join('library', 'vela.db')));
    addTearDown(db.close);
    _seedDetail(db, 0);
    // UTF-16 orders the surrogate pair before the BMP character. SQLite
    // compares the corresponding UTF-8 keys in the opposite order.
    const pair = ['\u{20000}', '\uF900'];
    final ids = [for (var n = 0; n < 399; n++) 'extra-$n', ...pair];
    db.execute('BEGIN');
    for (final id in ids) {
      db.execute(
        "INSERT INTO source_items(endpoint_id,provider_item_id,kind,series_id,episode_key) VALUES('A',?,'localFile',?,'s1e1')",
        [id, pair.contains(id) ? 'b' : 'a'],
      );
      db.execute(
        "INSERT INTO source_item_facts(endpoint_id,provider_item_id,availability) VALUES('A',?,'available')",
        [id],
      );
    }
    db.execute('COMMIT');
    await repo.readM4Snapshot((view) async {
      final projected =
          (await view.sourceItems())
              .where(
                (s) =>
                    s.endpointId == 'A' &&
                    (pair.contains(s.providerItemId) ||
                        s.providerItemId.startsWith('extra-')),
              )
              .toList()
            ..sort(compareLocalSources);
      final a = projected
          .where((s) => s.seriesCanonicalId == 'a')
          .map((s) => s.key);
      final b = projected
          .where((s) => s.seriesCanonicalId == 'b')
          .map((s) => s.key);
      expect(a, hasLength(399));
      expect(b.map((k) => k.providerItemId), pair);
      final separate = await view.factsForKeys(b);
      final combined = await view.factsForKeys([...a, ...b]);
      expect(combined, hasLength(401));
      expect(separate.keys.map((k) => k.providerItemId), pair.reversed);
      expect(combined.keys.where(b.contains), b);
      expect(
        separate.keys,
        isNot(orderedEquals(combined.keys.where(b.contains))),
      );
    });
  });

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

List<Object?> _episode(LibraryEpisodeRecord e) => [
  e.seriesCanonicalId,
  e.episodeKey,
  e.episodeNumber,
  e.title,
  e.lastPositionMs,
  e.durationMs,
  e.completed,
  e.recommendNext,
  e.seasonNumber,
  e.watchedMs,
  e.lastWatchedAt?.toIso8601String(),
  e.revision,
  e.updatedAt.toIso8601String(),
];
List<Object?> _fact(SourceItemFacts f) => [
  f.sourceKey.endpointId,
  f.sourceKey.providerItemId,
  f.availability.name,
  f.container,
  f.videoWidth,
  f.videoHeight,
  f.bitrateBps,
  f.resolutionHint,
  f.fileSizeBytes,
  f.modifiedAt?.toIso8601String(),
  f.etag,
  f.directPlay,
  f.seasonNumber,
  f.episodeNumber,
  for (final t in f.subtitles)
    [t.trackId, t.format, t.language, t.label, t.isForced],
];

// Vary insertion order, watch-time ties and which duplicate is complete.
void _seedDetail(Database db, int variant) {
  String stamp(int i) => '2026-01-0${i + 1}T00:00:00.000000Z';
  final reverse = variant.isOdd,
      tie = variant & 2 != 0,
      flip = variant & 4 != 0;
  final ids = reverse ? ['b', 'alias', 'a'] : ['a', 'alias', 'b'];
  final endpoints = reverse ? ['Z', 'A'] : ['A', 'Z'];
  for (final ep in endpoints) {
    db.execute(
      "INSERT INTO media_source_endpoints(endpoint_id,kind,display_name,base_uri,read_only,supports_search,supports_browse) VALUES(?,'localFile',?,'file:///media',1,0,1)",
      [ep, ep],
    );
  }
  for (final id in ids) {
    db.execute("INSERT INTO library_series VALUES (?,?,NULL,NULL,?,?,?)", [
      id,
      id,
      jsonEncode({'bangumi': '77'}),
      stamp(0),
      stamp(1),
    ]);
    for (final i in reverse ? [2, 1, 0] : [0, 1, 2]) {
      final key = ['s1e1', 's01e01', 's1e2'][i];
      final num = i == 2 ? 2 : 1;
      final done = (i == 0) != (flip != (id == 'alias'));
      final time = stamp(
        tie
            ? 1
            : flip
            ? 3 - i
            : i,
      );
      db.execute(
        '''INSERT INTO library_episodes(series_id,episode_key,title,season_number,episode_number,position_ms,duration_ms,completed,updated_at,watched_ms,last_watched_at,revision)
 VALUES(?,?,?,1,?,?,120000,?,?,?,?,?)''',
        [
          id,
          key,
          '$id-$key',
          num,
          done ? 120000 : 31000 + i,
          done ? 1 : 0,
          stamp((flip ? 3 - i : i) + (id == 'alias' ? 1 : 0)),
          done ? 119000 : 29000,
          time,
          id == 'alias' && flip ? 2 : 1,
        ],
      );
      for (final ep in endpoints) {
        final item = '$id-$key';
        db.execute(
          "INSERT INTO source_items(endpoint_id,provider_item_id,kind,locator,series_id,episode_key) VALUES(?,?,'localFile',?,?,?)",
          [ep, item, '/media/$ep/$item.mkv', id, key],
        );
        if (ep == 'Z' && i == 2) continue;
        db.execute(
          "INSERT INTO source_item_facts(endpoint_id,provider_item_id,availability,video_width,season_number,episode_number,modified_at) VALUES(?,?,'available',?,1,?,?)",
          [ep, item, ep == 'A' ? 1280 : 1920, num, time],
        );
      }
    }
  }
  db.execute(
    "INSERT INTO identity_overrides(override_id,sequence,kind,from_id,to_id,created_at) VALUES('merge',1,'merge','alias','a',?)",
    [stamp(0)],
  );
}
