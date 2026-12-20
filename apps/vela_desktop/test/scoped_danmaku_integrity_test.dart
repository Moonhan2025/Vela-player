import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/danmaku/danmaku_binding_store.dart';
import 'package:vela_desktop/src/media/local_library/local_media_classifier.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  late Directory temp;
  late VelaDataDir data;
  late SqliteLibraryRepository db;
  final now = DateTime.now().toUtc();
  DanmakuSeriesBinding binding(
    int id, {
    int? season,
    int? part,
    String key = 'orbit',
    bool manual = true,
  }) => DanmakuSeriesBinding(
    seriesKey: key,
    bangumiId: id,
    bangumiTitle: 'Orbit $id',
    serverUrl: 'https://danmaku.example.org',
    serverLabel: 'Public',
    updatedAt: now,
    isManual: manual,
    seasonNumber: season,
    partNumber: part,
    startEpisode: manual ? 3 : null,
    labelOffset: id,
    episodeOffset: manual ? -2 : 12,
    numberingMode: manual ? 'season' : 'absolute',
    mappingEvidence: manual ? 'manual' : 'verifiedCatalogue',
  );
  final scoped = [
    binding(10, season: 1, manual: false),
    binding(20, season: 2),
    binding(21, season: 2, part: 1, manual: false),
    binding(22, season: 2, part: 2),
  ];
  final legacy = DanmakuSeriesBinding(
    seriesKey: 'Orbit',
    bangumiId: 99,
    bangumiTitle: 'Legacy',
    serverUrl: '',
    serverLabel: '',
    updatedAt: now,
  );
  final all = [...scoped, legacy];
  Future<File> profile(List<DanmakuSeriesBinding> rows) =>
      File(data.child('in.vela-profile')).writeAsString(
        VelaProfileBackup(
          schemaVersion: 1,
          exportedAtUtcIso: now.toIso8601String(),
          appVersion: '1.0.0',
          danmakuSeriesBindings: [for (final b in rows) b.toJson()],
        ).encodePrettyJson(),
      );
  VelaProfileBackupService service() =>
      VelaProfileBackupService(repository: db);
  Future<void> restart() async {
    await db.close();
    db = await SqliteLibraryRepository.open(data);
  }

  Future<void> check(List<DanmakuSeriesBinding> expected) async {
    final rows = await db.readSnapshot((v) => v.seriesBindings());
    expect(
      rows.map((b) => b.toJson()),
      unorderedEquals(expected.map((b) => b.toJson())),
    );
    final store = DiskDanmakuBindingStore(repository: db);
    await store.load();
    for (final b in expected) {
      expect(
        store
            .getSeries(
              b.seriesKey,
              seasonNumber: b.seasonNumber,
              partNumber: b.partNumber,
            )
            ?.toJson(),
        b.toJson(),
        reason: b.storageKey,
      );
    }
    await store.close();
  }

  Future<List<ChapterMove>> seed() async {
    final moves = <ChapterMove>[];
    await db.transaction((tx) async {
      await tx.putEndpoint(
        MediaSourceEndpoint(
          endpointId: 'local',
          displayName: 'Local',
          kind: MediaSourceKind.localFile,
          baseUri: temp.uri,
        ),
      );
      for (final key in ['orbit', 'other']) {
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: key,
            displayTitle: key,
            createdAt: now,
            updatedAt: now,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: key,
            episodeKey: 'ep1',
            title: key,
            updatedAt: now,
          ),
        );
        final source = SourceItemRef(
          endpointId: 'local',
          providerItemId: key,
          kind: MediaSourceKind.localFile,
          seriesCanonicalId: key,
          episodeKey: 'ep1',
          locator: data.child('$key.mkv'),
        );
        await tx.putSourceItem(source);
        moves.add((source: source, sort: moves.length + 1, chapter: key));
      }
    });
    return moves;
  }

  Future<bool> merge(List<ChapterMove> moves, {bool Function()? valid}) =>
      db.applyChapterGroup(
        moves: moves,
        season: 1,
        title: 'Orbit',
        original: 'Orbit',
        poster: null,
        subject: 501,
        valid: valid ?? () => true,
      );
  Future<void> inspect(void Function(Database) action) async {
    await db.close();
    final raw = sqlite3.open(data.child('library/vela.db'));
    try {
      action(raw);
    } finally {
      raw.close();
      db = await SqliteLibraryRepository.open(data);
    }
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vela-scoped-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await db.close();
      await temp.delete(recursive: true);
    });
  });

  test('real store, restart, profile round trip, v1 import, interrupted rollback and chapter merge', () async {
    final moves = await seed();
    final store = DiskDanmakuBindingStore(repository: db);
    for (final b in scoped) {
      await store.putSeries(b);
    }
    await store.close();
    await restart();
    await check(scoped);
    final file = File(data.child('out.vela-profile'));
    final exported = await service().exportToFile(file);
    expect(exported.success, isTrue, reason: exported.message);
    await db.transaction((tx) async {
      for (final b in scoped) {
        await tx.setSeriesBinding(b.storageKey, null);
      }
    });
    expect((await service().importFromFile(file)).success, isTrue);
    await check(scoped);
    expect(
      (await service().importFromFile(await profile([legacy]))).success,
      isTrue,
    );
    await check(all);

    final changes = [binding(77, season: 2), binding(78, season: 2, part: 3)];
    final interrupted = VelaProfileBackupService(
      repository: db,
      beforePhaseHook: (phase) {
        if (phase == 'after_sql_commit' || phase == 'during_rollback') {
          throw StateError(phase);
        }
      },
    );
    expect(
      (await interrupted.importFromFile(await profile(changes))).success,
      isFalse,
    );
    await check([...all.where((b) => b.bangumiId != 20), ...changes]);
    await restart();
    expect((await service().recoverPendingImport()).success, isTrue);
    expect(await db.readSnapshot((v) => v.pendingImport()), isNull);
    await check(all);
    expect(await merge(moves), isTrue);
    await restart();
    final target = (await db.readSnapshot((v) => v.series()))
        .single
        .canonicalId;
    expect(target, startsWith('local_series_arc_'));
    final expected = [
      for (final b in all)
        DanmakuSeriesBinding.fromJson({...b.toJson(), 'seriesKey': target})!,
    ];
    await check(expected);
    await inspect((raw) {
      expect(
        raw
            .select('SELECT series_key FROM danmaku_series_bindings')
            .map((r) => r['series_key']),
        unorderedEquals(expected.map((b) => b.storageKey)),
      );
    });
  });

  test(
    'automatic replacement clears the previous manual start in both stores',
    () async {
      final old = scoped.last;
      final replacement = binding(88, season: 2, part: 2, manual: false);
      await db.transaction((tx) => tx.setSeriesBinding(old.storageKey, old));
      final input = await profile([replacement]);
      expect((await service().importFromFile(input)).success, isTrue);
      await check([replacement]);
      final file = File(data.child('vela_danmaku_bindings.json'));
      await file.writeAsString(
        jsonEncode({
          'version': 1,
          'seriesBindings': [old.toJson()],
        }),
      );
      final files = VelaProfileBackupService(
        directory: Directory(data.rootPath),
      );
      expect((await files.importFromFile(input)).success, isTrue);
      expect(jsonDecode(await file.readAsString())['seriesBindings'], [
        replacement.toJson(),
      ]);
    },
  );

  test('reclassification protects a pre-existing target and retains only its conflicting donor', () async {
    final moves = await seed();
    final target = LocalMediaClassifier.forRoot(temp.path)
        .classifyFile(moves.first.source.locator!)
        .seriesCanonicalId;
    final existing = binding(89, key: target, season: 2);
    await db.transaction((tx) async {
      for (final b in scoped) {
        await tx.setSeriesBinding(b.storageKey, b);
      }
    });
    // The target itself still uses a pre-scope physical key.
    await inspect(
      (raw) => raw.execute('INSERT INTO danmaku_series_bindings VALUES (?,?)', [
        target,
        jsonEncode(existing.toJson()..remove('storageKey')),
      ]),
    );
    expect(await db.reclassifyLocalLibrary(force: true), isTrue);
    await restart();
    await check([
      existing,
      for (final b in scoped)
        if (b.storageKey == 'orbit::season=2::part=')
          b
        else
          DanmakuSeriesBinding.fromJson({...b.toJson(), 'seriesKey': target})!,
    ]);
  });

  test('file-only v1 import leaves all scoped rows distinct', () async {
    final file = File(data.child('vela_danmaku_bindings.json'));
    await file.writeAsString(
      jsonEncode({
        'version': 1,
        'seriesBindings': [for (final b in scoped) b.toJson()],
      }),
    );
    final files = VelaProfileBackupService(directory: Directory(data.rootPath));
    expect(
      (await files.importFromFile(await profile([legacy]))).success,
      isTrue,
    );
    expect(
      jsonDecode(await file.readAsString())['seriesBindings'],
      unorderedEquals(all.map((b) => b.toJson())),
    );
  });

  test(
    'legacy bare SQLite key with a scoped payload survives unscoped import',
    () async {
      await inspect(
        (raw) => raw.execute(
          'INSERT INTO danmaku_series_bindings VALUES (?,?)',
          ['orbit', jsonEncode(scoped.last.toJson())],
        ),
      );
      expect(
        (await service().importFromFile(await profile([legacy]))).success,
        isTrue,
      );
      await check([scoped.last, legacy]);
    },
  );

  test('chapter transaction rolls back and preserves a conflicting donor per scope', () async {
    final moves = await seed();
    final donor = binding(33, key: 'other', season: 2);
    await db.transaction((tx) async {
      for (final b in [...scoped, donor]) {
        await tx.setSeriesBinding(b.storageKey, b);
      }
    });
    var calls = 0;
    await expectLater(merge(moves, valid: () => ++calls < 3), throwsStateError);
    await check([...scoped, donor]);
    expect(await merge(moves), isTrue);
    final target = (await db.readSnapshot((v) => v.series()))
        .single
        .canonicalId;
    await check([
      for (final b in scoped)
        DanmakuSeriesBinding.fromJson({...b.toJson(), 'seriesKey': target})!,
      donor,
    ]);
  });
}
