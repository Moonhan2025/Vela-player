import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart' show ControlCenterFakeDanmakuPipeline,
    ControlCenterFakeQualityEngine, kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import 'shell_osd_v091_wiring_test.dart' show thumbnailShellApp;

const _series = 'kusuriya';
const _title = 'Kusuriya no Hitorigoto';

LogicalEpisodeKey _key(int n) => LogicalEpisodeKey(
  _series, 's0${n <= 24 ? 1 : 2}e${n.toString().padLeft(2, '0')}',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late SqliteLibraryRepository repo;
  late bool closed;
  late MultiSourceTestBackend backend;
  late VelaPlayerController player;
  late LocalWatchHistoryStore history;
  late int elapsedMs;

  LibraryScanItem episode(String key, int season, int? number, {
    String series = _series, String? filename,
  }) {
    final file = File(p.join(root.path, season == 1 ? '第一季' : '第二季', filename ?? '$key.mkv'))
      ..createSync(recursive: true);
    final source = SourceItemRef(
      endpointId: 'local', providerItemId: file.path,
      kind: MediaSourceKind.localFile, locator: file.path,
      seriesCanonicalId: series, episodeKey: key,
    );
    return (
      item: source,
      facts: SourceItemFacts(sourceKey: source.key,
          availability: SourceItemAvailability.available, directPlay: true),
      metadata: EpisodeMetadataPatch(
        seriesCanonicalId: series, episodeKey: key, title: '故事 $key',
        seasonNumber: season, episodeNumber: number, durationMs: 1440000,
      ),
    );
  }

  Future<void> scan(List<LibraryScanItem> items) => repo.catalogTransaction(
    (tx) => tx.applyScanBatch(LibraryScanBatch(
      endpointId: 'local', scanSessionId: 'scan', items: items,
    )),
  );

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vela_w2c_');
    addTearDown(() => root.delete(recursive: true));
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    repo = await SqliteLibraryRepository.open(data);
    closed = false;
    addTearDown(() async {
      if (!closed) await repo.close();
    });
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) async {
      await tx.putEndpoint(MediaSourceEndpoint(
        endpointId: 'local', kind: MediaSourceKind.localFile,
        protocol: MediaSourceProtocol.localDirectory, displayName: '本地',
        baseUri: Uri.directory(root.path),
      ));
      await tx.putSeries(LibrarySeriesRecord(
        canonicalId: _series, displayTitle: _title, createdAt: now, updatedAt: now,
      ));
    });
    await scan([
      for (var n = 40; n >= 1; n--)
        episode(_key(n).episodeKey, n <= 24 ? 1 : 2, n),
    ]);
    backend = MultiSourceTestBackend();
    history = LocalWatchHistoryStore(persistToDisk: false);
    elapsedMs = 0;
    final local = LocalFileMediaSourceProvider(historyStore: history);
    player = VelaPlayerController(
      playerBackend: backend, runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: local, identityResolver: local, historyStore: history,
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo, credentialStore: MemoryCredentialStore(), dataDir: data,
      watchElapsedMs: () => elapsedMs,
    );
    addTearDown(player.dispose);
    await player.initialize();
  });

  const gapId = 'gap';
  final eleven = LogicalEpisodeKey(gapId, 's01e11');
  final thirteen = LogicalEpisodeKey(gapId, 's01e13');
  Future<void> gapFixture({bool done = true}) async {
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) => tx.putSeries(LibrarySeriesRecord(
      canonicalId: gapId, displayTitle: 'Gap', createdAt: now, updatedAt: now,
    )));
    await scan([for (final n in [11, 13]) episode('s01e$n', 1, n, series: gapId,
        filename: 'Gap S01E$n.mkv')]);
    await repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
      episode: eleven, positionMs: done ? 1440000 : 600000,
      durationMs: 1440000, watchedMs: 600000, eof: done, revision: 1, updatedAt: now,
    )));
  }

  test('a series action exposes a missing twelve without starting thirteen', () async {
    await gapFixture();
    final plan = await player.workspaceLibrary.resolveSeriesAction(gapId);
    expect(plan.skippedGapFromEpisode, 12);
    expect(plan.episode?.episodeKey, thirteen.episodeKey);
    final result = await player.openSeriesAction(gapId);
    expect(result.succeeded, isFalse);
    expect(backend.openRequests, isEmpty);
    expect(result.message, contains('12'));
    await scan([episode('s01e12', 1, 12, series: gapId, filename: 'Gap S01E12.mkv')]);
    expect(backend.openRequests, isEmpty);
    expect((await player.openSeriesAction(gapId)).succeeded, isTrue);
    expect(player.multiSourcePlayback.activeLogicalEpisode?.episodeKey, 's01e12');
  });

  test('the end card and deferred auto action both stop at a gap, manual jump survives', () async {
    await gapFixture(done: false);
    expect((await player.openSeriesAction(gapId)).succeeded, isTrue);
    expect(player.multiSourcePlayback.activeLogicalEpisode, eleven);
    final coordinator = player.playbackQueueCoordinator;
    expect(coordinator.buildCompletedEndState().canAutoAdvance, isFalse);
    expect(coordinator.buildCompletedEndState().message, contains('12'));
    await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    expect(backend.openRequests, hasLength(1));
    await player.playNextLocalEpisode();
    expect(player.multiSourcePlayback.activeLogicalEpisode, thirteen);
    expect(backend.openRequests, hasLength(2));
  });

  test('stale explicit cut cannot fall through to the available copy', () async {
    final missing = SourceItemRef(
      endpointId: 'local', providerItemId: 'retired',
      kind: MediaSourceKind.localFile, locator: p.join(root.path, 'retired.mkv'),
      seriesCanonicalId: _series, episodeKey: _key(7).episodeKey,
    );
    final result = await player.openLogicalEpisode(_key(7), preferredSource: missing, lockSource: true);
    expect(result.succeeded, isFalse);
    expect(backend.openRequests, isEmpty);
    expect((await player.openLogicalEpisode(_key(7))).succeeded, isTrue);
  });

  void checkCurrent(int n) {
    expect(player.multiSourcePlayback.activeLogicalEpisode, _key(n));
    final queue = player.localQueueSnapshot();
    expect(queue.length, 40);
    expect(queue.currentIndex, n - 1);
    expect(queue.current!.logicalEpisodeKey, _key(n));
    expect(queue.current!.localPath, backend.openRequests.last.uri);
    expect(player.seriesPreference.activeSeriesId, _series);
  }

  // These tests feed subsequent clock/EOF samples directly to the coordinator.
  // Admit the real session first, including its asynchronous activity projection.
  Future<void> confirmLibraryVideo() async {
    backend.emitState(backend.currentState.copyWith(
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
      position: const Duration(milliseconds: 40),
    ));
    backend.emitState(backend.currentState.copyWith(position: const Duration(milliseconds: 80)));
    await player.multiSourcePlayback.drainPendingCommits();
  }

  test('P12 merged progress advances past a live transitive member revision', () async {
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) async {
      for (final id in ['alias', 'middle']) {
        await tx.putSeries(LibrarySeriesRecord(
          canonicalId: id, displayTitle: id, createdAt: now, updatedAt: now,
        ));
      }
    });
    await player.mergeSeries(fromId: 'alias', toId: 'middle');
    await player.mergeSeries(fromId: 'middle', toId: _series);
    expect((await player.openLogicalEpisode(_key(1))).succeeded, isTrue);
    await confirmLibraryVideo();
    // A late write after plan resolution must be visible inside the commit.
    await repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
      episode: LogicalEpisodeKey('alias', _key(1).episodeKey),
      positionMs: 80000, durationMs: 1440000, watchedMs: 80000,
      revision: 41, updatedAt: now,
    )));
    elapsedMs = 30000;
    await player.multiSourcePlayback.onPlaybackState(
      player.qaPlaybackGeneration,
      backend.currentState.copyWith(position: const Duration(seconds: 30)),
    );
    final projected = await player.workspaceLibrary.episodesForResolvedSeries(_series);
    final row = projected.singleWhere((e) => e.episodeKey == _key(1).episodeKey);
    expect(row.revision, 42);
    expect(row.lastPositionMs, 30000);
    final original = await repo.readCatalogSnapshot((v) => v.episodes('alias'));
    expect(original.single.lastPositionMs, 80000);
    await player.closeCurrentMedia();
  });

  test('P12 a split source has playable episode metadata and remains reversible', () async {
    final library = player.workspaceLibrary;
    final key = _key(2).episodeKey;
    final source = (await library.sourcesForEpisode(_series, key)).single;
    final split = await library.splitSourceItem(
      sourceKey: source.key, fromSeriesId: _series, toSeriesId: 'split',
      targetSeriesTitle: 'Split',
    );
    final rows = await repo.readCatalogSnapshot((v) => v.episodes('split'));
    expect(rows, hasLength(1));
    expect(rows.single.episodeKey, key);
    expect(rows.single.episodeNumber, 2);
    expect(rows.single.seasonNumber, 1);
    expect(rows.single.durationMs, 1440000);
    expect((await player.openSeriesAction('split')).succeeded, isTrue);
    expect(backend.openRequests.last.uri, source.locator);
    await player.closeCurrentMedia();
    await player.revertIdentityOverride(split.overrideId);
    expect((await library.sourcesForEpisode(_series, key)).single.key, source.key);
    expect(await library.sourcesForEpisode('split', key), isEmpty);
    final page = await library.querySeries(LibrarySeriesQuery());
    expect(page.items.map((s) => s.canonicalId), [_series]);
    expect(await library.episodesForResolvedSeries(_series), hasLength(40));
    expect((await library.querySeries(LibrarySeriesQuery(limit: 1))).hasMore, isFalse);
    expect((await library.querySeries(LibrarySeriesQuery(search: 'Split'))).items, isEmpty);

    await repo.catalogTransaction((tx) async {
      await tx.patchEpisodeMetadata(EpisodeMetadataPatch(
        seriesCanonicalId: 'split', episodeKey: key, title: 'Existing',
      ));
      await tx.commitProgress(ProgressCommit(
        episode: LogicalEpisodeKey('split', key), positionMs: 90000,
        durationMs: 1440000, watchedMs: 90000, revision: 9, updatedAt: DateTime.utc(2026),
      ));
    });
    final repeated = await library.splitSourceItem(
      sourceKey: source.key, fromSeriesId: _series, toSeriesId: 'split',
    );
    final existing = (await library.episodesForResolvedSeries('split')).single;
    expect(existing.title, 'Existing');
    expect(existing.revision, 9);
    expect(existing.lastPositionMs, 90000);
    await library.revertIdentityOverride(repeated.overrideId);
    expect((await library.querySeries(LibrarySeriesQuery())).items.single.canonicalId, _series);
    final saved = await repo.readCatalogSnapshot((v) => v.episodes('split'));
    expect(saved.single.lastPositionMs, 90000);
    expect(saved.single.revision, 9);
  });

  test('R2 grid and pages retain existing cards and follow nested splits and merges', () async {
    final library = player.workspaceLibrary;
    final shell = WorkspaceShellCoordinator(
      controller: player,
      appearanceStore: AppearanceStore(file: File(p.join(root.path, 'appearance.json'))),
      allowRemoteCoverFetch: false, allowFrameExtraction: false,
    );
    addTearDown(shell.dispose);
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) => tx.putSeries(LibrarySeriesRecord(
      canonicalId: 'empty', displayTitle: 'Empty', createdAt: now, updatedAt: now,
    )));
    final key = _key(2).episodeKey;
    final source = (await library.sourcesForEpisode(_series, key)).single;
    Future<IdentityOverride> split(String from, String to) => library.splitSourceItem(
      sourceKey: source.key, fromSeriesId: from, toSeriesId: to, targetSeriesTitle: to,
    );
    Future<void> checkCards(List<String> expected) async {
      await shell.refresh();
      expect(shell.libraryItems.map((s) => s.canonicalId), unorderedEquals(expected));
      expect(shell.seriesCount, expected.length);
      final page = await library.querySeries(LibrarySeriesQuery());
      expect(page.items.map((s) => s.canonicalId), unorderedEquals(expected));
    }

    final intoExisting = await split(_series, 'empty');
    await library.revertIdentityOverride(intoExisting.overrideId);
    await checkCards([_series, 'empty']);
    final first = await split(_series, 'first');
    await repo.catalogTransaction((tx) async {
      final row = (await tx.series()).singleWhere((s) => s.canonicalId == 'first');
      await tx.putSeries(row.renamed('Renamed', now));
    });
    await checkCards([_series, 'empty', 'first']);
    final second = await split('first', 'second');
    await checkCards([_series, 'empty', 'second']);
    await library.revertIdentityOverride(second.overrideId);
    await checkCards([_series, 'empty', 'first']);
    final merge = await library.mergeSeries(fromSeriesId: _series, toSeriesId: 'first');
    await library.revertIdentityOverride(first.overrideId);
    await checkCards(['first', 'empty']);
    await library.revertIdentityOverride(merge.overrideId);
    await checkCards([_series, 'empty']);
  });

  test('P12 selecting a library episode saves the outgoing standalone file', () async {
    final file = File(p.join(root.path, 'standalone.mkv'))..writeAsBytesSync([1]);
    await player.openMediaItem(MediaItem(
      id: 'standalone', providerId: 'local', kind: MediaSourceKind.localFile,
      displayTitle: 'Standalone', locator: file.path,
    ));
    const position = Duration(seconds: 77);
    backend.emitState(backend.currentState.copyWith(position: position,
        tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)]));
    expect(history.findByLocator(file.path)?.lastPosition, isNot(position));
    expect((await player.openLogicalEpisode(_key(1))).succeeded, isTrue);
    expect(history.findByLocator(file.path)?.lastPosition, position);
    final first = backend.openRequests.last.uri;
    expect((await player.openLogicalEpisode(_key(2))).succeeded, isTrue);
    expect(history.findByLocator(first), isNull);
    await player.closeCurrentMedia();
  });

  test('P12 closing on the admission tick waits for both EOF events', () async {
    expect((await player.openLogicalEpisode(_key(1))).succeeded, isTrue);
    await confirmLibraryVideo();
    final activity = player.workspaceLibrary.activityListenable;
    final before = activity.value!.seq;
    elapsedMs = 30000;
    final eof = player.multiSourcePlayback.onPlaybackState(
      player.qaPlaybackGeneration,
      backend.currentState.copyWith(
        status: PlaybackStatus.completed, position: const Duration(seconds: 30),
      ),
    );
    await player.multiSourcePlayback.finishActiveSession();
    final committedAtClose = activity.value!.seq - before;
    await eof;
    expect(committedAtClose, 2);
    final rows = await repo.readCatalogSnapshot((v) => v.episodes(_series));
    final row = rows.singleWhere((e) => e.episodeKey == _key(1).episodeKey);
    expect(row.revision, 2);
    expect(row.completed, isTrue);
    await player.closeCurrentMedia();
  });

  test('P12 synchronous listener can close the session at EOF', () async {
    expect((await player.openLogicalEpisode(_key(1))).succeeded, isTrue);
    await confirmLibraryVideo();
    final playback = player.multiSourcePlayback;
    final activity = player.workspaceLibrary.activityListenable;
    final before = activity.value!.seq;
    Future<int>? atClose;
    void closeWhenEligible() {
      if (playback.activeSessionNotifier.value?.eligible == true) {
        atClose = playback.finishActiveSession().then((_) => activity.value!.seq - before);
      }
    }
    playback.activeSessionNotifier.addListener(closeWhenEligible);
    elapsedMs = 30000;
    await playback.onPlaybackState(
      player.qaPlaybackGeneration,
      backend.currentState.copyWith(
        status: PlaybackStatus.completed, position: const Duration(seconds: 30),
      ),
    );
    playback.activeSessionNotifier.removeListener(closeWhenEligible);
    expect(await atClose, 2);
    final rows = await repo.readCatalogSnapshot((v) => v.episodes(_series));
    expect(rows.singleWhere((e) => e.episodeKey == _key(1).episodeKey).revision, 2);
    await player.closeCurrentMedia();
  });

  test('series action builds all 40 logical entries across both folders', () async {
    expect((await player.openSeriesAction(_series)).succeeded, isTrue);
    checkCurrent(1);
    final entries = player.localQueueSnapshot().entries;
    expect(entries.map((e) => e.logicalEpisodeKey), [for (var n = 1; n <= 40; n++) _key(n)]);
    expect(entries[24].localPath, contains('第二季'));
    expect(entries[24].seasonNumber, 2);
    expect(entries[24].episodeNumber, 25);
    expect(entries[24].seriesDisplayTitle, _title);
    expect(entries[24].episodeDisplayTitle, '故事 s02e25');
    expect(entries[24].duration, const Duration(minutes: 24));
  });

  test('explicit edition beats same endpoint and remains preferred on drawer reopen', () async {
    final first = _key(1).episodeKey;
    await scan([episode(first, 1, 1, filename: 'Z - alternate.mkv')]);
    final shell = WorkspaceShellCoordinator(
      controller: player,
      appearanceStore: AppearanceStore(file: File(p.join(root.path, 'appearance.json'))),
      allowRemoteCoverFetch: false, allowFrameExtraction: false,
    );
    addTearDown(shell.dispose);
    await shell.refresh();
    await shell.openSeriesDrawer(_series);
    final row = shell.drawerModel!.episodes.first;
    expect(row.sources, hasLength(2));
    final wanted = row.sources.last.sourceKey;
    await shell.selectDrawerSource(wanted);
    await shell.playDrawerEpisode(row);
    expect(player.multiSourcePlayback.activeSource?.key, wanted);
    await player.closeCurrentMedia();
    await shell.openSeriesDrawer(_series);
    await shell.playDrawerPrimary(shell.drawerModel!);
    expect(player.multiSourcePlayback.activeSource?.key, wanted);
    await player.closeCurrentMedia();
  });

  test('matching moved file supplies hash and identity without a second seek', () async {
    final file = File(p.join(root.path, '第一季', 's01e01.mkv'));
    await file.writeAsBytes([1, 2, 3, 4]);
    final hash = await LocalFileMediaSourceProvider.computePartial16MbMd5(file.path);
    expect(hash, isNotNull);
    await history.upsert(RecentWatchEntry(
      locator: p.join(root.path, 'old.mkv'), displayTitle: _title,
      episodeKey: 'old', lastPosition: const Duration(seconds: 850),
      duration: const Duration(minutes: 24), lastOpenedAt: DateTime.utc(2026),
      partialHash16Mb: hash, bangumiSubjectId: 8675, episodeNumber: 1,
    ));
    await player.openLogicalEpisode(_key(1), startPositionMs: 321000);
    expect(player.currentIdentity?.partialFileHash16Mb, hash);
    expect(player.currentIdentity?.series.bangumiId, 8675);
    expect(player.currentIdentity?.series.librarySeriesId, _series);
    expect(backend.currentState.position, const Duration(seconds: 321));
    await player.closeCurrentMedia();
  });

  test('legacy history observes auto resume while explicit targets remain exact', () async {
    final legacy = (positionMs: 936000, at: DateTime.utc(2026));
    await player.openLogicalEpisode(_key(1), legacyBookmark: legacy);
    expect(backend.openRequests.last.startPosition, const Duration(seconds: 931));
    await player.closeCurrentMedia();
    await player.setPlaybackPreferences(
        player.playbackPreferencesNotifier.value.copyWith(autoResumeLastPosition: false));
    await player.openLogicalEpisode(_key(2), legacyBookmark: legacy);
    expect(backend.openRequests.last.startPosition, Duration.zero);
    await player.closeCurrentMedia();
    await player.openLogicalEpisode(_key(2), startPositionMs: 321000);
    expect(backend.openRequests.last.startPosition, const Duration(seconds: 321));
    await player.closeCurrentMedia();
  });

  for (final tail in [false, true]) {
    test('terminal ED survives close while keeping true position, later scene=$tail', () async {
      backend.chaptersJson = '[{"title":"Main","time":0},{"title":"ED","time":1350}'
          '${tail ? ',{"title":"Part C","time":1430}' : ''}]';
      await player.openLogicalEpisode(_key(1));
      await confirmLibraryVideo();
      await pumpEventQueue();
      expect(player.chaptersListenable.value[1].kind, ChapterSegmentKind.ending);
      await player.seekTo(const Duration(seconds: 1325));
      for (final position in [1325, 1355]) {
        elapsedMs += 30000;
        await player.multiSourcePlayback.onPlaybackState(
          player.qaPlaybackGeneration,
          backend.currentState.copyWith(position: Duration(seconds: position)),
        );
      }
      await player.closeCurrentMedia();
      final row = (await repo.readCatalogSnapshot((v) => v.episodes(_series)))
          .singleWhere((e) => e.episodeKey == _key(1).episodeKey);
      expect(row.completed, isFalse);
      expect(row.lastPositionMs, 1355000);
      final action = await player.workspaceLibrary.resolveSeriesAction(_series);
      expect(action.episode?.episodeKey, _key(tail ? 1 : 2).episodeKey);
      await player.openLogicalEpisode(_key(1));
      expect(backend.openRequests.last.startPosition, const Duration(seconds: 1355));
      await player.closeCurrentMedia();
    });
  }

  test('next, previous and direct selection retain the logical session', () async {
    await player.saveSeriesPreference(_series, const SeriesPreference(audioLanguage: 'ja'));
    await repo.catalogTransaction((tx) => tx.commitProgress(ProgressCommit(
      episode: _key(25), positionMs: 65000, durationMs: 1440000,
      watchedMs: 65000, revision: 1, updatedAt: DateTime.utc(2026),
    )));
    await player.openLogicalEpisode(_key(24));
    await player.playNextLocalEpisode();
    checkCurrent(25);
    expect(player.seriesPreference.activePreference?.audioLanguage, 'ja');
    expect(backend.openRequests.last.startPosition, const Duration(seconds: 60));
    final saved = await repo.readCatalogSnapshot((view) => view.episodes(_series));
    expect(saved.firstWhere((e) => e.episodeKey == _key(25).episodeKey).lastPositionMs, 65000);
    await player.playPreviousLocalEpisode();
    checkCurrent(24);
    await player.playLocalQueueIndex(39);
    checkCurrent(40);
  });

  test('merged aliases share one queue and unnumbered features use natural order', () async {
    final now = DateTime.utc(2026);
    await repo.catalogTransaction((tx) => tx.putSeries(LibrarySeriesRecord(
      canonicalId: 'alias', displayTitle: 'Season 3', createdAt: now, updatedAt: now,
    )));
    await scan([
      episode('ep_a', 3, null, series: 'alias', filename: 'Part 10.mkv'),
      episode('ep_z', 3, null, series: 'alias', filename: 'Part 2.mkv'),
      episode('s02e25', 2, 25, series: 'alias', filename: 'alternate.mkv'),
    ]);
    await player.mergeSeries(fromId: 'alias', toId: _series);
    await player.openLogicalEpisode(LogicalEpisodeKey('alias', 'ep_z'));
    final queue = player.localQueueSnapshot();
    expect(queue.length, 42);
    expect(queue.currentIndex, 40);
    expect(queue.current!.logicalEpisodeKey, LogicalEpisodeKey(_series, 'ep_z'));
    await player.playNextLocalEpisode();
    expect(player.multiSourcePlayback.activeLogicalEpisode, LogicalEpisodeKey(_series, 'ep_a'));
  });

  testWidgets('drawer exposes the 40 episodes, season, title and original file', (tester) async {
    await tester.runAsync(() => player.openLogicalEpisode(_key(24)));
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
      controller: player, onClose: () {},
    ))));
    await tester.pumpAndSettle();
    expect(find.text(_title), findsOneWidget);
    expect(find.text('选集队列 · 共 40 集'), findsOneWidget);
    expect(tester.widget<ListView>(find.byType(ListView)).childrenDelegate.estimatedChildCount, 24);
    Finder row(int i) => find.byKey(ValueKey('queue-entry-$i'));
    final list = find.descendant(of: find.byType(ListView), matching: find.byType(Scrollable)).first;
    await tester.scrollUntilVisible(row(23), 300, scrollable: list);
    expect(find.descendant(of: row(23), matching: find.text('正在播放')), findsOneWidget);
    await tester.tap(find.text('第二季'));
    await tester.pumpAndSettle();
    expect(tester.widget<ListView>(find.byType(ListView)).childrenDelegate.estimatedChildCount, 16);
    await tester.ensureVisible(row(24));
    expect(find.text('第 25 集'), findsOneWidget);
    expect(find.text('故事 s02e25'), findsOneWidget);
    expect(find.byTooltip('s02e25.mkv'), findsOneWidget);
    await tester.scrollUntilVisible(row(39), 300, scrollable: list);
    expect(find.text('故事 s02e40'), findsOneWidget);
  });

  testWidgets('shell advances exactly once on S1E24 EOF into S2E25', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.runAsync(() async {
      await player.setAutoNextEnabled(true);
      await player.openLogicalEpisode(_key(24));
    });
    await tester.pumpWidget(thumbnailShellApp(VelaShellPage(
      controller: player, startupArgs: const ['skip'], imeGuard: const NoopImeGuard(),
    )));
    await tester.pump();
    expect(player.autoNextEnabled, isTrue);
    backend.emitState(backend.currentState.copyWith(
      position: backend.defaultDuration - const Duration(milliseconds: 500),
      tracks: const [TrackInfo(id: '1', type: TrackType.video, isSelected: true)],
    ));
    final done = backend.currentState.copyWith(status: PlaybackStatus.completed, position: backend.defaultDuration);
    backend.emitState(done);
    backend.emitState(done);
    Future<void> tick() async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
    }
    for (var i = 0; i < 150 && player.localQueueSnapshot().currentIndex != 24; i++) {
      await tick();
    }
    await tester.pumpWidget(const SizedBox.shrink());
    // Drain the shell's initial SQLite refresh before leaving the fake clock.
    repo.close().then((_) => closed = true);
    for (var i = 0; i < 100 && !closed; i++) {
      await tick();
    }
    expect(closed, isTrue);
    checkCurrent(25);
    expect(backend.openRequests, hasLength(2));
  });

  test('auto-next skips both special key styles unless disabled', () async {
    await scan([episode('sp_bonus', 1, null), episode('sp-extra', 2, null)]);
    await player.openLogicalEpisode(_key(40));
    final queue = player.localQueueSnapshot();
    expect(queue.currentIndex, 39);
    expect(queue.entries.skip(40).map((e) => e.isNonMainFeatureOverride), [true, true]);
    await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    expect(backend.openRequests, hasLength(1));
    await player.setPlaybackPreferences(player.playbackPreferencesNotifier.value
        .copyWith(skipNonMainFeatureOnAutoNext: false));
    await player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    expect(player.multiSourcePlayback.activeLogicalEpisode?.episodeKey, 'sp_bonus');
  });

  test('latest selection wins and close cancels pending library resolution', () async {
    await player.openLogicalEpisode(_key(1));
    await Future.wait([player.playLocalQueueIndex(4), player.playLocalQueueIndex(7)]);
    checkCurrent(8);
    final pending = player.playLocalQueueIndex(20);
    await player.closeCurrentMedia();
    await pending;
    expect(player.localQueueSnapshot().isEmpty, isTrue);
    expect(player.multiSourcePlayback.activeLogicalEpisode, isNull);
    expect(player.currentItem, isNull);
    expect(backend.openRequests, hasLength(2));
  });

  test('late EOF cannot supersede a pending manual selection', () async {
    await player.openLogicalEpisode(_key(2));
    final manual = player.playLocalQueueIndex(23);
    final auto = player.playNextLocalEpisode(silent: true, respectSkipNonMainFeature: true);
    await Future.wait([manual, auto]);
    checkCurrent(24);
  });

  test('home cancels a series action before its plan resolves', () async {
    final pending = player.openSeriesAction(_series);
    await player.closeCurrentMedia();
    expect((await pending).outcome, MultiSourcePlaybackOutcome.cancelled);
    expect(backend.openRequests, isEmpty);
    expect(player.localQueueSnapshot().isEmpty, isTrue);
  });

  test('single video drop replaces the library with local siblings', () async {
    await player.openLogicalEpisode(_key(24));
    final file = File(p.join(root.path, 'single.mkv'))..writeAsBytesSync([1, 2, 3]);
    await player.handleDroppedPaths([file.path]);
    final entry = player.localQueueSnapshot().entries.single;
    expect(p.basename(entry.localPath!), 'single.mkv');
    expect(entry.logicalEpisodeKey, isNull);
    expect(player.multiSourcePlayback.activeLogicalEpisode, isNull);
  });

  test('failed standalone drop cannot strand the previous series queue', () async {
    await player.openLogicalEpisode(_key(24));
    final file = File(p.join(root.path, 'broken.mkv'))..writeAsBytesSync([0]);
    backend.failOpenByUri[file.path.replaceAll('\\', '/')] =
        StateError('cannot open');
    await player.handleDroppedPaths([file.path]);
    expect(player.mediaVisible, isFalse);
    expect(player.localQueueSnapshot().isEmpty, isTrue);
  });
}
