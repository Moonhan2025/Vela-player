import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/config/index.dart';
import 'package:vela_desktop/src/app/stream_discovery/history_titles.dart' show HistoryEpisodeRow;
import 'package:vela_desktop/src/storage/index.dart';

void main() {
  final at = DateTime.utc(2026, 12, 29);
  late Directory dir;
  late SqliteLibraryRepository repo;
  late WorkspaceLibraryCoordinator library;
  final applied = Completer<void>();
  final release = Completer<void>();

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('vela-episode-');
    addTearDown(() => dir.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
    repo = await SqliteLibraryRepository.open(data);
    addTearDown(repo.close);
    library = WorkspaceLibraryCoordinator(
      catalogRepository: repo, dataDir: data,
      onSeriesPreferenceUpdated: (_) {
        applied.complete();
        return release.future;
      },
    );
    addTearDown(library.dispose);
    await repo.m4Transaction((tx) async {
      await tx.putSeries(LibrarySeriesRecord(canonicalId: 'show', displayTitle: 'Show',
          createdAt: at, updatedAt: at));
      await tx.putEndpoint(MediaSourceEndpoint(endpointId: 'disk', displayName: 'Disk',
        kind: MediaSourceKind.localFile, baseUri: Uri.directory(dir.path)));
      for (var season = 1; season <= 3; season++) {
        final key = 's0${season}e01';
        await tx.putEpisode(LibraryEpisodeRecord(
          seriesCanonicalId: 'show', episodeKey: key, seasonNumber: season, episodeNumber: 1,
          title: 'Same', updatedAt: at, lastWatchedAt: season == 3 ? null : at,
          lastPositionMs: 31000, revision: season,
        ));
        for (final suffix in ['one', 'two']) {
          final id = '$key-$suffix';
          await tx.putSourceItem(SourceItemRef(
            endpointId: 'disk', providerItemId: id, kind: MediaSourceKind.localFile,
            locator: p.join(dir.path, '$id.mkv'), seriesCanonicalId: 'show', episodeKey: key,
          ));
        }
      }
    });
  });

  test('same number across seasons, two sources, unknown duration, missing files', () async {
    final file = await File(p.join(dir.path, 's01e01-two.mkv')).create();
    final data = (await readWorkspaceCatalog(repo)).data;
    final played = <LogicalEpisodeKey>[];
    var current = true;
    Future<List<HistoryEpisodeRow>> rows() => StreamHistoryTitles.projectRows(
      library: library, catalog: data, recents: const [], names: const {'show': 'Same'},
      subjects: const {}, entryTitle: (_) => null, openRecent: (_) async => fail('unexpected'),
      openLogical: (key, old) async => played.add(key), current: () => current);
    final result = await rows();
    expect(result.map((e) => e.season), [1, 2]);
    expect(result.map((e) => e.rowKey).toSet(), hasLength(2));
    expect(result.first.sources, hasLength(2));
    expect(result.first.locator, isNull);
    expect(result.first.rawQuery, contains(p.basename(file.path)));
    expect(result.first.positionMs, 31000);
    expect(result.first.durationMs, isNull);
    expect(result.first.revision, 1);
    expect(result.last.open, isNull);
    expect(result.last.disabledReason, isNotNull);
    expect(() => result.first.sources.clear(), throwsUnsupportedError);
    expect(() => result.clear(), throwsUnsupportedError);
    await result.first.open!();
    current = false;
    await result.first.open!();
    expect(played, [LogicalEpisodeKey('show', 's01e01')]);
    expect(await rows(), isEmpty);
  });

  test('online recent detail omits rounded percentage so search formats progress once', () async {
    final onlineEntry = RecentWatchEntry(
      locator: 'vela-stream://${Uri.encodeComponent('bangumi:42')}/${Uri.encodeComponent('bangumi:42:ep:1')}',
      episodeKey: 'bangumi:42:ep:1',
      displayTitle: '50% 回忆',
      bangumiChineseTitle: '100% 少女',
      episodeNumber: 1,
      lastPosition: const Duration(milliseconds: 175583), // 83.61%
      duration: const Duration(milliseconds: 210000),
      lastOpenedAt: at,
    );
    final rows = await StreamHistoryTitles.projectRows(
      library: library, catalog: null, recents: [onlineEntry], names: const {},
      subjects: const {}, entryTitle: (_) => '100% 少女',
      openRecent: (_) async => fail('unexpected'),
      openLogical: (_, _) async => fail('unexpected'), current: () => true,
    );
    expect(rows.single.detail, '第 1 集 · 50% 回忆');
    expect(rows.single.detail, isNot(contains('84%')));
    expect(rows.single.detail, isNot(contains('83%')));
  });

  test('different edits retain separate rows and never donate a bookmark', () async {
    final recents = <RecentWatchEntry>[];
    for (final suffix in ['one', 'two']) {
      final file = await File(p.join(dir.path, 's03e01-$suffix.mkv')).create();
      recents.add(RecentWatchEntry(
        locator: file.path, displayTitle: 'Same', episodeKey: 's03e01',
        seriesKey: 'show', episodeNumber: 1,
        lastPosition: Duration(seconds: suffix == 'one' ? 31 : 51),
        duration: Duration.zero, lastOpenedAt: at,
        localFileRevision: await LocalFileMediaSourceProvider.localFileRevisionForAsync(file.path),
      ));
    }
    final data = (await readWorkspaceCatalog(repo)).data;
    for (final items in [recents, recents.reversed.toList()]) {
      final played = <String>[];
      final rows = await StreamHistoryTitles.projectRows(
        library: library, catalog: data, recents: items, names: const {},
        subjects: const {}, entryTitle: (_) => null, current: () => true,
        openRecent: (old) async => played.add(old.locator),
        openLogical: (_, _) async => fail('a changed route cannot carry the old time'),
      );
      final versions = rows.where((r) => r.episodeKey == 's03e01');
      expect(versions.map((r) => r.positionMs), unorderedEquals([31000, 51000]));
      for (final row in versions) {
        await row.open!();
        expect(played.last, row.locator);
      }
    }
  });

  test('one trusted file supplies a revision but only a live exact edit can resume', () async {
    final file = await File(p.join(dir.path, 's04e01.mkv')).writeAsBytes([1]);
    final revision = await LocalFileMediaSourceProvider.localFileRevisionForAsync(file.path);
    expect(revision, isNotNull);
    await repo.m4Transaction((tx) async {
      await tx.putEpisode(LibraryEpisodeRecord(
        seriesCanonicalId: 'show', episodeKey: 's04e01', seasonNumber: 4, episodeNumber: 1,
        title: 'Same', updatedAt: at, revision: 4,
      ));
      await tx.putSourceItem(SourceItemRef(
        endpointId: 'disk', providerItemId: 'one', kind: MediaSourceKind.localFile,
        locator: file.path, seriesCanonicalId: 'show', episodeKey: 's04e01',
      ));
    });
    final data = (await readWorkspaceCatalog(repo)).data;
    final played = <RecentWatchEntry?>[];
    Future<HistoryEpisodeRow> project({String key = 's04e01', String? version}) async {
      final rows = await StreamHistoryTitles.projectRows(
        library: library, catalog: data, names: const {}, subjects: const {},
        entryTitle: (_) => null, current: () => true,
        recents: [RecentWatchEntry(
          locator: file.path, displayTitle: 'Same', episodeKey: key, episodeNumber: 1,
          seriesKey: 'show', lastPosition: const Duration(seconds: 31),
          duration: Duration.zero, lastOpenedAt: at, localFileRevision: version,
        )],
        openRecent: (_) async => fail('unexpected raw handoff'),
        openLogical: (_, old) async => played.add(old),
      );
      return rows.singleWhere((r) => r.locator == file.path);
    }

    expect((await project()).revision, isNull);
    expect((await project(key: 's01e01', version: revision)).revision, isNull);
    final row = await project(version: revision);
    expect(row.revision, 4);
    expect(row.sourceRevision, revision);
    await row.open!();
    expect(played.single?.lastPosition.inSeconds, 31);
    await file.writeAsBytes([1, 2, 3]);
    await row.open!();
    expect(played, hasLength(1));
    final replaced = await project(version: revision);
    expect(replaced.revision, isNull);
    expect(replaced.open, isNull);
  });

  test('catalog-only history has a display revision for a single local source', () async {
    final file = await File(p.join(dir.path, 's05e01.mkv')).writeAsBytes([7]);
    await repo.m4Transaction((tx) async {
      await tx.putEpisode(LibraryEpisodeRecord(
        seriesCanonicalId: 'show', episodeKey: 's05e01', seasonNumber: 5, episodeNumber: 1,
        title: 'Same', updatedAt: at, revision: 5, lastWatchedAt: at, lastPositionMs: 41000,
      ));
      await tx.putSourceItem(SourceItemRef(
        endpointId: 'disk', providerItemId: 'single', kind: MediaSourceKind.localFile,
        locator: file.path, seriesCanonicalId: 'show', episodeKey: 's05e01',
      ));
    });
    final rows = await StreamHistoryTitles.projectRows(
      library: library, catalog: (await readWorkspaceCatalog(repo)).data,
      names: const {}, subjects: const {}, recents: const [],
      entryTitle: (_) => null, current: () => true,
      openRecent: (_) async => fail('unexpected'), openLogical: (_, _) async => fail('unexpected'),
    );
    final row = rows.singleWhere((r) => r.season == 5);
    expect(row.positionMs, 41000);
    expect(row.sourceRevision, await LocalFileMediaSourceProvider.localFileRevisionForAsync(file.path));
  });

  for (final (protocol, mode) in [
    for (final kind in [MediaSourceProtocol.emby, MediaSourceProtocol.jellyfin, MediaSourceProtocol.webdav])
      (kind, 'reopen'),
    for (final reason in [
      'old revision', 'missing revision', 'orphan', 'short', 'no bookmark', 'unversioned', 'changed', 'wrong source', 'different bookmark',
      'other episode', 'other number', 'other series', 'case', 'no duration', 'other duration', 'other position',
      'offline', 'disabled', 'two sources', 'mixed', 'same address', 'old edit', 'strong', 'hash',
      'local', 'partial catalog', 'malformed',
    ]) (MediaSourceProtocol.emby, reason),
  ]) {
    test('private history ${protocol.name} $mode', () async {
      final reopen = mode == 'reopen';
      final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
      final id = '${protocol.name}:edge:signal';
      const cloud = MediaSourceKind.privateCloud;
      final endpoint = MediaSourceEndpoint(
        endpointId: 'edge', displayName: 'Signal', protocol: protocol, kind: cloud,
        baseUri: Uri.parse('https://fixture.invalid/'), enabled: mode != 'disabled',
      );
      final local = await File(p.join(dir.path, 'S02E10.mkv')).writeAsBytes([1]);
      final live = await LocalFileMediaSourceProvider.localFileRevisionForAsync(local.path);
      expect(live, isNotNull);
      await repo.m4Transaction((tx) async {
        await tx.putSeries(LibrarySeriesRecord(canonicalId: id, displayTitle: 'Signal', createdAt: at, updatedAt: at));
        await tx.putEndpoint(endpoint);
      });
      final recents = <RecentWatchEntry>[];
      for (final (n, provider, pos, dur, rev) in [
        if (reopen) (9, 'nine', 8375, 165000, 2),
        (10, 'I', 61125, 210000, 5),
      ]) {
        final key = LogicalEpisodeKey(id, n == 9 ? 's02e09' : 's02e10');
        final stamp = at.add(Duration(minutes: n));
        final path = protocol == MediaSourceProtocol.webdav ? 'Shows/$provider.mkv' : 'Items/$provider';
        final url = 'https://fixture.invalid/$path';
        final ref = SourceItemRef(endpointId: 'edge', providerItemId: provider, kind: cloud, locator: url,
            seriesCanonicalId: id, episodeKey: key.episodeKey);
        final facts = SourceItemFacts(sourceKey: ref.key, fileSizeBytes: 4000000 + n, directPlay: true,
            availability: mode == 'offline' ? SourceItemAvailability.offline : SourceItemAvailability.available);
        if (mode != 'orphan') {
          await repo.m4Transaction((tx) async {
            await tx.putEpisode(LibraryEpisodeRecord(seriesCanonicalId: id, episodeKey: key.episodeKey,
                seasonNumber: 2, episodeNumber: n, title: 'Signal', updatedAt: stamp, revision: rev,
                lastWatchedAt: mode == 'short' ? null : stamp, lastPositionMs: pos, durationMs: dur));
            await tx.applyScanBatch(LibraryScanBatch(endpointId: 'edge', scanSessionId: 'pass',
                items: [(item: ref, facts: facts, metadata: null)]));
            if (mode == 'mixed' || mode == 'two sources' || mode == 'same address') {
              final disk = mode == 'mixed';
              await tx.putSourceItem(SourceItemRef(
                endpointId: disk ? 'disk' : 'edge', providerItemId: 'other',
                kind: disk ? MediaSourceKind.localFile : cloud, seriesCanonicalId: id,
                episodeKey: mode == 'same address' ? null : key.episodeKey,
                locator: disk ? local.path : mode == 'same address' ? url : '$url-alt',
              ));
            }
          });
          final moved = mode == 'different bookmark';
          if (mode != 'no bookmark') {
            final opened = moved ? stamp.add(const Duration(seconds: 1)) : stamp.subtract(const Duration(seconds: 1));
            await library.recordOpened(key, opened, revision: mode == 'old revision' ? rev - 1 : mode == 'missing revision' ? null : rev,
                source: mode == 'wrong source' ? (endpointId: 'edge', providerItemId: 'another') : ref.key,
                sourceFacts: mode == 'unversioned' ? null : mode == 'changed'
                    ? SourceItemFacts(sourceKey: ref.key, fileSizeBytes: 1) : facts,
                positionMs: moved ? pos + 1 : pos, durationMs: dur);
          }
        }
        RecentWatchEntry recent({String? revision}) => RecentWatchEntry(
          locator: switch (mode) {
            'case' => url.toLowerCase(),
            'local' => local.path,
            'malformed' => 'https://[invalid',
            _ => url,
          },
          displayTitle: 'S02E$n', episodeKey: mode == 'other episode' ? 's01e10' : key.episodeKey,
          episodeNumber: mode == 'other number' ? n + 1 : n, seriesKey: mode == 'other series' ? 'other' : id,
          lastPosition: Duration(milliseconds: mode == 'other position' ? pos + 1 : pos),
          duration: Duration(milliseconds: mode == 'no duration' ? 0 : mode == 'other duration' ? dur + 1 : dur),
          lastOpenedAt: stamp.add(const Duration(milliseconds: 10)),
          failureReason: n == 9 ? 'no_confident_bangumi_match' : null,
          localFileRevision: revision,
          strongVersionKey: mode == 'strong' ? 'different' : null,
          partialHash16Mb: mode == 'hash' ? '11111111111111111111111111111111' : null,
        );
        recents.add(recent(revision: mode == 'local' ? live : null));
        if (mode == 'old edit' || mode == 'local') recents.add(recent(revision: '1:2:3'));
      }

      if (reopen) {
        final writer = LocalWatchHistoryStore(repository: repo);
        await writer.load();
        for (final recent in recents) {
          await writer.upsert(recent);
        }
        await writer.close();
        await library.dispose();
        await repo.close();
        repo = await SqliteLibraryRepository.open(data);
        addTearDown(repo.close);
        library = WorkspaceLibraryCoordinator(catalogRepository: repo, dataDir: data);
        addTearDown(library.dispose);
        final reader = LocalWatchHistoryStore(repository: repo);
        addTearDown(reader.close);
        await reader.load();
        recents.clear();
        recents.addAll(reader.entries);
        expect(recents, hasLength(2));
        expect(recents.singleWhere((e) => e.episodeNumber == 9).failureReason, 'no_confident_bangumi_match');
      }
      final catalog = mode == 'partial catalog' ? null : (await readWorkspaceCatalog(repo)).data;
      final played = <LogicalEpisodeKey>[];
      final rows = await StreamHistoryTitles.projectRows(
        library: library, catalog: catalog, names: {id: 'Signal'}, subjects: const {},
        recents: recents, entryTitle: (_) => null, current: () => true,
        openRecent: (_) async => fail('a remote item may never be opened as a file'),
        openLogical: (key, old) async {
          expect(old, isNull);
          played.add(key);
        },
      );
      final visible = rows.where((r) => r.workId == id || r.workId == 'other');
      if (reopen) {
        expect(rows.where((r) => r.revision == null), isEmpty);
        for (final recent in recents) {
          expect(rows.where((r) => r.locator == recent.locator), hasLength(1));
        }
        expect(visible.map((r) => r.episodeKey), ['s02e10', 's02e09']);
        expect(visible.map((r) => r.positionMs), [61125, 8375]);
        expect(visible.map((r) => r.revision), [5, 2]);
        expect(visible.map((r) => r.sources.single.providerItemId), ['I', 'nine']);
        for (final row in visible) {
          expect(row.disabledReason, isNull);
          expect(row.at.toUtc(), at.add(Duration(minutes: row.episodeNumber!)));
          final plan = await library.resolveEpisodePlaybackPlan(id, row.episodeKey);
          expect(plan!.resumeSourceLost, isFalse);
          expect(plan.resumeSource, row.sources.single.key);
          await row.open!();
        }
        expect(played, [LogicalEpisodeKey(id, 's02e10'), LogicalEpisodeKey(id, 's02e09')]);
        final stored = await repo.readSnapshot((view) => view.watchHistory());
        expect(stored.map((r) => r.lastPositionMs), [61125, 8375]);
        expect(stored.every((r) => r.sourceKey == null && r.seriesCanonicalId == null), isTrue);
      } else {
        if (mode == 'old revision') {
          final plan = await library.resolveEpisodePlaybackPlan(id, 's02e10');
          expect(plan!.resumeSourceLost, isTrue);
          expect(visible.singleWhere((r) => r.revision == 5).open, isNull);
        }
        final standalone = visible.where((r) => r.revision == null);
        expect(standalone.map((r) => r.locator), unorderedEquals(recents.map((e) => e.locator)));
        expect(standalone.map((r) => r.positionMs), unorderedEquals(recents.map((e) => e.lastPosition.inMilliseconds)));
        for (final row in standalone) {
          if (mode == 'local') {
            expect(row.detail, '本地视频');
            if (row.open == null) expect(row.disabledReason, '本地文件不可用');
          } else {
            expect(row.detail, '远程记录');
            expect(row.disabledReason, '远程记录无法直接续播');
            expect(row.open, isNull);
          }
        }
        if (mode == 'local') expect(standalone.where((r) => r.open != null), hasLength(1));
        if (mode == 'wrong source' || mode == 'changed' || mode == 'disabled' || mode == 'offline') {
          expect(visible.singleWhere((r) => r.revision == 5).open, isNull);
        }
        if (mode == 'different bookmark') expect(visible.singleWhere((r) => r.revision == 5).positionMs, 61126);
      }
    });
  }

  test('committed preference can precede revision while live apply waits', () async {
    final old = await readWorkspaceCatalog(repo);
    final revision = library.catalogRevisionListenable.value;
    final write = library.saveSeriesPreference('show', const SeriesPreference(slotRef: '2'));
    await applied.future;
    try {
      final latest = await readWorkspaceCatalog(repo);
      expect(library.catalogRevisionListenable.value, revision);
      expect(library.activityListenable.value, isNull);
      expect(old.data.preferencesByResolvedSeries['show'], isNull);
      expect(latest.data.preferencesByResolvedSeries['show']?.slotRef, '2');
    } finally {
      release.complete();
      await write;
    }
    expect(library.catalogRevisionListenable.value, revision + 1);
  });
  test('unchanged watermarks do not acknowledge a queued history write', () async {
    final store = LocalWatchHistoryStore(repository: repo);
    addTearDown(store.close);
    await store.load();
    final old = await readWorkspaceCatalog(repo);
    final hot = await readWorkspaceCatalog(repo);
    expect(hot.data.episodesByResolvedSeries['show']!.map((e) => e.episodeKey),
        old.data.episodesByResolvedSeries['show']!.map((e) => e.episodeKey));
    expect(store.entries, isEmpty);
    final ready = Completer<void>();
    final gate = Completer<void>();
    final holding = repo.m4Transaction((tx) async {
      ready.complete();
      await gate.future;
    });
    await ready.future;
    final revision = library.catalogRevisionListenable.value;
    var committed = false;
    final write = store.upsert(RecentWatchEntry(
      locator: p.join(dir.path, 'recent.mkv'), displayTitle: 'Recent', episodeKey: 's01e01',
      lastPosition: const Duration(minutes: 2), duration: Duration.zero, lastOpenedAt: at,
    )).then((_) => committed = true);
    try {
      await Future<void>.delayed(Duration.zero);
      expect(committed, isFalse);
      expect(library.catalogRevisionListenable.value, revision);
      expect(library.activityListenable.value, isNull);
    } finally {
      gate.complete();
      await holding;
      await write;
    }
    await store.flush();
    expect((await repo.readSnapshot((v) => v.watchHistory())), hasLength(1));
    expect(library.catalogRevisionListenable.value, revision);
    expect(library.activityListenable.value, isNull);
  });

  test('favorites mutate outside catalog revision and activity', () async {
    final revision = library.catalogRevisionListenable.value;
    expect((await readWorkspaceCatalog(repo)).favorites, isEmpty);
    await repo.addStreamFavorite(workId: 'bangumi:77', label: 'Show',
        payload: const {'id': 77, 'name': 'Show'}, now: at);
    expect((await readWorkspaceCatalog(repo)).favorites.single.workId, 'bangumi:77');
    expect(library.catalogRevisionListenable.value, revision);
    expect(library.activityListenable.value, isNull);
    await repo.removeStreamFavorite('bangumi:77');
    expect((await readWorkspaceCatalog(repo)).favorites, isEmpty);
    expect(library.catalogRevisionListenable.value, revision);
    expect(library.activityListenable.value, isNull);
  });
}
