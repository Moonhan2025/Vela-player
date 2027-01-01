import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/config/vela_profile_backup_service.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

const _hashA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _oldRevision = 'size:100:modified:1:changed:1';
const _newRevision = 'size:100:modified:2:changed:2';
const _confirmationDigest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

MediaEpisodeIdentity _identity({
  required String hash,
  String? seriesKey,
  int? episodeNumber,
  int? bangumiId,
}) => MediaEpisodeIdentity(
  episodeKey: 'md5-$hash',
  series: MediaIdentity(
    canonicalId: 'show s1',
    title: 'Show S1',
    bangumiId: bangumiId,
    seriesKey: seriesKey,
  ),
  episodeIndex: episodeNumber ?? 1,
  episodeNumber: episodeNumber,
  partialFileHash16Mb: hash,
);

RecentWatchEntry _entry({
  required String locator,
  required String hash,
  required String revision,
  required Duration position,
  int slot = 0,
  String? strongVersionKey,
}) => RecentWatchEntry(
  locator: locator,
  displayTitle: 'Show S1 - 05.mkv',
  episodeKey: 'md5-$hash',
  lastPosition: position,
  duration: const Duration(minutes: 24),
  lastOpenedAt: DateTime.utc(2026, 12, 1),
  lastSlot: slot,
  partialHash16Mb: hash,
  bangumiSubjectId: 21,
  seriesKey: 'Show S1',
  episodeNumber: 5,
  localFileRevision: revision,
  strongVersionKey: strongVersionKey,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late VelaDataDir data;
  late SqliteLibraryRepository db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela_revision_sqlite_');
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    await Directory(data.rootPath).create(recursive: true);
    db = await SqliteLibraryRepository.open(data);
  });

  tearDown(() async {
    try {
      await db.close();
    } catch (_) {}
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('sqlite partitions same locator revisions and preserves original id md5 breakpoint',
      () async {
    const locator = 'D:/Show/Show S1 - 05.mkv';
    await db.transaction((tx) async {
      await tx.putWatch(LibraryWatchRecord(
        recordId: 'legacy-record-id',
        locator: locator,
        episodeKey: 'md5-$_hashA',
        displayTitle: 'Show S1 - 05.mkv',
        lastOpenedAt: DateTime.utc(2026, 12, 1),
        lastPositionMs: 720000,
        durationMs: 1440000,
        metadata: const <String, Object?>{
          'md5': 'legacy-md5',
          'partialHash16Mb': _hashA,
          'lastSlot': 1,
          'seriesKey': 'Show S1',
          'episodeNumber': 5,
          'localFileRevision': _oldRevision,
          'strongVersionKey': 'strong-v1',
        },
      ));
    });

    final store = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await store.load();
    expect(store.entries, hasLength(1));
    expect(store.entries.single.localFileRevision, _oldRevision);
    expect(store.entries.single.strongVersionKey, 'strong-v1');

    await store.upsert(_entry(
      locator: locator,
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(seconds: 800),
      slot: 2,
      strongVersionKey: 'strong-v1',
    ));
    await store.upsert(_entry(
      locator: locator,
      hash: _hashA,
      revision: _newRevision,
      position: Duration.zero,
    ));
    await store.close();
    await db.close();
    db = await SqliteLibraryRepository.open(data);

    final rows = await db.readSnapshot((view) async => view.watchHistory());
    expect(rows, hasLength(2));
    final LibraryWatchRecord original = rows.firstWhere(
      (row) => row.recordId == 'legacy-record-id',
    );
    expect(original.metadata['md5'], 'legacy-md5');
    expect(original.metadata['localFileRevision'], _oldRevision);
    expect(original.metadata['strongVersionKey'], 'strong-v1');
    expect(original.lastPositionMs, 800000);
    expect(original.metadata['lastSlot'], 2);
    final LibraryWatchRecord replacement = rows.firstWhere(
      (row) => row.recordId != original.recordId,
    );
    expect(replacement.locator, locator);
    expect(replacement.metadata['localFileRevision'], _newRevision);
    expect(replacement.lastPositionMs, 0);

    final reopened = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await reopened.load();
    expect(reopened.entries, hasLength(2));
    final oldPartition = reopened.findByLocator(locator, fileRevision: _oldRevision);
    final newPartition = reopened.findByLocator(locator, fileRevision: _newRevision);
    expect(oldPartition?.lastPosition, const Duration(seconds: 800));
    expect(newPartition?.lastPosition, Duration.zero);
    final provider = LocalFileMediaSourceProvider(historyStore: reopened);
    expect(
      provider.resolveLocalPlaybackStart(
        MediaItem(
          id: 'old',
          providerId: 'local_file',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Show S1 - 05.mkv',
          locator: locator,
          episodeIdentity: _identity(hash: _hashA, seriesKey: 'Show S1', episodeNumber: 5, bangumiId: 21),
          metadata: const <String, String>{'localFileRevision': _oldRevision},
        ),
      ).startPosition,
      const Duration(seconds: 800),
    );
    expect(
      provider.resolveLocalPlaybackStart(
        MediaItem(
          id: 'new',
          providerId: 'local_file',
          kind: MediaSourceKind.localFile,
          displayTitle: 'Show S1 - 05.mkv',
          locator: locator,
          episodeIdentity: _identity(hash: _hashA, seriesKey: 'Show S1', episodeNumber: 5, bangumiId: 21),
          metadata: const <String, String>{'localFileRevision': _newRevision},
        ),
      ).startPosition,
      Duration.zero,
    );
  });

  test('sqlite restart persists same-version confirmation and breakdown', () async {
    const oldLocator = 'D:/WEB/Show S1 - 05.mkv';
    const newLocator = 'D:/BD/Show S1 - 05.mkv';
    final store = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await store.load();
    await store.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(minutes: 12),
      slot: 1,
    ));
    await store.upsert(_entry(
      locator: newLocator,
      hash: _hashA,
      revision: _newRevision,
      position: Duration.zero,
    ));
    await store.confirmSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      secondLocator: newLocator,
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
    );
    expect(
      store.findExactIdentityInheritance(
        _identity(hash: _hashA, seriesKey: 'Show S1', episodeNumber: 5, bangumiId: 21),
        queryLocator: newLocator,
        queryFileRevision: _newRevision,
      )?.entry.locator,
      oldLocator,
    );
    await store.close();
    await db.close();
    db = await SqliteLibraryRepository.open(data);

    final rows = await db.readSnapshot((view) async => view.watchHistory());
    expect(rows, hasLength(2));
    for (final row in rows) {
      final digests = row.metadata['versionConfirmationDigests'];
      expect(digests, isA<String>());
      expect(
        (digests! as String).split(',').every(
              (digest) => RegExp(r'^[a-f0-9]{64}$').hasMatch(digest),
            ),
        isTrue,
      );
    }
    final reopened = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await reopened.load();
    expect(
      reopened.isSameVersionConfirmed(
        firstLocator: oldLocator,
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        secondLocator: newLocator,
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
      ),
      isTrue,
    );
    expect(
      reopened.findExactIdentityInheritance(
        _identity(hash: _hashA, seriesKey: 'Show S1', episodeNumber: 5, bangumiId: 21),
        queryLocator: newLocator,
        queryFileRevision: _newRevision,
      )?.entry.locator,
      oldLocator,
    );
  });

  test('sqlite confirmation revocation persists and removing a version revokes it',
      () async {
    const oldLocator = 'D:/WEB/Show S1 - 05.mkv';
    const newLocator = 'D:/BD/Show S1 - 05.mkv';
    final store = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await store.load();
    await store.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(minutes: 12),
      slot: 1,
    ));
    await store.upsert(_entry(
      locator: newLocator,
      hash: _hashA,
      revision: _newRevision,
      position: Duration.zero,
    ));
    await store.confirmSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      secondLocator: newLocator,
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
    );
    expect(
      store.isSameVersionConfirmed(
        firstLocator: oldLocator,
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        secondLocator: newLocator,
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
      ),
      isTrue,
    );
    await store.revokeSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      secondLocator: newLocator,
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
    );
    expect(
      store.isSameVersionConfirmed(
        firstLocator: oldLocator,
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        secondLocator: newLocator,
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
      ),
      isFalse,
    );
    await store.close();
    await db.close();
    db = await SqliteLibraryRepository.open(data);

    final afterRevokeRows =
        await db.readSnapshot((view) async => view.watchHistory());
    expect(
      afterRevokeRows.every(
        (row) => !row.metadata.containsKey('versionConfirmationDigests'),
      ),
      isTrue,
    );
    final reopened = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await reopened.load();
    expect(
      reopened.isSameVersionConfirmed(
        firstLocator: oldLocator,
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        secondLocator: newLocator,
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
      ),
      isFalse,
    );
    await reopened.confirmSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      secondLocator: newLocator,
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
    );
    await reopened.remove(newLocator);
    await reopened.close();
    await db.close();
    db = await SqliteLibraryRepository.open(data);

    final afterDeleteRows =
        await db.readSnapshot((view) async => view.watchHistory());
    expect(afterDeleteRows, hasLength(1));
    expect(afterDeleteRows.single.locator, oldLocator);
    final finalStore = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await finalStore.load();
    expect(
      finalStore.isSameVersionConfirmed(
        firstLocator: oldLocator,
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        secondLocator: newLocator,
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
      ),
      isFalse,
    );
  });

  test('sqlite legacy single row keeps id and md5 when revision is attached',
      () async {
    const locator = 'D:/Show/Show S1 - 05.mkv';
    await db.transaction((tx) async {
      await tx.putWatch(LibraryWatchRecord(
        recordId: 'legacy-single-id',
        locator: locator,
        episodeKey: 'md5-$_hashA',
        displayTitle: 'Show S1 - 05.mkv',
        lastOpenedAt: DateTime.utc(2026, 12, 1),
        lastPositionMs: 720000,
        durationMs: 1440000,
        metadata: const <String, Object?>{
          'md5': 'legacy-single-md5',
          'partialHash16Mb': _hashA,
          'lastSlot': 1,
          'seriesKey': 'Show S1',
          'episodeNumber': 5,
        },
      ));
    });
    final store = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await store.load();
    expect(store.entries.single.localFileRevision, isNull);
    await store.upsert(_entry(
      locator: locator,
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(seconds: 900),
      slot: 2,
    ));
    await store.close();
    await db.close();
    db = await SqliteLibraryRepository.open(data);

    final rows = await db.readSnapshot((view) async => view.watchHistory());
    expect(rows, hasLength(1));
    expect(rows.single.recordId, 'legacy-single-id');
    expect(rows.single.metadata['md5'], 'legacy-single-md5');
    expect(rows.single.metadata['localFileRevision'], _oldRevision);
    expect(rows.single.lastPositionMs, 900000);
    expect(rows.single.metadata['lastSlot'], 2);
  });

  test('strict metadata validation rejects forged confirmation and path tokens',
      () {
    const digest =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    final valid = LibraryWatchRecord(
      recordId: 'valid-id',
      locator: 'D:/Show/Show S1 - 05.mkv',
      displayTitle: 'Show S1 - 05.mkv',
      lastOpenedAt: DateTime.utc(2026, 12, 1),
      lastPositionMs: 1000,
      durationMs: 2000,
      metadata: const <String, Object?>{
        'md5': 'legacy-md5',
        'localFileRevision': _oldRevision,
        'strongVersionKey': 'strong-v1',
        'versionConfirmationDigests': digest,
      },
    );
    expect(valid.metadata['localFileRevision'], _oldRevision);
    expect(valid.metadata['strongVersionKey'], 'strong-v1');
    expect(valid.metadata['versionConfirmationDigests'], digest);

    final forged = LibraryWatchRecord(
      recordId: 'forged-id',
      locator: 'D:/Show/Show S1 - 05.mkv',
      displayTitle: 'Show S1 - 05.mkv',
      lastOpenedAt: DateTime.utc(2026, 12, 1),
      lastPositionMs: 1000,
      durationMs: 2000,
      metadata: const <String, Object?>{
        'localFileRevision': 'D:/secret/file.mkv',
        'strongVersionKey': 'C:\\\\secret\\\\file.mkv',
        'versionConfirmationDigests': 'D:/secret/confirm',
        'unknownConfirmation': 'trusted',
        'versionConfirmationDigest': digest,
      },
    );
    expect(forged.metadata, isEmpty);

    final invalidDigest = LibraryWatchRecord(
      recordId: 'invalid-digest-id',
      locator: 'D:/Show/Show S1 - 05.mkv',
      displayTitle: 'Show S1 - 05.mkv',
      lastOpenedAt: DateTime.utc(2026, 12, 1),
      lastPositionMs: 1000,
      durationMs: 2000,
      metadata: const <String, Object?>{
        'versionConfirmationDigests': '$digest,$digest',
      },
    );
    expect(invalidDigest.metadata, isEmpty);
  });

  test('confirmation rejects cross-domain sides and different chapter scopes',
      () async {
    final store = LocalWatchHistoryStore(persistToDisk: false);
    await store.upsert(_entry(
      locator: 'D:/WEB/Show S1 - 05.mkv',
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(minutes: 12),
    ));
    final identity = _identity(
      hash: _hashA,
      seriesKey: 'Show S1',
      episodeNumber: 5,
      bangumiId: 21,
    );
    final scope = store.chapterScopeFor(identity);
    await store.confirmSameVersion(
      firstLocator: 'D:/WEB/Show S1 - 05.mkv',
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      firstChapterScope: scope,
      secondLocator: 'https://cdn.example.test/show/ep5.mkv',
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
      secondChapterScope: scope,
    );
    expect(
      store.isSameVersionConfirmed(
        firstLocator: 'D:/WEB/Show S1 - 05.mkv',
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        firstChapterScope: scope,
        secondLocator: 'https://cdn.example.test/show/ep5.mkv',
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
        secondChapterScope: scope,
      ),
      isFalse,
    );
    await store.confirmSameVersion(
      firstLocator: 'D:/WEB/Show S1 - 05.mkv',
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      firstChapterScope: scope,
      secondLocator: 'D:/BD/Show S2 - 05.mkv',
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
      secondChapterScope: 'series:show s2:ep:5',
    );
    expect(
      store.isSameVersionConfirmed(
        firstLocator: 'D:/WEB/Show S1 - 05.mkv',
        firstFileRevision: _oldRevision,
        firstPartialHash16Mb: _hashA,
        firstChapterScope: scope,
        secondLocator: 'D:/BD/Show S2 - 05.mkv',
        secondFileRevision: _newRevision,
        secondPartialHash16Mb: _hashA,
        secondChapterScope: 'series:show s2:ep:5',
      ),
      isFalse,
    );
  });

  test('profile export strips local revision evidence and forged import cannot claim trust',
      () async {
    const oldLocator = 'D:/WEB/Show S1 - 05.mkv';
    const newLocator = 'D:/BD/Show S1 - 05.mkv';
    final store = LocalWatchHistoryStore(repository: db, persistToDisk: false);
    await store.load();
    await store.upsert(_entry(
      locator: oldLocator,
      hash: _hashA,
      revision: _oldRevision,
      position: const Duration(minutes: 12),
      slot: 1,
      strongVersionKey: 'strong-v1',
    ));
    await store.upsert(_entry(
      locator: newLocator,
      hash: _hashA,
      revision: _newRevision,
      position: Duration.zero,
    ));
    await store.confirmSameVersion(
      firstLocator: oldLocator,
      firstFileRevision: _oldRevision,
      firstPartialHash16Mb: _hashA,
      secondLocator: newLocator,
      secondFileRevision: _newRevision,
      secondPartialHash16Mb: _hashA,
    );
    await store.close();

    final service = VelaProfileBackupService(
      directory: Directory(data.rootPath),
      repository: db,
    );
    final exportFile = File('${dir.path}/out.vela-profile');
    final export = await service.exportToFile(exportFile);
    expect(export.success, isTrue, reason: export.message);
    final raw = await exportFile.readAsString();
    expect(raw, isNot(contains('localFileRevision')));
    expect(raw, isNot(contains('strongVersionKey')));
    expect(raw, isNot(contains('versionConfirmationDigests')));
    expect(raw, isNot(contains(_oldRevision)));
    expect(raw, isNot(contains(_newRevision)));
    expect(VelaProfileBackup.scanForbiddenSecretsOrPaths(raw), isEmpty);

    final sanitized = VelaProfileBackup.sanitized(
      exportedAtUtcIso: '2026-12-12T00:00:00Z',
      appVersion: '1.1.0',
      recentWatch: const <Map<String, Object?>>[
        <String, Object?>{
          'displayTitle': 'Show S1 - 05.mkv',
          'lastPositionMs': 1,
          'lastOpenedAt': '2026-12-12T00:00:00Z',
          'localFileRevision': _oldRevision,
          'strongVersionKey': 'forged-strong',
          'versionConfirmationDigests': _confirmationDigest,
        },
      ],
    );
    final portable = sanitized.recentWatch.single;
    expect(portable.containsKey('localFileRevision'), isFalse);
    expect(portable.containsKey('strongVersionKey'), isFalse);
    expect(portable.containsKey('versionConfirmationDigests'), isFalse);
    expect(
      VelaProfileBackup.decodeAndValidate(
        '{"format":"vela-profile","schemaVersion":2,'
        '"exportedAtUtcIso":"2026-12-12T00:00:00Z","appVersion":"1.1.0",'
        '"recentWatch":[{"displayTitle":"Show","lastPositionMs":1,'
        '"localFileRevision":"$_oldRevision",'
        '"versionConfirmationDigests":"$_confirmationDigest"}]}',
      ).isValid,
      isFalse,
    );
  });
}
