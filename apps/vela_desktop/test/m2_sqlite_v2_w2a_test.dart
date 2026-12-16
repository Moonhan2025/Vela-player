import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/storage/sqlite_database_isolate.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';

void main() {
  late VelaDataDir data;
  late String path;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('vela-v2-');
    addTearDown(() => dir.delete(recursive: true));
    data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    path = data.child(p.join('library', 'vela.db'));
    await File(path).parent.create(recursive: true);
  });

  test('real v1 file preserves every original column through v2 open', () async {
    final before = sqlite3.open(path);
    final original = <String, List<Map<String, Object?>>>{};
    try {
      before.execute(_v1);
      before.execute(_seed);
      const root = 'test/fixtures/m1_legacy';
      final bindings = jsonDecode(File('$root/vela_danmaku_bindings.json').readAsStringSync());
      final state = jsonDecode(File('$root/vela_state.v2.json').readAsStringSync())['payload'];
      before.execute("INSERT INTO danmaku_episode_bindings VALUES ('orbit','orbit-01',?)",
          [jsonEncode(bindings['bindings'][0])]);
      before.execute("INSERT INTO danmaku_series_bindings VALUES ('orbit',?)",
          [jsonEncode(bindings['seriesBindings'][0])]);
      before.execute("INSERT INTO manual_bangumi_bindings VALUES ('orbit',?)",
          [jsonEncode(state['manualBangumiBindings']['orbit'])]);
      before.execute("INSERT INTO watch_history VALUES ('w',NULL,NULL,'orbit',1,?)",
          [jsonEncode(state['recent'][0])]);
      before.execute("INSERT INTO pending_watch VALUES ('p','orbit',?,'pending',NULL,NULL)",
          [jsonEncode(state['recent'][1])]);
      for (final row in before.select("SELECT name FROM sqlite_schema WHERE type='table'")) {
        final table = row['name'] as String;
        original[table] = before.select('SELECT * FROM $table ORDER BY rowid')
            .map((r) => Map<String, Object?>.of(r)).toList();
      }
    } finally {
      before.close();
    }
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    expect(repo.recovery, isNull);
    expect(repo.migratedLegacy, isFalse);
    await repo.readSnapshot((v) async {
      final ep = (await v.episodes('orbit')).single;
      expect((ep.lastPositionMs, ep.completed, ep.watchedMs, ep.revision), (114000, true, null, 0));
      expect((await v.manualBangumiBindings())['orbit']!.bangumiSubjectId, 121);
      expect((await v.episodeBindings()).single.episodeId, 401);
      expect((await v.seriesBindings()).single.bangumiId, 301);
      expect((await v.watchHistory()).single.lastPositionMs, 30000);
      expect((await v.pendingWatch()).single.watch.lastPositionMs, 45000);
    });
    await repo.readCatalogSnapshot((v) async {
      final page = await v.querySeries(LibrarySeriesQuery(
          search: 'Manual', protocol: MediaSourceProtocol.webdav));
      expect(page.items.single.canonicalId, 'orbit');
    });
    await repo.close();
    final after = sqlite3.open(path);
    try {
      expect(after.userVersion, 3);
      expect(after.select('PRAGMA foreign_key_check'), isEmpty);
      for (final entry in original.entries) {
        final columns = entry.value.isEmpty ? '*' : entry.value.first.keys.join(',');
        expect(after.select('SELECT $columns FROM ${entry.key} ORDER BY rowid')
            .map((r) => Map<String, Object?>.of(r)).toList(), entry.value, reason: entry.key);
      }
    } finally {
      after.close();
    }
  });

  test('late DDL collision rolls back every ALTER and does not quarantine v1', () async {
    final db = sqlite3.open(path);
    db.execute(_v1);
    db.execute(_seed);
    db.execute('CREATE TABLE pending_playback_reports(x INTEGER) STRICT');
    db.close();
    await expectLater(SqliteLibraryRepository.open(data), throwsA(isA<LibrarySqliteFailure>()));
    final check = sqlite3.open(path);
    try {
      expect(check.userVersion, 1);
      expect(check.select('PRAGMA table_info(media_source_endpoints)'), hasLength(8));
      expect(check.select('PRAGMA table_info(library_episodes)'), hasLength(8));
      expect(check.select('PRAGMA table_info(source_item_facts)'), isEmpty);
      expect(check.select('SELECT position_ms FROM library_episodes').single['position_ms'], 114000);
      check.execute('DROP TABLE pending_playback_reports');
    } finally {
      check.close();
    }
    final retry = await SqliteLibraryRepository.open(data);
    await retry.close();
  });

  final now = DateTime.utc(2026, 12, 14);
  const key = (endpointId: 'nas', providerItemId: 'item');
  const episode = 's01e02';
  LibrarySeriesRecord series(String id, {String? title, int day = 0}) =>
      LibrarySeriesRecord(canonicalId: id, displayTitle: title ?? id, originalTitle: 'Original $id',
          createdAt: now.add(Duration(days: day)), updatedAt: now);
  MediaSourceEndpoint endpoint(String id) => MediaSourceEndpoint(
    endpointId: id, kind: MediaSourceKind.privateCloud, displayName: id,
    baseUri: Uri.parse('https://nas.invalid'), enabled: false, lastScannedAt: now,
    protocol: id == 'nas' ? MediaSourceProtocol.emby : MediaSourceProtocol.jellyfin,
  );
  SourceItemRef source(String id, {String provider = 'item', String host = 'nas'}) =>
      SourceItemRef(endpointId: host, providerItemId: provider, kind: MediaSourceKind.privateCloud,
          seriesCanonicalId: id, episodeKey: episode);
  LibraryScanBatch scan(String session) => LibraryScanBatch(
    endpointId: 'nas', scanSessionId: session, items: [(
      item: source('a'),
      facts: SourceItemFacts(
        sourceKey: key, availability: SourceItemAvailability.available,
        container: 'mkv', videoWidth: 1920, videoHeight: 1080, bitrateBps: 5000000,
        resolutionHint: '1080p', fileSizeBytes: 100000, modifiedAt: now, etag: 'v1',
        directPlay: false, seasonNumber: 1, episodeNumber: 2,
        subtitles: [RemoteSubtitleTrack(trackId: 't', format: 'ass', language: 'zh',
            label: '中文', isForced: true)],
      ),
      metadata: EpisodeMetadataPatch(seriesCanonicalId: 'a', episodeKey: episode,
          title: 'Scan', seasonNumber: 1, episodeNumber: 2, durationMs: 110000),
    )],
  );
  LibraryScanCompletion finish(String session, {bool complete = true, bool cancel = false}) =>
      LibraryScanCompletion(endpointId: 'nas', scanSessionId: session,
          finishedAt: now.add(const Duration(days: 1)), complete: complete, cancelled: cancel);
  Future<SqliteLibraryRepository> open() async {
    final repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    return repo;
  }

  test('patch and scan preserve completed progress, manual data and sparse fields', () async {
    final repo = await open();
    await repo.transaction((tx) async {
      await tx.putSeries(series('a'));
      await tx.putEndpoint(endpoint('nas'));
      await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: 'a', episodeKey: episode,
          title: 'Old', seasonNumber: 3, lastPositionMs: 99000, completed: true,
          watchedMs: 45000, lastWatchedAt: now, revision: 8, updatedAt: now));
      await tx.setDisplayOverride('a', 'Manual');
      await tx.setPreference('a', const SeriesPreference(slotRef: 'custom', danmakuOffsetMs: 0));
    });
    await repo.catalogTransaction((tx) async {
      expect((await tx.episodes('a')).single.seasonNumber, 3);
      await tx.applyScanBatch(scan('first'));
      await tx.patchEpisodeMetadata(EpisodeMetadataPatch(
          seriesCanonicalId: 'a', episodeKey: episode, title: 'Patched'));
      await tx.patchEpisodeMetadata(EpisodeMetadataPatch(
          seriesCanonicalId: 'a', episodeKey: 's02e02'));
    });
    await repo.close();
    await (await open()).readCatalogSnapshot((v) async {
      final episodes = await v.episodes('a');
      final ep = episodes.singleWhere((e) => e.episodeKey == episode);
      expect((ep.title, ep.seasonNumber, ep.episodeNumber, ep.durationMs), ('Patched', 1, 2, 110000));
      expect((ep.lastPositionMs, ep.completed, ep.watchedMs, ep.lastWatchedAt, ep.revision),
          (99000, true, 45000, now, 8));
      final fresh = episodes.singleWhere((e) => e.episodeKey != episode);
      expect((fresh.lastPositionMs, fresh.completed, fresh.watchedMs, fresh.revision),
          (0, false, null, 0));
      expect(await v.displayOverrides(), {'a': 'Manual'});
      expect((await v.preference('a'))!.toJson(), {'slotRef': 'custom', 'danmakuOffsetMs': 0});
      final host = (await v.endpoints()).single;
      expect((host.enabled, host.protocol, host.lastScannedAt), (false, MediaSourceProtocol.emby, now));
    });
  });

  test('unseen legacy rows, partial scans, rescan, batched facts and cascade', () async {
    final repo = await open();
    await repo.catalogTransaction((tx) async {
      await tx.putSeries(series('a'));
      await tx.putEndpoint(endpoint('nas'));
      final old = source('a', provider: 'old');
      await tx.putSourceItem(old);
      await tx.applyScanBatch(scan('one'));
      await tx.finishScan(finish('one'));
      expect((await tx.factsForKeys([old.key]))[old.key]!.availability, SourceItemAvailability.missing);
      Future<SourceItemFacts> read() async => (await tx.factsForKeys([key]))[key]!;
      await tx.finishScan(finish('two', cancel: true));
      await tx.finishScan(finish('three', complete: false));
      expect((await read()).availability, SourceItemAvailability.available);
      await tx.finishScan(finish('four'));
      expect((await read()).availability, SourceItemAvailability.missing);
      expect((await read()).videoWidth, 1920);
      await tx.applyScanBatch(scan('five'));
      await tx.finishScan(finish('five'));
      expect((await tx.endpoints()).single.lastScannedAt, now.add(const Duration(days: 1)));
      final facts = await tx.factsForKeys([
        old.key, for (var i = 0; i < 410; i++) (endpointId: 'nas', providerItemId: 'p$i'), key, key,
      ]);
      expect(facts, hasLength(2));
      final f = facts[key]!;
      expect(f.availability, SourceItemAvailability.available);
      expect((f.container, f.videoWidth, f.videoHeight, f.bitrateBps, f.resolutionHint),
          ('mkv', 1920, 1080, 5000000, '1080p'));
      expect((f.fileSizeBytes, f.modifiedAt, f.etag, f.directPlay, f.seasonNumber, f.episodeNumber),
          (100000, now, 'v1', false, 1, 2));
      final t = f.subtitles.single;
      expect((t.trackId, t.format, t.language, t.label, t.isForced), ('t', 'ass', 'zh', '中文', true));
      await tx.removeEndpoint('nas');
      expect(await tx.factsForKeys([key, old.key]), isEmpty);
    });
  });

  ProgressCommit progress(int revision, int position) => ProgressCommit(
    episode: LogicalEpisodeKey('a', episode), positionMs: position,
    durationMs: 100000, watchedMs: 30000, revision: revision, updatedAt: now,
  );
  PendingPlaybackReport report(int revision, int position, {String host = 'nas'}) =>
      PendingPlaybackReport(reportKey: host, endpointId: host, providerItemId: 'item',
          seriesCanonicalId: 'a', episodeKey: episode, event: PlaybackReportEvent.progress,
          positionMs: position, durationMs: 100000, played: false, paused: true,
          revision: revision, updatedAt: now, createdAt: host == 'nas' ? now :
              now.subtract(const Duration(microseconds: 1)));

  test('progress and outbox roll back together, concurrent stale writes and ACK lose', () async {
    final repo = await open();
    await repo.transaction((tx) => tx.putSeries(series('a')));
    await expectLater(repo.catalogTransaction<void>((tx) async {
      await tx.commitProgress(progress(9, 99999));
      await tx.putPendingPlaybackReport(report(9, 99999));
      throw StateError('abort');
    }), throwsStateError);
    await repo.readCatalogSnapshot((v) async {
      expect(await v.episodes('a'), isEmpty);
      expect(await v.pendingPlaybackReports(), isEmpty);
    });
    await Future.wait([
      for (final (revision, position) in [(1, 1000), (3, 91000), (2, 2000), (3, 3000)])
        repo.catalogTransaction((tx) async {
          await tx.commitProgress(progress(revision, position));
          await tx.putPendingPlaybackReport(report(revision, position));
        }),
      repo.catalogTransaction((tx) => tx.ackPendingPlaybackReport('nas', 2)),
    ]);
    await repo.close();
    await (await open()).catalogTransaction((tx) async {
      final ep = (await tx.episodes('a')).single;
      expect((ep.revision, ep.lastPositionMs, ep.watchedMs, ep.completed, ep.lastWatchedAt),
          (3, 91000, 30000, false, now));
      await tx.putPendingPlaybackReport(report(1, 1, host: 'other'));
      expect((await tx.pendingPlaybackReports()).map((r) => r.reportKey), ['other', 'nas']);
      final r = (await tx.pendingPlaybackReports(endpointId: 'nas')).single;
      expect((r.revision, r.positionMs, r.paused, r.played, r.event),
          (3, 91000, true, false, PlaybackReportEvent.progress));
      await tx.ackPendingPlaybackReport('nas', 3);
      expect((await tx.pendingPlaybackReports()).single.reportKey, 'other');
    });
  });

  IdentityOverride decision(int n, String from, String to, {SourceItemKey? split}) =>
      IdentityOverride(overrideId: 'o$n', sequence: n, fromSeriesId: from, toSeriesId: to,
          kind: split == null ? IdentityOverrideKind.merge : IdentityOverrideKind.split,
          sourceKey: split, createdAt: now);

  test('M4 bulk reads 249 distinct series even when episode keys coincide', () async {
    final repo = await open();
    await repo.transaction((tx) async {
      for (var i = 0; i < 249; i++) {
        await tx.putSeries(series('show$i'));
        await tx.putEpisode(LibraryEpisodeRecord(
          seriesCanonicalId: 'show$i', episodeKey: episode, title: 'row$i',
          seasonNumber: 1, episodeNumber: 2, revision: i, completed: i.isEven,
          lastPositionMs: i, watchedMs: i, durationMs: 500, lastWatchedAt: now,
          updatedAt: now,
        ));
      }
      await tx.setPreference('show1', const SeriesPreference(slotRef: 'test'));
    });
    await repo.readM4Snapshot((v) async {
      final rows = await v.allEpisodes();
      expect(rows, hasLength(249));
      expect(rows.map((e) => e.seriesCanonicalId).toSet(), hasLength(249));
      final row = rows.singleWhere((e) => e.seriesCanonicalId == 'show248');
      expect((row.title, row.episodeKey, row.episodeNumber, row.seasonNumber),
          ('row248', episode, 2, 1));
      expect((row.lastPositionMs, row.watchedMs, row.durationMs, row.revision,
          row.completed, row.lastWatchedAt), (248, 248, 500, 248, true, now));
      expect((await v.allPreferences())['show1']?.slotRef, 'test');
    });
  });

  test('M4 reset keeps v3 and all columns of protected tables across reopen', () async {
    final repo = await open();
    await repo.m4Transaction((tx) async {
      for (final id in ['a', 'b', 'c', 'manual']) {
        await tx.putSeries(series(id));
      }
      await tx.putEndpoint(endpoint('nas'));
      await tx.applyScanBatch(scan('first'));
      await tx.commitProgress(progress(1, 40000));
      await tx.putWatch(LibraryWatchRecord(
        recordId: 'watch', seriesCanonicalId: 'a', episodeKey: episode,
        sourceKey: key, lastPositionMs: 40000, durationMs: 110000,
        lastOpenedAt: now, displayTitle: 'Scan',
      ));
      await tx.appendOverride(decision(1, 'b', 'c'));
      await tx.setPreference('a', const SeriesPreference(slotRef: 'slot'));
      await tx.setDisplayOverride('manual', '人工标题');
      await tx.setManualBangumiBinding('manual', ManualBangumiSeriesBinding(
        seriesScopeKey: 'manual', bangumiSubjectId: 12, bangumiChineseTitle: '人工',
        updatedAtUtcIso: now.toIso8601String(),
      ));
    });
    await repo.close();

    Map<String, List<Map<String, Object?>>> protectedRows() {
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        expect(db.userVersion, 3);
        expect(db.select('PRAGMA foreign_key_check'), isEmpty);
        return {
          for (final table in ['library_episodes', 'watch_history', 'series_preferences',
              'manual_bangumi_bindings', 'display_overrides', 'identity_overrides',
              'source_items', 'source_item_facts'])
            table: db.select('SELECT * FROM $table ORDER BY rowid')
                .map((row) => Map<String, Object?>.of(row)).toList(),
        };
      } finally {
        db.close();
      }
    }

    final before = protectedRows();
    expect(before.values, everyElement(isNotEmpty));
    final writer = await open();
    await writer.m4Transaction((tx) async {
      expect(await tx.patchAutoMatchedSeriesMetadata(
        seriesCanonicalId: 'a', displayTitle: '译名', originalTitle: ' ',
        bangumiId: 93714, coverUri: 'https://example.invalid/cover', updatedAt: now,
      ), isTrue);
      expect((await tx.series()).singleWhere((s) => s.canonicalId == 'a').originalTitle,
          'Original a');
    });
    await writer.close();
    final reset = await open();
    expect(await reset.m4Transaction((tx) =>
        tx.resetAutoMatchedBangumiMetadata(updatedAt: now)), 1);
    await reset.close();
    expect(protectedRows(), before);
  });

  test('SQL pages resolve chains before limiting, combine filters and honor split undo', () async {
    final repo = await open();
    await repo.catalogTransaction((tx) async {
      for (final id in ['a', 'b', 'c', 'd', 'e']) {
        await tx.putSeries(series(id, title: id == 'a' ? 'Alias' : 'Same', day: id == 'e' ? 1 : 0));
      }
      await tx.setDisplayOverride('b', '人工%名');
      await tx.putEndpoint(endpoint('nas'));
      await tx.putEndpoint(endpoint('other'));
      await tx.applyScanBatch(scan('first'));
      await tx.putSourceItem(source('c', host: 'other'));
      await tx.appendOverride(decision(1, 'a', 'b'));
      await tx.appendOverride(decision(2, 'b', 'd'));
      await tx.commitProgress(progress(1, 40000));
      Future<List<String>> ids(LibrarySeriesQuery q) async =>
          (await tx.querySeries(q)).items.map((s) => s.canonicalId).toList();
      final page = await tx.querySeries(LibrarySeriesQuery(limit: 2));
      expect(page.items.map((s) => s.canonicalId), ['c', 'd']);
      expect(page.nextOffset, 2);
      final end = await tx.querySeries(LibrarySeriesQuery(limit: 2, offset: page.nextOffset!));
      expect(end.items.single.canonicalId, 'e');
      expect(end.hasMore, isFalse);
      for (final term in ['alias', 'original b', '%']) {
        expect(await ids(LibrarySeriesQuery(search: term)), ['d']);
      }
      expect(await ids(LibrarySeriesQuery(order: LibrarySeriesOrder.lastWatched)), ['d', 'c', 'e']);
      expect(await ids(LibrarySeriesQuery(order: LibrarySeriesOrder.recentlyAdded)), ['e', 'c', 'd']);
      expect(await ids(LibrarySeriesQuery(endpointId: 'nas')), ['d']);
      expect(await ids(LibrarySeriesQuery(protocol: MediaSourceProtocol.jellyfin)), ['c']);
      expect(await ids(LibrarySeriesQuery(endpointId: 'nas', protocol: MediaSourceProtocol.jellyfin)),
          isEmpty);
      expect((await tx.sourcesForEpisode('d', episode)).single.seriesCanonicalId, 'a');
      await tx.appendOverride(decision(3, 'd', 'c', split: key));
      expect(await tx.sourcesForEpisode('d', episode), isEmpty);
      expect(await tx.sourcesForEpisode('c', episode), hasLength(2));
      expect(await ids(LibrarySeriesQuery(endpointId: 'nas')), ['c']);
      await tx.revertOverride('o3', now);
      expect((await tx.sourcesForEpisode('d', episode)).single.key, key);
      await tx.appendOverride(decision(4, 'a', 'e'));
      expect(await ids(LibrarySeriesQuery(endpointId: 'nas')), ['e']);
      await tx.revertOverride('o4', now);
      expect(await ids(LibrarySeriesQuery(endpointId: 'nas')), ['d']);
    });
  });

  test('3A target wins, newest active ancestor fills gaps, undo restores originals', () async {
    final repo = await open();
    await repo.catalogTransaction((tx) async {
      await tx.setPreference('a', const SeriesPreference(
          slotRef: 'old', audioLanguage: 'ja', danmakuOffsetMs: 50, subtitleLanguage: 'zh'));
      await tx.setPreference('b', const SeriesPreference(slotRef: 'new', audioLanguage: 'en'));
      await tx.setPreference('c', const SeriesPreference(slotRef: 'target', danmakuOffsetMs: 0));
      await tx.appendOverride(decision(1, 'a', 'b'));
      await tx.appendOverride(decision(2, 'b', 'c'));
      for (final id in ['a', 'c']) {
        expect((await tx.resolvedPreference(id))!.toJson(), {
          'slotRef': 'target', 'audioLanguage': 'en', 'danmakuOffsetMs': 0, 'subtitleLanguage': 'zh',
        });
      }
      await tx.revertOverride('o2', now);
      expect((await tx.resolvedPreference('c'))!.toJson(), {'slotRef': 'target', 'danmakuOffsetMs': 0});
      expect((await tx.resolvedPreference('b'))!.danmakuOffsetMs, 50);
      await tx.revertOverride('o1', now);
      expect((await tx.resolvedPreference('a'))!.slotRef, 'old');
      expect((await tx.preference('b'))!.toJson(), {'slotRef': 'new', 'audioLanguage': 'en'});
      expect(await tx.resolvedPreference('none'), isNull);
    });
  });

  test('a URL mislabeled as a local file cannot bypass scan locator checks', () async {
    final repo = await open();
    await repo.transaction((tx) => tx.putEndpoint(endpoint('nas')));
    final batch = LibraryScanBatch(endpointId: 'nas', scanSessionId: 'bad', items: [(
      item: SourceItemRef(endpointId: 'nas', providerItemId: 'item',
          kind: MediaSourceKind.localFile, locator: 'https://user@example.invalid/path'),
      facts: SourceItemFacts(sourceKey: key),
      metadata: null,
    )]);
    await expectLater(repo.catalogTransaction((tx) => tx.applyScanBatch(batch)),
        throwsFormatException);
    expect(await repo.readSnapshot((v) => v.sourceItems()), isEmpty);
  });
}

const _seed = '''
CREATE TABLE legacy_migration(completed_us INTEGER PRIMARY KEY) STRICT;
INSERT INTO legacy_migration VALUES (1);
INSERT INTO library_series VALUES ('orbit','Orbit',NULL,NULL,'{}','2026-01-01','2026-01-01');
INSERT INTO library_episodes VALUES ('orbit','orbit-01','Pilot',1,114000,120000,1,'2026-01-01');
INSERT INTO media_source_endpoints VALUES ('nas','privateCloud','NAS','davs://nas.invalid',1,0,1,NULL);
INSERT INTO source_items VALUES ('nas','item','privateCloud',NULL,'orbit','orbit-01');
INSERT INTO identity_overrides VALUES ('m',1,'merge','old','orbit','2026-01-01',NULL,NULL,NULL);
INSERT INTO display_overrides VALUES ('orbit-01','Manual');
INSERT INTO series_preferences VALUES ('orbit','custom','{"audioLanguage":"ja"}');
''';

// Frozen M1 DDL from dab93b5. Independent of the current initializer.
const _v1 = '''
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
