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
