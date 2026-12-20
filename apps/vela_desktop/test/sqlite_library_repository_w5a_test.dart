import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/storage/vela_sqlite_schema.dart';

void main() {
  late Directory dir;
  late VelaDataDir data;
  late SqliteLibraryRepository db;
  final now = DateTime.utc(2026, 12, 13);
  const key = (endpointId: 'nas', providerItemId: 'x::1');
  final series = LibrarySeriesRecord(canonicalId: 's', displayTitle: 'S',
      externalIds: {'a': 'b'}, createdAt: now, updatedAt: now);
  final watch = LibraryWatchRecord(recordId: 'w', lastOpenedAt: now,
      lastPositionMs: 42, durationMs: 120, displayTitle: 'E', sourceKey: key,
      seriesCanonicalId: 's', metadata: {'lastSlot': 'custom', 'retryCount': 2});
  const profile = VelaProfileBackup(exportedAtUtcIso: '2026-12-13T00:00:00Z', appVersion: '1');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-sql-');
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    db = await SqliteLibraryRepository.open(data);
    addTearDown(() async {
      await db.close();
      if (await dir.exists()) await dir.delete(recursive: true);
    });
  });

  test('v4 schema, per-connection pragmas, no secrets or body column, fail closed on v5', () async {
    await db.close();
    final path = data.child(p.join('library', 'vela.db'));
    final worker = await SqliteDatabaseIsolate.open(path);
    try {
      await worker.query('write');
      for (final pair in {
        'user_version': 4, 'journal_mode': 'wal', 'foreign_keys': 1,
        'synchronous': 1, 'busy_timeout': 5000,
      }.entries) {
        expect((await worker.query('PRAGMA ${pair.key}')).single.values.single, pair.value);
      }
      Future<List<Object?>> columns(String table) async =>
          (await worker.query('PRAGMA table_info($table)')).map((r) => r['name']).toList();
      expect(await columns('media_source_endpoints'), [
        'endpoint_id', 'kind', 'display_name', 'base_uri', 'read_only',
        'supports_search', 'supports_browse', 'credential_ref', 'protocol', 'enabled', 'last_scanned_at',
      ]);
      expect(await columns('offline_danmaku_index'), [
        'media_id', 'episode_key', 'source_id', 'sha256', 'byte_count', 'archived_at',
        'body_version', 'encoding', 'last_accessed_at', 'validated_at',
        'comment_count', 'provider_key', 'binding_fingerprint',
      ]);
      final tables = (await worker.query(
        "SELECT name FROM sqlite_schema WHERE type='table' ORDER BY name",
      )).map((r) => r['name']).toList();
      expect(tables, containsAll([
        'stream_legacy_map', 'stream_progress', 'stream_bindings',
        'stream_rule_snapshots', 'stream_favorites',
      ]));
      await worker.query('PRAGMA user_version = 5');
      await worker.query('COMMIT');
    } finally {
      await worker.close();
    }
    await expectLater(SqliteLibraryRepository.open(data),
        throwsA(isA<UnsupportedLibrarySchema>().having((e) => e.version, 'version', 5)));
    expect(await File(path).exists(), isTrue);
    await expectLater(SqliteLibraryRepository.open(
      VelaDataDir.resolve({'LOCALAPPDATA': 'relative'}),
    ), throwsArgumentError);
  });

  test('callback exception rolls back all writes and invalidates leaked handles', () async {
    late LibraryTransaction stale;
    await expectLater(db.transaction<void>((tx) async {
      stale = tx;
      await tx.putSeries(series);
      await tx.putWatch(watch);
      expect((await tx.watchHistory()).single.lastPositionMs, 42);
      throw StateError('abort');
    }), throwsStateError);
    await db.readSnapshot((view) async {
      expect(view, isNot(isA<LibraryTransaction>()));
      expect(await view.series(), isEmpty);
      expect(await view.watchHistory(), isEmpty);
      await expectLater(stale.putWatch(watch), throwsStateError);
    });
    final expired = await db.readSnapshot((v) async => v);
    await expectLater(expired.series(), throwsStateError);
    final committed = await db.transaction((tx) async => tx);
    await expectLater(committed.putSeries(series), throwsStateError);
  });

  test('WAL read view pinned across concurrent commit by another connection', () async {
    final second = await SqliteLibraryRepository.open(data);
    addTearDown(second.close);
    await db.readSnapshot((view) async {
      await second.transaction((tx) => tx.putSeries(series));
      expect(await view.series(), isEmpty);
    });
    expect((await db.readSnapshot((v) => v.series())).single.externalIds, {'a': 'b'});
  });

  test('retirement preserves evidence, reversible decisions and progress', () async {
    final evidence = IdentityEvidence(evidenceId: 'ev', sourceKey: key, origin: 'scan',
      observedAt: now, episode: const MediaEpisodeIdentity(episodeKey: '1', episodeIndex: 0,
        series: MediaIdentity(canonicalId: 's', title: 'S', externalIds: {'id': '1'}),
        partialFileHash16Mb: '0123456789abcdef0123456789abcdef'));
    final decision = IdentityOverride(overrideId: 'merge', sequence: 1,
      kind: IdentityOverrideKind.merge, fromSeriesId: 's', toSeriesId: 't', createdAt: now);
    await db.transaction((tx) async {
      await tx.putSeries(series);
      await tx.putSeries(series.renamed('New', now));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 's', episodeKey: '1',
        title: 'E', updatedAt: now, lastPositionMs: 42));
      final endpoint = MediaSourceEndpoint(endpointId: 'nas', kind: MediaSourceKind.privateCloud,
        displayName: 'NAS', baseUri: Uri.parse('https://example.org'), credentialRef: 'ref');
      await tx.putEndpoint(endpoint);
      await tx.putSourceItem(SourceItemRef(endpointId: 'nas', providerItemId: key.providerItemId,
        kind: endpoint.kind, seriesCanonicalId: 's', episodeKey: '1'));
      await tx.putEndpoint(endpoint);
      expect((await tx.endpoints()).single.credentialRef, 'ref');
      expect((await tx.sourceItems(seriesCanonicalId: 's')).single.key, key);
      await tx.appendEvidence(evidence);
      await tx.appendOverride(decision);
      await tx.putWatch(watch);
      await tx.removeEndpoint('nas');
    });
    await db.transaction((tx) async {
      expect(await tx.endpoints(), isEmpty);
      expect(await tx.sourceItems(), isEmpty);
      expect((await tx.evidence(key)).single.episode.series.externalIds, {'id': '1'});
      expect((await tx.overrides()).single.revertedAt, isNull);
      expect((await tx.episodes('s')).single.lastPositionMs, 42);
      expect((await tx.watchHistory()).single.sourceKey, key);
      expect((await tx.watchHistory()).single.metadata, watch.metadata);
      await tx.revertOverride('merge', now);
      expect((await tx.overrides()).single.revertedAt, now);
    });
    final constraint = throwsA(isA<LibrarySqliteFailure>()
        .having((e) => e.resultCode, 'primary', 19)
        .having((e) => e.extendedResultCode, 'extended', greaterThan(19)));
    await expectLater(db.transaction((tx) => tx.appendOverride(decision)), constraint);
    await expectLater(db.transaction((tx) => tx.appendEvidence(evidence)), constraint);
  });

  test('concurrent identical prepares in one transaction share a single intent', () async {
    await db.transaction((tx) async {
      await Future.wait([tx.prepareImport('a', profile), tx.prepareImport('a', profile)]);
      expect((await tx.pendingImport())!.operationId, 'a');
      await tx.finishImport('a');
    });
  });

  test('import conflicts, prepared restart, atomic applied marker and finalization', () async {
    final first = db.transaction((tx) => tx.prepareImport('a', profile));
    final next = db.transaction((tx) => tx.prepareImport('b', profile));
    await Future.wait([first, expectLater(next, throwsStateError)]);
    await expectLater(db.transaction((tx) => tx.prepareImport('a',
      const VelaProfileBackup(exportedAtUtcIso: '2026-12-13T00:00:00Z', appVersion: '2'),
    )), throwsStateError);
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    await expectLater(db.transaction<void>((tx) async {
      await tx.putWatch(watch);
      await tx.markImportApplied('a');
      throw StateError('abort');
    }), throwsStateError);
    await db.transaction((tx) async {
      expect(await tx.watchHistory(), isEmpty);
      expect((await tx.pendingImport())!.phase, LibraryImportPhase.prepared);
      await tx.putWatch(watch);
      await tx.markImportApplied('a');
    });
    await db.close();
    db = await SqliteLibraryRepository.open(data);
    await db.transaction((tx) async {
      await tx.prepareImport('a', profile);
      expect((await tx.pendingImport())!.phase, LibraryImportPhase.applied);
      expect((await tx.watchHistory()).single.recordId, 'w');
      await expectLater(tx.finishImport('b'), throwsStateError);
      await tx.finishImport('a');
      expect(await tx.pendingImport(), isNull);
      await tx.removeWatch('w');
      expect(await tx.watchHistory(), isEmpty);
    });
  });

  test('pending rows, bindings and opaque slot IDs round trip and clear', () async {
    const episode = DanmakuBindingKey(mediaCanonicalId: 's', episodeKey: '1');
    await db.transaction((tx) async {
      await tx.putPendingWatch(PendingWatchRecord.fromLegacy(
        {'lastPositionMs': 45000, 'displayTitle': 'E'}, recordId: 'pending', fallbackTime: now));
      await tx.setEpisodeBinding(episode, DanmakuEpisodeBinding(mediaCanonicalId: 's',
        episodeKey: '1', episodeId: 1, label: 'E', serverUrl: 'https://example.org',
        serverLabel: 'server', updatedAt: now));
      await tx.setSeriesBinding('s', DanmakuSeriesBinding(seriesKey: 's', bangumiId: 1,
        bangumiTitle: 'S', serverUrl: 'https://example.org', serverLabel: 'server', updatedAt: now));
      await tx.setManualBangumiBinding('s', ManualBangumiSeriesBinding(seriesScopeKey: 's',
        bangumiSubjectId: 2, bangumiChineseTitle: 'S', updatedAtUtcIso: now.toIso8601String()));
      await tx.setDisplayOverride('s', 'alias');
      for (final slot in ['001', 'custom:alpha']) {
        await tx.setPreference('s', SeriesPreference(slotRef: slot, danmakuEnabled: false));
        expect((await tx.preference('s'))!.slotRef, slot);
      }
    });
    await db.transaction((tx) async {
      expect((await tx.pendingWatch()).single.watch.lastPositionMs, 45000);
      expect((await tx.episodeBindings()).single.episodeId, 1);
      expect((await tx.seriesBindings()).single.seriesKey, 's');
      expect((await tx.manualBangumiBindings())['s']!.bangumiSubjectId, 2);
      expect(await tx.displayOverrides(), {'s': 'alias'});
      expect((await tx.preference('s'))!.danmakuEnabled, isFalse);
      await tx.setEpisodeBinding(episode, null);
      await tx.setSeriesBinding('s', null);
      await tx.setManualBangumiBinding('s', null);
      await tx.setDisplayOverride('s', null);
      await tx.setPreference('s', null);
      expect(await tx.episodeBindings(), isEmpty);
      expect(await tx.seriesBindings(), isEmpty);
      expect(await tx.manualBangumiBindings(), isEmpty);
      expect(await tx.displayOverrides(), isEmpty);
      expect(await tx.preference('s'), isNull);
    });
  });

  test('flush drains pending writes, close twice releases Windows directory', () async {
    final gate = Completer<void>();
    final write = db.transaction((tx) async {
      await gate.future;
      await tx.putSeries(series);
    });
    final flush = db.flush();
    final close = db.close();
    gate.complete();
    await Future.wait([write, flush, close, db.close()]);
    await db.close();
    await expectLater(db.readSnapshot((v) => v.series()), throwsStateError);
    await dir.delete(recursive: true);
    expect(await dir.exists(), isFalse);
  });
}
