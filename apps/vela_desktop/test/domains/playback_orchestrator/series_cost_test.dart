import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/workspace_library_coordinator.dart';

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
