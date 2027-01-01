import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeDanmakuPipeline,
    ControlCenterFakeMediaProvider, ControlCenterFakePlayerBackend,
    ControlCenterFakeQualityEngine, kTestRuntimeConfig;

class _CountingCatalog implements LibraryM4Repository {
  _CountingCatalog(this.db);
  final SqliteLibraryRepository db;
  int reads = 0;

  @override
  Future<T> readM4Snapshot<T>(Future<T> Function(LibraryM4Snapshot) read) {
    reads++;
    return db.readM4Snapshot(read);
  }

  @override
  Future<T> readCatalogSnapshot<T>(Future<T> Function(LibraryCatalogSnapshot) read) {
    reads++;
    return db.readCatalogSnapshot(read);
  }

  @override
  Future<T> m4Transaction<T>(Future<T> Function(LibraryM4Transaction) write) =>
      db.m4Transaction(write);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late VelaDataDir data;
  late DesktopLibrary library;
  late _CountingCatalog catalog;
  late WorkspaceShellCoordinator shell;
  final now = DateTime.utc(2026, 10, 1);

  setUp(() async {
    final temp = await Directory.systemTemp.createTemp('vela_m4_catalog_');
    data = VelaDataDir.resolve({'LOCALAPPDATA': temp.path});
    library = DesktopLibrary(data);
    catalog = _CountingCatalog(await SqliteLibraryRepository.open(data));
    final controller = VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: ControlCenterFakePlayerBackend(),
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(stateFilePath: data.child('history.json')),
      settingsStore: AppSettingsStore(persistToDisk: false),
      library: library, catalogRepository: catalog, dataDir: data,
    );
    shell = WorkspaceShellCoordinator(
      controller: controller,
      appearanceStore: AppearanceStore(file: File(data.child('appearance.json'))),
      allowRemoteCoverFetch: false, allowFrameExtraction: false,
    )..attach();
    addTearDown(() async {
      shell.dispose();
      controller.dispose();
      await library.close();
      await catalog.db.close();
      await temp.delete(recursive: true);
    });
  });

  Future<void> seed(int count) => catalog.db.m4Transaction((tx) async {
    for (var i = 0; i < count; i++) {
      await tx.putSeries(LibrarySeriesRecord(
        canonicalId: 'show-$i', displayTitle: '动画 $i', originalTitle: 'Show $i',
        externalIds: i < 4 ? {'bangumi': '123'} : {},
        createdAt: now.add(Duration(days: i)), updatedAt: now,
      ));
      await tx.putEpisode(LibraryEpisodeRecord(
        seriesCanonicalId: 'show-$i', episodeKey: i == 2 ? 'sp_02' : 'ep_main',
        title: '片名', lastWatchedAt: i == 0 ? now : null,
        lastPositionMs: i == 0 ? 12345 : 0, updatedAt: now,
      ));
    }
    await tx.setManualBangumiBinding('series:show-0', ManualBangumiSeriesBinding(
      seriesScopeKey: 'series:show-0', bangumiSubjectId: 123,
      bangumiChineseTitle: '动画 0', bangumiOriginalTitle: 'Show 0',
      updatedAtUtcIso: now.toIso8601String(),
    ));
  });

  test('249 series use one catalog snapshot', () async {
    await seed(249);
    await shell.refresh();
    expect(shell.libraryItems.length, 249);
    expect(catalog.reads, 1);
    expect(shell.lastRefreshSnapshotCount, 1);
    expect(shell.lastRefreshElapsed, greaterThan(Duration.zero));
    // ignore: avoid_print
    print('249 series: ${catalog.reads} snapshot, ${shell.lastRefreshElapsed.inMicroseconds} us');
    expect(shell.libraryItems.map((s) => s.canonicalId).toSet(), hasLength(249));
    expect(shell.heroItems, hasLength(4));
    expect(shell.heroItems.map((s) => s.seriesCanonicalId).toSet(), hasLength(4));
    expect(shell.showSharedBangumiWarning, isTrue);
    shell.dismissSharedBangumiWarning();
    expect(shell.showSharedBangumiWarning, isFalse);
    await shell.resetAutoMatchedMetadata();
    await catalog.db.readM4Snapshot((view) async {
      expect(await view.findSharedAutoBangumiIds(), isEmpty);
      expect((await view.manualBangumiBindings()).values.single.bangumiSubjectId, 123);
      expect((await view.episodes('show-0')).single.lastPositionMs, 12345);
    });
  });

  test('watched comes first then unwatched by descending addition', () async {
    await seed(5);
    await shell.refresh();
    expect(shell.libraryItems.map((s) => s.canonicalId),
        ['show-0', 'show-4', 'show-3', 'show-2', 'show-1']);
    expect(shell.libraryItems.first.isMovie, isTrue);
    expect(shell.paletteSeries.first.keywords, contains('Show 0'));
    expect(shell.libraryItems.first.matchesQuery('show 0'), isTrue);
    expect(shell.libraryItems.first.matchesQuery('动画'), isTrue);
    expect(shell.libraryItems.where(WorkspaceLibraryFilter.unmatchedOnly.accepts), hasLength(1));
    expect(shell.libraryItems.where(WorkspaceLibraryFilter.hideSpecialOnly.accepts), hasLength(4));
    expect(shell.libraryItems.where(WorkspaceLibraryFilter.noCoverOnly.accepts), hasLength(1));
    expect(
      shell.libraryItems
          .where((s) => s.canonicalId != 'show-4')
          .every((s) => s.remoteCoverUrl?.contains('/v0/subjects/') ?? false),
      isTrue,
    );
  });

  test('late workspace JSON cannot undo a user edit or lose untouched preferences', () async {
    await DesktopLibrary(data).saveWorkspacePreferences(const ProfileWorkspacePreferences(
      libraryFilter: 'local', librarySort: 'title', libraryViewMode: 'list',
    ));
    final loading = library.loadWorkspacePreferences();
    shell.setLibrarySort(WorkspaceLibrarySort.recentlyAdded);
    await loading;
    await shell.flushWorkspacePreferences();
    expect(shell.librarySort, WorkspaceLibrarySort.recentlyAdded);
    expect(shell.libraryFilter, WorkspaceSourceFilter.local);
    final reopened = DesktopLibrary(data);
    await reopened.loadWorkspacePreferences();
    expect(reopened.workspacePreferences, const ProfileWorkspacePreferences(
      libraryFilter: 'local', librarySort: 'recentlyAdded', libraryViewMode: 'list',
    ));
    shell.setLibraryViewMode(WorkspaceLibraryViewMode.grid);
    shell.setLibrarySort(WorkspaceLibrarySort.title);
    shell.setLibraryFilter(WorkspaceSourceFilter.all);
    await shell.flushWorkspacePreferences();
    final again = DesktopLibrary(data);
    await again.loadWorkspacePreferences();
    expect(again.workspacePreferences, const ProfileWorkspacePreferences(librarySort: 'title'));
  });
}
