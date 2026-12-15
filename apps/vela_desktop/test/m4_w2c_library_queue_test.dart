import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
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
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final local = LocalFileMediaSourceProvider(historyStore: history);
    player = VelaPlayerController(
      playerBackend: backend, runtimeConfig: kTestRuntimeConfig,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: local, identityResolver: local, historyStore: history,
      settingsStore: AppSettingsStore(persistToDisk: false),
      catalogRepository: repo, credentialStore: MemoryCredentialStore(), dataDir: data,
    );
    addTearDown(player.dispose);
    await player.initialize();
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
    expect(backend.openRequests.last.startPosition, const Duration(seconds: 65));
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
    expect(tester.widget<ListView>(find.byType(ListView)).childrenDelegate.estimatedChildCount, 40);
    Finder row(int i) => find.byKey(ValueKey('queue-entry-$i'));
    await tester.scrollUntilVisible(row(23), 300);
    expect(find.descendant(of: row(23), matching: find.text('正在播放')), findsOneWidget);
    await tester.ensureVisible(row(24));
    expect(find.text('S2 · 第 25 集'), findsOneWidget);
    expect(find.text('故事 s02e25'), findsOneWidget);
    expect(find.byTooltip('s02e25.mkv'), findsOneWidget);
    await tester.scrollUntilVisible(row(39), 300);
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
    final done = backend.currentState.copyWith(status: PlaybackStatus.completed);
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
