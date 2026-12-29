import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart'
    show WorkspaceLibraryCoordinator, readWorkspaceCatalog;
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/index.dart';

const episode = 'S01E03';
final stamp = DateTime.utc(2026, 1, 1);

class _Catalog extends Fake implements LibraryCatalogRepository {
  final view = _View();
  int snapshots = 0;

  @override
  Future<T> readCatalogSnapshot<T>(
    Future<T> Function(LibraryCatalogSnapshot view) read,
  ) {
    snapshots++;
    return read(view);
  }
}

class _View extends Fake implements LibraryCatalogSnapshot {
  int scans = 0;
  final queried = <String>[];
  final source = SourceItemRef(
    endpointId: 'local',
    providerItemId: 'three',
    kind: MediaSourceKind.localFile,
    seriesCanonicalId: 'alias',
    episodeKey: episode,
  );

  @override
  Future<List<IdentityOverride>> overrides() async => [
    IdentityOverride(
      overrideId: 'merge',
      sequence: 1,
      kind: IdentityOverrideKind.merge,
      fromSeriesId: 'alias',
      toSeriesId: 'canonical',
      createdAt: stamp,
    ),
  ];

  @override
  Future<List<LibrarySeriesRecord>> series() async {
    scans++;
    return [
      for (final id in ['canonical', 'alias', 'other'])
        LibrarySeriesRecord(
          canonicalId: id,
          displayTitle: 'Title $id',
          createdAt: stamp,
          updatedAt: stamp,
        ),
    ];
  }

  @override
  Future<List<LibraryEpisodeRecord>> episodes(String id) async {
    queried.add(id);
    if (id != 'alias') return [];
    return [
      LibraryEpisodeRecord(
        seriesCanonicalId: id,
        episodeKey: episode,
        title: 'Episode three',
        updatedAt: stamp,
        episodeNumber: 3,
        lastPositionMs: 34000,
        durationMs: 120000,
      ),
    ];
  }

  @override
  Future<List<SourceItemRef>> sourcesForEpisode(String id, String key) async {
    expect((id, key), ('canonical', episode));
    return [source];
  }

  @override
  Future<Map<SourceItemKey, SourceItemFacts>> factsForKeys(
    Iterable<SourceItemKey> keys,
  ) async {
    expect(keys.single, source.key);
    return {};
  }

  @override
  Future<List<MediaSourceEndpoint>> endpoints() async => [];

  @override
  Future<SeriesPreference?> resolvedPreference(String id) async {
    expect(id, 'canonical');
    return null;
  }
}

void main() {
  group('exit catalog freshness', () {
    late SqliteLibraryRepository repo;
    late WorkspaceLibraryCoordinator library;
    late Completer<void> applied;
    late Completer<void> release;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('vela-exit-');
      addTearDown(() => dir.delete(recursive: true));
      final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
      repo = await SqliteLibraryRepository.open(data);
      addTearDown(repo.close);
      applied = Completer<void>();
      release = Completer<void>();
      library = WorkspaceLibraryCoordinator(
        catalogRepository: repo,
        dataDir: data,
        onSeriesPreferenceUpdated: (_) {
          applied.complete();
          return release.future;
        },
      );
      addTearDown(library.dispose);
      await repo.m4Transaction((tx) async {
        await tx.putSeries(
          LibrarySeriesRecord(
            canonicalId: 'show',
            displayTitle: 'Show',
            createdAt: stamp,
            updatedAt: stamp,
          ),
        );
        await tx.putEpisode(
          LibraryEpisodeRecord(
            seriesCanonicalId: 'show',
            episodeKey: episode,
            title: 'Episode',
            updatedAt: stamp,
          ),
        );
      });
    });

    void unchanged() {
      expect(library.catalogRevisionListenable.value, 0);
      expect(library.activityListenable.value, isNull);
    }

    test(
      'a new favorite and its removal are invisible to both signals',
      () async {
        expect((await readWorkspaceCatalog(repo)).favorites, isEmpty);
        await repo.addStreamFavorite(
          workId: 'bangumi:77',
          label: 'Show',
          payload: const {'id': 77, 'name': 'Show'},
          now: stamp,
        );
        expect(
          (await readWorkspaceCatalog(repo)).favorites.single.workId,
          'bangumi:77',
        );
        unchanged();
        await repo.removeStreamFavorite('bangumi:77');
        expect((await readWorkspaceCatalog(repo)).favorites, isEmpty);
        unchanged();
      },
    );

    test(
      'committed preference precedes revision until live apply finishes',
      () async {
        final old = await readWorkspaceCatalog(repo);
        final write = library.saveSeriesPreference(
          'show',
          const SeriesPreference(slotRef: '2'),
        );
        await applied.future;
        try {
          final latest = await readWorkspaceCatalog(repo);
          expect(old.data.preferencesByResolvedSeries['show'], isNull);
          expect(latest.data.preferencesByResolvedSeries['show']?.slotRef, '2');
          unchanged();
        } finally {
          release.complete();
          await write;
        }
        expect(library.catalogRevisionListenable.value, 1);
      },
    );

    test(
      'pending progress and title writes are invisible even after flush',
      () async {
        final store = LocalWatchHistoryStore(repository: repo);
        addTearDown(store.close);
        await store.load();
        final ready = Completer<void>();
        final gate = Completer<void>();
        final holding = repo.m4Transaction((tx) async {
          ready.complete();
          await gate.future;
        });
        await ready.future;
        var committed = false;
        final write = store
            .upsert(
              RecentWatchEntry(
                locator: 'recent.mkv',
                displayTitle: 'Recent',
                episodeKey: episode,
                lastPosition: const Duration(minutes: 2),
                duration: Duration.zero,
                lastOpenedAt: stamp,
              ),
            )
            .then((_) => committed = true);
        final title = store.setManualTitle(episode, 'Edited');
        try {
          await Future<void>.delayed(Duration.zero);
          expect(store.entries.single.lastPosition.inSeconds, 120);
          expect(committed, isFalse);
          expect(store.getManualTitle(episode), isNull);
          unchanged();
        } finally {
          gate.complete();
          await holding;
          await write;
          await title;
        }
        await store.flush();
        await repo.readSnapshot((v) async {
          expect((await v.watchHistory()).single.lastPositionMs, 120000);
          expect((await v.displayOverrides())[episode], 'Edited');
        });
        unchanged();
      },
    );

    test('a changed source can have the same revision and activity', () async {
      await repo.catalogTransaction((tx) async {
        await tx.putEndpoint(
          MediaSourceEndpoint(
            endpointId: 'disk',
            displayName: 'Disk',
            kind: MediaSourceKind.localFile,
            baseUri: Uri.parse('file:///media/'),
          ),
        );
      });
      for (final path in ['first.mkv', 'replacement.mkv']) {
        await repo.catalogTransaction(
          (tx) => tx.putSourceItem(
            SourceItemRef(
              endpointId: 'disk',
              providerItemId: 'id',
              kind: MediaSourceKind.localFile,
              locator: path,
              seriesCanonicalId: 'show',
              episodeKey: episode,
            ),
          ),
        );
        final projection = await readWorkspaceCatalog(repo);
        expect(projection.data.allSourceItems.single.locator, path);
        unchanged();
      }
    });
  });

  for (final failed in [false, true]) {
    test('one series read for projected plan, source failed=$failed', () async {
      final repo = _Catalog();
      final coordinator = WorkspaceLibraryCoordinator(catalogRepository: repo);
      addTearDown(coordinator.dispose);
      final plan = (await coordinator.resolveEpisodePlaybackPlan(
        'alias',
        episode,
        failedSources: {if (failed) repo.view.source.key},
      ))!;
      expect(repo.snapshots, 1);
      expect(plan.logicalKey, LogicalEpisodeKey('canonical', episode));
      expect(plan.series?.displayTitle, 'Title canonical');
      expect(plan.episode?.seriesCanonicalId, 'canonical');
      expect(plan.episode?.title, 'Episode three');
      expect(plan.episode?.lastPositionMs, 34000);
      expect(plan.episode?.durationMs, 120000);
      expect(repo.view.queried, ['canonical', 'alias']);
      expect(plan.candidates, [if (!failed) repo.view.source]);
      expect(repo.view.scans, 1, reason: 'reuse allSeries in this snapshot');
    });
  }

  test('ambiguous numeric key exits before scanning any series', () async {
    final repo = _Catalog();
    final coordinator = WorkspaceLibraryCoordinator(catalogRepository: repo);
    addTearDown(coordinator.dispose);
    expect(await coordinator.resolveEpisodePlaybackPlan('alias', '3'), isNull);
    expect(repo.view.scans, 0);
    expect(repo.view.queried, isEmpty);
  });
}
