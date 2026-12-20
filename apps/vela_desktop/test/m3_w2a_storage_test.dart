import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/file_offline_danmaku_archive.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

void main() {
  late Directory tempDir;
  late VelaDataDir dataDir;
  late String dbPath;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vela-m3-w2a-');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });
    dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
    dbPath = dataDir.child(p.join('library', 'vela.db'));
    await File(dbPath).parent.create(recursive: true);
  });

  group('SQLite Schema v2 -> v3 migration & journal upgrade', () {
    test('migrates v2 database preserving offline index and import journal rows', () async {
      const sha =
          'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final profileJson = const VelaProfileBackup(
        exportedAtUtcIso: '2026-12-14T00:00:00Z',
        appVersion: '1.0.0',
      ).encodePrettyJson();

      final before = sqlite3.open(dbPath);
      try {
        before.execute(_v2Schema);
        before.execute(
          "INSERT INTO offline_danmaku_index VALUES ('bgm:1','ep01','danmu_api',?,128,'2026-12-01T00:00:00.000Z')",
          [sha],
        );
        before.execute(
          "INSERT INTO profile_import_journal VALUES (1,'op-v2',?,'applied')",
          [profileJson],
        );
      } finally {
        before.close();
      }

      final repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(repo.close);

      expect(repo, isA<LibraryM3Repository>());
      expect(repo.schemaVersion, 3);
      expect(repo.deferredUpgradeReasons, contains(profileImportJournalReason));
      expect(repo.preUpgradeSnapshotPath, isNotNull);
      await repo.readM3Snapshot((view) async {
        final entries = await view.allOfflineIndexEntries();
        expect(entries, hasLength(1));
        final e = entries.single;
        expect(e.episode, const DanmakuBindingKey(mediaCanonicalId: 'bgm:1', episodeKey: 'ep01'));
        expect(e.sourceId, 'danmu_api');
        expect(e.sha256, sha);
        expect(e.byteCount, 128);
        expect(e.archivedAt, DateTime.utc(2026, 12, 1));
        expect(e.bodyVersion, 1);
        expect(e.encoding, OfflineDanmakuBodyEncoding.raw);
        expect(e.lastAccessedAt, isNull);
        expect(e.validatedAt, isNull);
        expect(e.commentCount, 0);
        expect(e.providerKey, '');
        expect(e.bindingFingerprint, '');

        final pending = await view.pendingImport();
        expect(pending, isNotNull);
        expect(pending!.operationId, 'op-v2');
        expect(pending.phase, LibraryImportPhase.applied);
        expect(await view.pendingImportRollbackSnapshot('op-v2'), isNull);
      });

      await repo.transaction((tx) => tx.finishImport('op-v2'));
      await repo.ensureCurrentSchema();
      expect(repo.schemaVersion, 4);
      expect(repo.preUpgradeSnapshotPath, isNotNull);
      await repo.close();

      final after = sqlite3.open(dbPath);
      try {
        expect(after.userVersion, 4);
        final indexes = after
            .select("SELECT name FROM sqlite_schema WHERE type='index' AND tbl_name='offline_danmaku_index'")
            .map((r) => r['name'])
            .toList();
        expect(indexes, contains('offline_lru'));
      } finally {
        after.close();
      }
    });

    test('v2 -> v3 collision rolls back atomically without quarantining v2', () async {
      final before = sqlite3.open(dbPath);
      try {
        before.execute(_v2Schema);
        before.execute(
          "INSERT INTO offline_danmaku_index VALUES ('bgm:1','ep01','src','bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',10,'2026-12-01T00:00:00Z')",
        );
        // Cause a collision late in _upgradeToV3 (after ALTER TABLE statements).
        before.execute('CREATE INDEX offline_lru ON offline_danmaku_index(archived_at)');
      } finally {
        before.close();
      }

      await expectLater(
        SqliteLibraryRepository.open(dataDir),
        throwsA(isA<LibrarySqliteFailure>()),
      );

      final check = sqlite3.open(dbPath);
      try {
        expect(check.userVersion, 2);
        expect(check.select('PRAGMA table_info(offline_danmaku_index)'), hasLength(6));
        expect(check.select('PRAGMA table_info(profile_import_journal)'), hasLength(4));
        check.execute('DROP INDEX offline_lru');
      } finally {
        check.close();
      }

      final recovered = await SqliteLibraryRepository.open(dataDir);
      addTearDown(recovered.close);
      expect(recovered.recovery, isNull);
      final entries = await recovered.readM3Snapshot((v) => v.allOfflineIndexEntries());
      expect(entries, hasLength(1));
    });

    test('verifyLibrary rejects < 0 and > 4 and accepts read-only v4 probe', () async {
      final repo = await SqliteLibraryRepository.open(dataDir);
      await repo.close();

      final roDb = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      try {
        verifyLibrary(roDb);
        expect(
          () => initializeLibrarySchema(roDb),
          throwsA(isA<SqliteException>().having((e) => e.resultCode, 'code', 8)),
        );
      } finally {
        roDb.close();
      }

      final rwDb = sqlite3.open(dbPath);
      try {
        rwDb.execute('PRAGMA user_version = 5');
      } finally {
        rwDb.close();
      }

      await expectLater(
        SqliteLibraryRepository.open(dataDir),
        throwsA(isA<UnsupportedLibrarySchema>().having((e) => e.version, 'version', 5)),
      );
    });
  });

  group('LibraryM3Repository contracts', () {
    late SqliteLibraryRepository repo;

    setUp(() async {
      repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(() => repo.close());
    });

    test('allPreferences returns batch map of all series_preferences', () async {
      await repo.m3Transaction((tx) async {
        await tx.setPreference(
          'bgm:1',
          const SeriesPreference(slotRef: '001', danmakuEnabled: true, danmakuOffsetMs: -500),
        );
        await tx.setPreference(
          'bgm:2',
          const SeriesPreference(slotRef: 'custom:rife', audioLanguage: 'ja'),
        );
      });

      final all = await repo.readM3Snapshot((v) => v.allPreferences());
      expect(all.keys, unorderedEquals(['bgm:1', 'bgm:2']));
      expect(all['bgm:1']!.slotRef, '001');
      expect(all['bgm:1']!.danmakuOffsetMs, -500);
      expect(all['bgm:2']!.slotRef, 'custom:rife');
      expect(all['bgm:2']!.audioLanguage, 'ja');
    });

    test('touchOfflineIndex updates only lastAccessedAt and never extends validatedAt or archivedAt', () async {
      const sha =
          'cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc';
      final archivedAt = DateTime.utc(2026, 12, 1);
      final validatedAt = DateTime.utc(2026, 12, 2);
      final touchedAt = DateTime.utc(2026, 12, 14, 10, 30);

      final entry = OfflineDanmakuIndexEntry(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'BGM:42', episodeKey: 'ep01'),
        sourceId: 'danmu_api',
        sha256: sha,
        byteCount: 256,
        archivedAt: archivedAt,
        bodyVersion: 2,
        encoding: OfflineDanmakuBodyEncoding.gzip,
        validatedAt: validatedAt,
        commentCount: 42,
        providerKey: 'bilibili',
        bindingFingerprint: 'fp:abc',
      );

      await repo.m3Transaction((tx) => tx.putOfflineIndex(entry));

      // Verify chunked >300 targets also work cleanly while touching our target.
      final targets = <({DanmakuBindingKey episode, String sourceId})>[
        for (var i = 0; i < 310; i++)
          (
            episode: DanmakuBindingKey(mediaCanonicalId: 'bgm:missing', episodeKey: 'e$i'),
            sourceId: 's',
          ),
        (
          episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:42', episodeKey: 'ep01'),
          sourceId: 'danmu_api',
        ),
      ];
      await repo.m3Transaction((tx) => tx.touchOfflineIndex(targets, touchedAt));

      final loaded = (await repo.readM3Snapshot((v) => v.allOfflineIndexEntries())).single;
      expect(loaded.lastAccessedAt, touchedAt);
      expect(loaded.archivedAt, archivedAt);
      expect(loaded.validatedAt, validatedAt);
      expect(loaded.isStaleAt(touchedAt), isTrue);
      expect(loaded.bodyVersion, 2);
      expect(loaded.encoding, OfflineDanmakuBodyEncoding.gzip);
      expect(loaded.commentCount, 42);
      expect(loaded.providerKey, 'bilibili');
      expect(loaded.bindingFingerprint, 'fp:abc');
    });

    test('clearOfflineIndex respects protectedSha256 case-insensitively and returns deleted count', () async {
      const shaKeep =
          '1111111111111111111111111111111111111111111111111111111111111111';
      const shaDrop =
          '2222222222222222222222222222222222222222222222222222222222222222';
      final t = DateTime.utc(2026, 12, 14);

      await repo.m3Transaction((tx) async {
        await tx.putOfflineIndex(OfflineDanmakuIndexEntry(
          episode: const DanmakuBindingKey(mediaCanonicalId: 'a', episodeKey: '1'),
          sourceId: 's1', sha256: shaKeep, byteCount: 10, archivedAt: t,
        ));
        await tx.putOfflineIndex(OfflineDanmakuIndexEntry(
          episode: const DanmakuBindingKey(mediaCanonicalId: 'a', episodeKey: '2'),
          sourceId: 's1', sha256: shaDrop, byteCount: 20, archivedAt: t,
        ));
        await tx.putOfflineIndex(OfflineDanmakuIndexEntry(
          episode: const DanmakuBindingKey(mediaCanonicalId: 'a', episodeKey: '3'),
          sourceId: 's1', sha256: shaDrop, byteCount: 20, archivedAt: t,
        ));
      });

      final deleted = await repo.m3Transaction(
        (tx) => tx.clearOfflineIndex(protectedSha256: {shaKeep.toUpperCase()}),
      );
      expect(deleted, 2);
      final remaining = await repo.readM3Snapshot((v) => v.allOfflineIndexEntries());
      expect(remaining.single.sha256, shaKeep);
    });

    test('five-phase import journal transitions and preserves rollbackSnapshotJson', () async {
      const profile = VelaProfileBackup(
        exportedAtUtcIso: '2026-12-14T00:00:00Z',
        appVersion: '1.0.0',
      );
      const snapshotJson = '{"settings":{"v":1},"files":["a.json"]}';

      await repo.m3Transaction((tx) async {
        await tx.prepareImport('op-m3', profile);
        expect(await tx.pendingImportRollbackSnapshot('op-m3'), isNull);
        await tx.updateImportPhase(
          'op-m3',
          LibraryImportPhase.applying,
          rollbackSnapshotJson: snapshotJson,
        );
      });

      // Reopen DB to verify persistence across process/isolate restart.
      await repo.close();
      repo = await SqliteLibraryRepository.open(dataDir);

      await repo.m3Transaction((tx) async {
        final pending = await tx.pendingImport();
        expect(pending!.operationId, 'op-m3');
        expect(pending.phase, LibraryImportPhase.applying);
        expect(await tx.pendingImportRollbackSnapshot('op-m3'), snapshotJson);

        // Transition to applied without re-passing snapshot must preserve it.
        await tx.updateImportPhase('op-m3', LibraryImportPhase.applied);
        expect(await tx.pendingImportRollbackSnapshot('op-m3'), snapshotJson);

        await tx.updateImportPhase('op-m3', LibraryImportPhase.rollingBack);
        expect((await tx.pendingImport())!.phase, LibraryImportPhase.rollingBack);
        expect(await tx.pendingImportRollbackSnapshot('op-m3'), snapshotJson);

        await tx.updateImportPhase('op-m3', LibraryImportPhase.committed);
        expect((await tx.pendingImport())!.phase, LibraryImportPhase.committed);

        await expectLater(
          tx.updateImportPhase('missing-op', LibraryImportPhase.committed),
          throwsStateError,
        );
        await tx.finishImport('op-m3');
        expect(await tx.pendingImport(), isNull);
        expect(await tx.pendingImportRollbackSnapshot('op-m3'), isNull);
      });
    });
  });

  group('FileOfflineDanmakuArchive M3 management & gzip safety', () {
    late SqliteLibraryRepository repo;
    late FileOfflineDanmakuArchive archive;

    setUp(() async {
      repo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(repo.close);
      archive = FileOfflineDanmakuArchive(repo);
    });

    File binFile(String hash) =>
        File(dataDir.child(p.join('danmaku_archive', hash.substring(0, 2), '$hash.bin')));

    test('writeCompressed computes SHA-256 on disk bytes and reads both gzip & raw', () async {
      final rawPayload = Uint8List.fromList(utf8.encode(List.filled(200, '{"text":"弹幕测试"}').join('\n')));
      final epGzip = const DanmakuBindingKey(mediaCanonicalId: 'bgm:1', episodeKey: 'ep1');
      final epRaw = const DanmakuBindingKey(mediaCanonicalId: 'bgm:1', episodeKey: 'ep2');
      final now = DateTime.utc(2026, 12, 14);

      final gzipEntry = await archive.writeCompressed(
        episode: epGzip,
        sourceId: 'danmu_api',
        rawBody: rawPayload,
        archivedAt: now,
        commentCount: 200,
        providerKey: 'bilibili',
        bindingFingerprint: 'fp:1',
      );
      expect(gzipEntry.encoding, OfflineDanmakuBodyEncoding.gzip);
      expect(gzipEntry.byteCount, lessThan(rawPayload.length));
      final diskBytes = await binFile(gzipEntry.sha256).readAsBytes();
      expect(diskBytes.length, gzipEntry.byteCount);
      expect(sha256.convert(diskBytes).toString(), gzipEntry.sha256);

      // Raw read returns verified compressed on-disk bytes; readDecompressed returns rawPayload.
      expect(await archive.read(gzipEntry), diskBytes);
      expect(await archive.readDecompressed(gzipEntry), rawPayload);

      final rawEntry = await archive.writeCompressed(
        episode: epRaw,
        sourceId: 'danmu_api',
        rawBody: rawPayload,
        archivedAt: now,
        encoding: OfflineDanmakuBodyEncoding.raw,
        commentCount: 200,
      );
      expect(rawEntry.encoding, OfflineDanmakuBodyEncoding.raw);
      expect(rawEntry.byteCount, rawPayload.length);
      expect(await archive.read(rawEntry), rawPayload);
      expect(await archive.readDecompressed(rawEntry), rawPayload);
    });

    test('corrupted, truncated, and gzip-bomb payloads return null without throwing', () async {
      const ep = DanmakuBindingKey(mediaCanonicalId: 'bgm:bomb', episodeKey: 'ep1');
      final now = DateTime.utc(2026, 12, 14);

      // 1. Corrupted gzip payload with matching SHA-256 & byteCount.
      final badGzip = Uint8List.fromList([0x1f, 0x8b, 0x08, 0x00, 0xff, 0xff, 0x00]);
      final corruptEntry = OfflineDanmakuIndexEntry(
        episode: ep,
        sourceId: 'corrupt',
        sha256: sha256.convert(badGzip).toString(),
        byteCount: badGzip.length,
        archivedAt: now,
        encoding: OfflineDanmakuBodyEncoding.gzip,
      );
      await archive.write(corruptEntry, badGzip);
      expect(await archive.read(corruptEntry), badGzip);
      expect(await archive.readDecompressed(corruptEntry), isNull);

      // 2. Truncated gzip payload (first half of valid gzip stream + trailer-cut stream).
      final validCompressed = Uint8List.fromList(gzip.encode(utf8.encode('hello' * 500)));
      final truncated = Uint8List.sublistView(validCompressed, 0, validCompressed.length ~/ 2);
      final truncEntry = OfflineDanmakuIndexEntry(
        episode: ep,
        sourceId: 'truncated',
        sha256: sha256.convert(truncated).toString(),
        byteCount: truncated.length,
        archivedAt: now,
        encoding: OfflineDanmakuBodyEncoding.gzip,
      );
      await archive.write(truncEntry, truncated);
      expect(await archive.readDecompressed(truncEntry), isNull);

      final largeCompressed = Uint8List.fromList(
        gzip.encode(List.generate(32768, (i) => (i * 31) & 0xff)),
      );
      final trailerCut = Uint8List.sublistView(largeCompressed, 0, largeCompressed.length - 4);
      final trailerCutEntry = OfflineDanmakuIndexEntry(
        episode: ep,
        sourceId: 'trailer-cut',
        sha256: sha256.convert(trailerCut).toString(),
        byteCount: trailerCut.length,
        archivedAt: now,
        encoding: OfflineDanmakuBodyEncoding.gzip,
      );
      await archive.write(trailerCutEntry, trailerCut);
      expect(await archive.readDecompressed(trailerCutEntry), isNull);

      // 3. Gzip bomb exceeding default 32 MiB decompressed limit while compressed body is small (~33 KiB).
      final bombRaw = Uint8List(33 * 1024 * 1024);
      final bombCompressed = Uint8List.fromList(gzip.encode(bombRaw));
      expect(bombCompressed.length, lessThan(200 * 1024));
      final bombEntry = OfflineDanmakuIndexEntry(
        episode: ep,
        sourceId: 'bomb',
        sha256: sha256.convert(bombCompressed).toString(),
        byteCount: bombCompressed.length,
        archivedAt: now,
        encoding: OfflineDanmakuBodyEncoding.gzip,
      );
      await archive.write(bombEntry, bombCompressed);
      expect(await archive.readDecompressed(bombEntry), isNull);

      // 4. Tight per-instance limits: comment count, single comment length, and compressed cap.
      final tightArchive = FileOfflineDanmakuArchive(
        repo,
        maxCompressedBodyBytes: 64,
        maxDecompressedBodyBytes: 128,
        maxCommentCount: 5,
        maxSingleCommentLength: 10,
      );
      expect(tightArchive.isWithinCommentBatchLimits(['short', 'ok']), isTrue);
      expect(tightArchive.isWithinCommentBatchLimits(['01234567890']), isFalse);
      expect(tightArchive.isWithinCommentBatchLimits(List.filled(6, 'a')), isFalse);
      await expectLater(
        tightArchive.writeCompressed(
          episode: ep,
          sourceId: 'too-many',
          rawBody: Uint8List.fromList([1, 2, 3]),
          archivedAt: now,
          commentCount: 6,
        ),
        throwsArgumentError,
      );
      await expectLater(
        tightArchive.writeCompressed(
          episode: ep,
          sourceId: 'too-big',
          rawBody: Uint8List(256),
          archivedAt: now,
        ),
        throwsArgumentError,
      );
    });

    test('stats deduplicates physical bytes by unique SHA-256 and counts total comments', () async {
      final sharedBody = Uint8List.fromList(List.generate(500, (i) => i % 251));
      final uniqueBody = Uint8List.fromList(List.generate(300, (i) => (i * 7) % 251));
      final t = DateTime.utc(2026, 12, 14);

      final e1 = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:1', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: sharedBody,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
        commentCount: 100,
      );
      await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:1', episodeKey: 'ep2'),
        sourceId: 'src',
        rawBody: sharedBody,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
        commentCount: 150,
      );
      final e3 = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:2', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: uniqueBody,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
        commentCount: 50,
      );

      final s = await archive.stats(maxBytes: 2048);
      expect(s.uniqueBodyCount, 2);
      expect(s.indexEntryCount, 3);
      expect(s.uniquePhysicalBytes, e1.byteCount + e3.byteCount);
      expect(s.totalCommentCount, 300);
      expect(s.maxBytes, 2048);
    });

    test('evictToLimit evicts LRU to 90%, protects active SHA, and preserves shared-hash files', () async {
      Uint8List payload(int seed, int length) =>
          Uint8List.fromList(List.generate(length, (i) => (seed + i) & 0xff));

      final t0 = DateTime.utc(2026, 12, 1);
      final t1 = DateTime.utc(2026, 12, 2);
      final t2 = DateTime.utc(2026, 12, 3);
      final t3 = DateTime.utc(2026, 12, 4);
      final t4 = DateTime.utc(2026, 12, 5);

      // 4 distinct bodies of 1000 bytes each => 4000 bytes total.
      // Protected oldest (t0), unprotected oldest (t1), shared (t2 + t4), newest (t3).
      final protectedEntry = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:p', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: payload(1, 1000),
        archivedAt: t0,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      final oldestUnprotected = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:u1', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: payload(2, 1000),
        archivedAt: t1,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:shared', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: payload(3, 1000),
        archivedAt: t2,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      final sharedNewRef = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:shared', episodeKey: 'ep2'),
        sourceId: 'src',
        rawBody: payload(3, 1000),
        archivedAt: t0, // Older archivedAt, but touched later at t4!
        lastAccessedAt: t4,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      final newest = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:u2', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: payload(4, 1000),
        archivedAt: t3,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );

      // Touch newest from t3 -> t4? No, keep newest at t3, touch protected at t0 so it's the oldest.
      // Max 2500 -> target 90% = 2250. Current = 4000.
      // 1. protectedEntry (t0) is skipped (protected!).
      // 2. oldestUnprotected (t1) is evicted -> uniquePhysicalBytes = 3000 > 2250.
      // 3. sharedOldRef (t2) is evicted -> sharedNewRef still holds sha, so uniquePhysicalBytes = 3000 > 2250.
      // 4. newest (t3) is evicted -> uniquePhysicalBytes = 2000 <= 2250 -> STOP!
      final evicted = await archive.evictToLimit(
        maxBytes: 2500,
        protectedSha256: {protectedEntry.sha256.toUpperCase()},
        targetFillRatio: 0.90,
      );
      expect(evicted, 3);

      expect(await binFile(protectedEntry.sha256).exists(), isTrue);
      expect(await binFile(sharedNewRef.sha256).exists(), isTrue);
      expect(await binFile(oldestUnprotected.sha256).exists(), isFalse);
      expect(await binFile(newest.sha256).exists(), isFalse);

      final remaining = await archive.listAllEntries();
      expect(
        remaining.map((e) => e.episode),
        unorderedEquals([protectedEntry.episode, sharedNewRef.episode]),
      );
      expect(await archive.readDecompressed(sharedNewRef), payload(3, 1000));
      expect(await archive.readDecompressed(protectedEntry), payload(1, 1000));

      // No-op when already <= maxBytes.
      expect(await archive.evictToLimit(maxBytes: 2500), 0);
    });

    test('clearAll protects active hashes and serializes cleanly with concurrent writes', () async {
      final bodyA = Uint8List.fromList(utf8.encode('body-A'));
      final bodyB = Uint8List.fromList(utf8.encode('body-B'));
      final t = DateTime.utc(2026, 12, 14);

      final a = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:a', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: bodyA,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      final b = await archive.writeCompressed(
        episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:b', episodeKey: 'ep1'),
        sourceId: 'src',
        rawBody: bodyB,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );

      // Replacing (a.episode, a.sourceId) with bodyB cleans up old bodyA.bin.
      final aReplaced = await archive.writeCompressed(
        episode: a.episode,
        sourceId: a.sourceId,
        rawBody: bodyB,
        archivedAt: t,
        encoding: OfflineDanmakuBodyEncoding.raw,
      );
      expect(await binFile(a.sha256).exists(), isFalse);
      expect(await binFile(aReplaced.sha256).exists(), isTrue);

      // Concurrent clearAll (protecting bodyB) racing with write from a second handle.
      final secondRepo = await SqliteLibraryRepository.open(dataDir);
      addTearDown(secondRepo.close);
      final secondArchive = FileOfflineDanmakuArchive(secondRepo);

      final bodyC = Uint8List.fromList(utf8.encode('body-C'));
      late OfflineDanmakuIndexEntry cEntry;
      await Future.wait([
        archive.clearAll(protectedSha256: {b.sha256}),
        () async {
          cEntry = await secondArchive.writeCompressed(
            episode: const DanmakuBindingKey(mediaCanonicalId: 'bgm:c', episodeKey: 'ep1'),
            sourceId: 'src',
            rawBody: bodyC,
            archivedAt: t,
            encoding: OfflineDanmakuBodyEncoding.raw,
          );
        }(),
      ]);

      expect(await binFile(b.sha256).exists(), isTrue);
      expect(await archive.readDecompressed(b), bodyB);
      // Depending on lock order, either C was written after clearAll (exists & readable)
      // or before clearAll (cleared from both index and disk). Never half-deleted!
      final listedC = await archive.list(cEntry.episode);
      expect(await binFile(cEntry.sha256).exists(), listedC.isNotEmpty);

      // Full clearAll removes everything except .archive.lock.
      await archive.clearAll();
      expect(await archive.listAllEntries(), isEmpty);
      expect(await binFile(b.sha256).exists(), isFalse);
      expect(await File(dataDir.child(p.join('danmaku_archive', '.archive.lock'))).exists(), isTrue);
    });
  });
}

const _v2Schema = '''
CREATE TABLE library_series(
  canonical_id TEXT PRIMARY KEY, display_title TEXT NOT NULL,
  original_title TEXT, cover_uri TEXT, external_ids TEXT NOT NULL,
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
) STRICT;
CREATE TABLE library_episodes(
  series_id TEXT REFERENCES library_series(canonical_id), episode_key TEXT,
  title TEXT NOT NULL, episode_number INTEGER, position_ms INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL, completed INTEGER NOT NULL, updated_at TEXT NOT NULL,
  season_number INTEGER, watched_ms INTEGER, last_watched_at TEXT,
  revision INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY(series_id, episode_key)
) STRICT;
CREATE TABLE media_source_endpoints(
  endpoint_id TEXT PRIMARY KEY, kind TEXT NOT NULL, display_name TEXT NOT NULL,
  base_uri TEXT NOT NULL, read_only INTEGER NOT NULL, supports_search INTEGER NOT NULL,
  supports_browse INTEGER NOT NULL, credential_ref TEXT,
  protocol TEXT, enabled INTEGER NOT NULL DEFAULT 1, last_scanned_at TEXT
) STRICT;
CREATE TABLE source_items(
  endpoint_id TEXT REFERENCES media_source_endpoints(endpoint_id) ON DELETE CASCADE,
  provider_item_id TEXT, kind TEXT NOT NULL, locator TEXT, series_id TEXT, episode_key TEXT,
  last_seen_scan_id TEXT,
  PRIMARY KEY(endpoint_id, provider_item_id)
) STRICT;
CREATE TABLE source_item_facts(
  endpoint_id TEXT, provider_item_id TEXT, availability TEXT NOT NULL,
  container TEXT, video_width INTEGER, video_height INTEGER, bitrate_bps INTEGER,
  resolution_hint TEXT, file_size_bytes INTEGER, modified_at TEXT, etag TEXT,
  direct_play INTEGER, season_number INTEGER, episode_number INTEGER,
  subtitles TEXT NOT NULL DEFAULT '[]' CHECK(json_valid(subtitles)),
  PRIMARY KEY(endpoint_id, provider_item_id)
) STRICT;
CREATE TABLE identity_evidence(
  evidence_id TEXT PRIMARY KEY, endpoint_id TEXT NOT NULL, provider_item_id TEXT NOT NULL,
  origin TEXT NOT NULL, observed_at TEXT NOT NULL, episode TEXT NOT NULL,
  directory_hint TEXT, season_number INTEGER, is_special INTEGER NOT NULL
) STRICT;
CREATE TABLE identity_overrides(
  override_id TEXT PRIMARY KEY, sequence INTEGER NOT NULL UNIQUE, kind TEXT NOT NULL,
  from_id TEXT NOT NULL, to_id TEXT NOT NULL, created_at TEXT NOT NULL,
  endpoint_id TEXT, provider_item_id TEXT, reverted_at TEXT
) STRICT;
CREATE TABLE watch_history(
  record_id TEXT PRIMARY KEY, endpoint_id TEXT, provider_item_id TEXT,
  series_id TEXT, opened_us INTEGER NOT NULL, history TEXT NOT NULL
) STRICT;
CREATE TABLE pending_watch(
  record_id TEXT PRIMARY KEY, series_id TEXT, history TEXT NOT NULL,
  status TEXT NOT NULL, endpoint_id TEXT, provider_item_id TEXT
) STRICT;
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
CREATE TABLE pending_playback_reports(
  report_key TEXT PRIMARY KEY, endpoint_id TEXT NOT NULL, provider_item_id TEXT NOT NULL,
  series_id TEXT NOT NULL, episode_key TEXT NOT NULL, event TEXT NOT NULL,
  position_ms INTEGER NOT NULL, duration_ms INTEGER NOT NULL,
  played INTEGER NOT NULL, paused INTEGER NOT NULL,
  revision INTEGER NOT NULL CHECK(revision > 0),
  created_at TEXT NOT NULL, updated_at TEXT NOT NULL
) STRICT;
PRAGMA user_version = 2;
''';
