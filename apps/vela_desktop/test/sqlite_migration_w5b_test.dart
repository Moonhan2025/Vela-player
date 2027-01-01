import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/library_recovery.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

const fixtures = 'test/fixtures/m1_legacy';

void main() {
  late Directory dir;
  late VelaDataDir data;
  late File state;
  late File bindings;
  late File file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-migration-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    await Directory(data.rootPath).create();
    state = await File('$fixtures/vela_state.v2.json').copy(data.child('vela_state.json'));
    bindings = await File('$fixtures/vela_danmaku_bindings.json')
        .copy(data.child('vela_danmaku_bindings.json'));
    file = File(data.child(p.join('library', 'vela.db')));
    addTearDown(() => dir.delete(recursive: true));
  });

  test('raw W0 orbit-02 survives once with all evidence', () async {
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    await db.readSnapshot((v) async {
      final pending = await v.pendingWatch();
      expect(pending, hasLength(1));
      final watch = pending.single.watch;
      expect(watch.episodeKey, 'orbit-02');
      expect(watch.lastPositionMs, 45000);
      expect(watch.locator, isNull);
      expect(watch.metadata, {'lastSlot': 2, 'seriesKey': 'orbit', 'episodeNumber': 2});
      expect((await v.watchHistory()).single.lastPositionMs, 30000);
      expect(await v.displayOverrides(), {'orbit-01': 'Orbit Pilot'});
      expect((await v.manualBangumiBindings())['orbit']!.bangumiSubjectId, 121);
      expect((await v.episodeBindings()).single.episodeId, 401);
      expect((await v.seriesBindings()).single.bangumiId, 301);
    });
    await db.transaction((tx) => tx.setDisplayOverride('orbit-01', null));
    await db.close();
    await state.writeAsString('invalid stale file');
    final again = await SqliteLibraryRepository.open(data);
    addTearDown(again.close);
    expect(await again.readSnapshot((v) => v.displayOverrides()), isEmpty);
  });

  test('bad final binding rolls back data and migration marker together', () async {
    final original = await bindings.readAsBytes();
    await bindings.writeAsString('{"version":1,"seriesBindings":[{}]}');
    await expectLater(SqliteLibraryRepository.open(data), throwsFormatException);
    final worker = await SqliteDatabaseIsolate.open(file.path);
    try {
      await worker.query('read');
      expect(await worker.query('SELECT * FROM watch_history'), isEmpty);
      expect(await worker.query('SELECT * FROM pending_watch'), isEmpty);
      expect(await worker.query("SELECT * FROM sqlite_schema WHERE name='legacy_migration'"),
          isEmpty);
      await worker.query('COMMIT');
    } finally {
      await worker.close();
    }
    await bindings.writeAsBytes(original);
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    expect(db.migratedLegacy, isTrue);
    expect(await db.readSnapshot((v) => v.pendingWatch()), hasLength(1));
  });

  test('both stores persist deltas without dual writing or losing preferences', () async {
    final raw = jsonDecode(await bindings.readAsString());
    raw['danmakuPreferences'] = {'opacity': 0.8};
    raw['identityIndex'] = [
      {'mediaCanonicalId': 'orbit', 'episodeKey': 'orbit-01',
       'seriesKey': 'orbit', 'episodeNumber': 1},
    ];
    raw['bindings'][0]['updatedAt'] = DateTime.now().toUtc().toIso8601String();
    raw['seriesBindings'][0]['updatedAt'] = raw['bindings'][0]['updatedAt'];
    await bindings.writeAsString(jsonEncode(raw));
    final oldState = await state.readAsBytes();
    final oldBindings = await bindings.readAsBytes();
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    final history = LocalWatchHistoryStore(repository: db, stateFilePath: state.path);
    final cache = DiskDanmakuBindingStore(repository: db);
    await Future.wait([history.load(), cache.load()]);
    expect(cache.danmakuPreferences?['opacity'], 0.8);
    expect(cache.getSeries('ORBIT')?.bangumiId, 301);
    final entry = history.entries.single;
    final inherited = await cache.resolveInherited(
      key: const DanmakuBindingKey(mediaCanonicalId: 'orbit', episodeKey: 'replacement'),
      identity: entry.episodeIdentity,
    );
    expect(inherited?.episodeId, 401);
    await cache.remove(inherited!.key);
    await cache.removeSeries('ORBIT');
    await history.setManualTitle('orbit-01', 'Revised');
    await history.removeManualBangumiBinding('orbit');
    await history.upsert(RecentWatchEntry.fromJson({
      ...entry.toJson(), 'lastPositionMs': 81000,
    })!);
    await history.flush();
    await cache.flush();
    expect(await state.readAsBytes(), oldState);
    expect(await bindings.readAsBytes(), oldBindings);
    await cache.saveDanmakuPreferences({'opacity': 0.4});
    expect(jsonDecode(await bindings.readAsString()), {
      'version': 1, 'danmakuPreferences': {'opacity': 0.4},
    });
    await Future.wait([history.close(), history.close(), cache.close(), cache.close()]);
    await db.readSnapshot((v) async {
      expect((await v.watchHistory()).single.lastPositionMs, 81000);
      expect(await v.displayOverrides(), {'orbit-01': 'Revised'});
      expect(await v.manualBangumiBindings(), isEmpty);
      expect(await v.seriesBindings(), isEmpty);
      expect(await v.episodeBindings(), hasLength(1));
    });
    final reopened = DiskDanmakuBindingStore(repository: db);
    final write = reopened.put(inherited);
    await reopened.close();
    await write;
    expect(await db.readSnapshot((v) => v.episodeBindings()), hasLength(2));
    expect(reopened.danmakuPreferences?['opacity'], 0.4);
  });

  test('history write racing cold load survives close and restart', () async {
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    final store = LocalWatchHistoryStore(repository: db);
    final raw = jsonDecode(await state.readAsString());
    final entry = RecentWatchEntry.fromJson(raw['payload']['recent'][0])!;
    final loading = store.load();
    await Future<void>.delayed(Duration.zero);
    final write = store.upsert(RecentWatchEntry.fromJson({
      ...entry.toJson(), 'lastPositionMs': 90000,
    })!);
    await Future.wait([loading, write, store.close()]);
    expect(store.entries.single.lastPosition.inMilliseconds, 90000);
    await db.close();
    final again = await SqliteLibraryRepository.open(data);
    addTearDown(again.close);
    expect((await again.readSnapshot((v) => v.watchHistory())).single.lastPositionMs, 90000);
  });

  test('quick_check constraint failure isolates before rebuilding', () async {
    final db = await SqliteLibraryRepository.open(data);
    await db.close();
    final worker = await SqliteDatabaseIsolate.open(file.path);
    try {
      await worker.query('write');
      await worker.query('PRAGMA ignore_check_constraints=ON');
      await worker.query(
        "INSERT INTO offline_danmaku_index(media_id,episode_key,source_id,sha256,byte_count,archived_at) "
        "VALUES ('a','b','c','x',-1,'x')",
      );
      await worker.query('PRAGMA ignore_check_constraints=OFF');
      await worker.query('COMMIT');
    } finally {
      await worker.close();
    }
    final recovered = await SqliteLibraryRepository.open(data);
    addTearDown(recovered.close);
    expect(recovered.recovery?.kind, LibraryFailureKind.corruptDatabase);
    expect(recovered.recovery?.resultCode, isNull);
    expect(await recovered.readSnapshot((v) => v.watchHistory()), isEmpty);
  });

  test('busy writer and unsupported schema preserve database bytes', () async {
    final db = await SqliteLibraryRepository.open(data);
    await db.close();
    final worker = await SqliteDatabaseIsolate.open(file.path);
    try {
      await worker.query('write');
      final original = await file.readAsBytes();
      await expectLater(SqliteLibraryRepository.open(data),
          throwsA(isA<LibrarySqliteFailure>()
              .having(classifyLibraryFailure, 'kind', LibraryFailureKind.busyLocked)));
      expect(await file.readAsBytes(), original);
      await worker.query('PRAGMA user_version = 9');
      await worker.query('COMMIT');
    } finally {
      await worker.close();
    }
    final original = await file.readAsBytes();
    await expectLater(SqliteLibraryRepository.open(data),
        throwsA(isA<UnsupportedLibrarySchema>()
            .having(classifyLibraryFailure, 'kind', LibraryFailureKind.unsupportedSchema)));
    expect(await file.readAsBytes(), original);
    expect(file.parent.listSync().where((f) => f.path.contains('.corrupt.')), isEmpty);
  });

  test('read-only SQLite rejects writes without quarantine', () async {
    final db = await SqliteLibraryRepository.open(data);
    await db.close();
    final original = await file.readAsBytes();
    final worker = await SqliteDatabaseIsolate.open(file.path);
    try {
      await worker.query('read');
      await worker.query('PRAGMA query_only=ON');
      await expectLater(worker.query('DELETE FROM watch_history'),
          throwsA(isA<LibrarySqliteFailure>()
              .having((e) => e.resultCode, 'SQLITE_READONLY', 8)
              .having(classifyLibraryFailure, 'kind', LibraryFailureKind.permissionOrIo)));
      await worker.query('rollback');
    } finally {
      await worker.close();
    }
    if (Platform.isWindows) {
      expect((await Process.run('attrib.exe', ['+R', file.path])).exitCode, 0);
      try {
        await expectLater(SqliteLibraryRepository.open(data),
            throwsA(isA<LibrarySqliteFailure>()
                .having(classifyLibraryFailure, 'kind', LibraryFailureKind.permissionOrIo)));
      } finally {
        await Process.run('attrib.exe', ['-R', file.path]);
      }
    }
    expect(await file.readAsBytes(), original);
    expect(file.parent.listSync().where((f) => f.path.contains('.corrupt.')), isEmpty);
  });

  test('not-a-database isolates sidecars without replacing an older backup', () async {
    await file.parent.create();
    await file.writeAsString('broken header with enough bytes for SQLite');
    final older = await File('${file.path}.corrupt.1').writeAsString('older');
    await File('${file.path}-wal').writeAsString('wal evidence');
    await File('${file.path}-shm').writeAsString('shm evidence');
    final db = await SqliteLibraryRepository.open(data);
    addTearDown(db.close);
    expect(db.recovery?.resultCode, 26);
    expect(await older.readAsString(), 'older');
    final backup = p.join(file.parent.path, db.recovery!.backups.last);
    expect(await File('$backup-wal').readAsString(), 'wal evidence');
    expect(await File('$backup-shm').readAsString(), 'shm evidence');
  });

  test('real SQLite corrupt btree page is quarantined before clean rebuild', () async {
    final db = await SqliteLibraryRepository.open(data);
    await db.close();
    final bytes = await file.readAsBytes();
    bytes[100] = 0xff;
    await file.writeAsBytes(bytes, flush: true);
    final recovered = await SqliteLibraryRepository.open(data);
    addTearDown(recovered.close);
    expect(await recovered.readSnapshot((v) => v.watchHistory()), isEmpty);
    final backup = file.parent.listSync().whereType<File>()
        .singleWhere((f) => RegExp(r'vela\.db\.corrupt\.\d+$').hasMatch(f.path));
    expect(await backup.readAsBytes(), bytes);
    expect(recovered.recovery?.resultCode, 11);
    expect(jsonDecode(await File('${backup.path}.json').readAsString())['kind'],
        'corruptDatabase');
  });

  test('W4 transient writer during schema initialization retries after rollback', () async {
    final writer = await SqliteDatabaseIsolate.open(file.path);
    addTearDown(writer.close);
    await writer.query('write');
    final release = Future<void>.delayed(const Duration(milliseconds: 230),
        () async { await writer.query('rollback'); });
    try {
      final reader = await SqliteDatabaseIsolate.open(file.path);
      addTearDown(reader.close);
      await reader.query('read');
      expect((await reader.query('PRAGMA user_version')).single.values.single, 3);
      await reader.query('rollback');
    } finally {
      await release;
    }
  });

  test('competing isolates wait on migration lock and see one complete transaction', () async {
    final raw = jsonDecode(await state.readAsString());
    await state.writeAsString(jsonEncode(raw['payload']));
    await file.parent.create();
    final handle = await File(p.join(file.parent.path, '.migration.lock'))
        .open(mode: FileMode.append);
    await handle.lock();
    final root = data.rootPath;
    final results = Future.wait(List.generate(4, (_) => Isolate.run(() => _open(root))));
    try {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await file.exists(), isFalse);
    } finally {
      await handle.close();
      final opened = await results;
      expect(opened.map((r) => r.$1), everyElement((1, 1, 1)));
      expect(opened.where((r) => r.$2), hasLength(1));
    }
  });
}

Future<((int, int, int), bool)> _open(String root) async {
  final db = await SqliteLibraryRepository.open(
    VelaDataDir.resolve({'LOCALAPPDATA': p.dirname(root)}),
  );
  try {
    return (await db.readSnapshot((v) async => (
      (await v.watchHistory()).length,
      (await v.pendingWatch()).length,
      (await v.episodeBindings()).length,
    )), db.migratedLegacy);
  } finally {
    await db.close();
  }
}
