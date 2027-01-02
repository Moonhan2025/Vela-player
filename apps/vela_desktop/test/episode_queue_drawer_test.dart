import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';

class _QueueController implements VelaPlayerController {
  _QueueController(
    this.queue, {
    Map<String, MediaDisplayInfo> displayInfos =
        const <String, MediaDisplayInfo>{},
    this.recentEntries = const <String, RecentWatchEntry>{},
  }) : displayInfoListenable = ValueNotifier<
         Map<String, MediaDisplayInfo>
       >(displayInfos);

  final PlaybackQueue queue;
  final Map<String, RecentWatchEntry> recentEntries;
  final played = <int>[];
  @override
  PlaybackState playbackState = const PlaybackState(status: PlaybackStatus.playing);
  @override
  MediaItem? get currentItem => active ?? queue.current?.item;
  MediaItem? active;

  @override
  final ValueNotifier<Map<String, MediaDisplayInfo>> displayInfoListenable;

  @override
  String displayIdentityKeyFor(String path) => path;

  @override
  void requestDisplayInfoForPaths(List<String> rawPaths) {}

  @override
  PlaybackQueue localQueueSnapshot() => queue;

  @override
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      recentEntries[locator];

  @override
  Future<void> playLocalQueueIndex(int index) async => played.add(index);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PlaybackQueueEntry _entry(String path) => PlaybackQueueEntry(
  localPath: path,
  item: MediaItem(
    id: path,
    providerId: 'local',
    kind: MediaSourceKind.localFile,
    displayTitle: path,
    locator: path,
  ),
);

void main() {
  for (final changed in ['file', 'season', 'work', 'none']) {
    testWidgets('same locator does not leak progress on $changed replacement', (t) async {
      const locator = 'reused.mkv';
      MediaItem item(String change) => MediaItem(
        id: 'clip', providerId: 'disk', displayTitle: 'clip', kind: MediaSourceKind.localFile,
        locator: locator, metadata: {'localFileRevision': change == 'file' ? 'new' : 'original'},
        episodeIdentity: MediaEpisodeIdentity(
          episodeIndex: 10, episodeKey: change == 'season' ? 's01e10' : 's02e10',
          series: MediaIdentity(canonicalId: change == 'work' ? 'other' : 'story', title: 'Story'),
        ),
      );
      final player = _QueueController(PlaybackQueue(entries: [PlaybackQueueEntry(
        item: item('none'), localPath: locator, logicalEpisodeKey: LogicalEpisodeKey('story', 's02e10'),
      )], currentIndex: 0))
        ..active = item(changed)
        ..playbackState = const PlaybackState(status: PlaybackStatus.paused, currentUri: locator,
            position: Duration(seconds: 17), duration: Duration(seconds: 210));
      addTearDown(player.displayInfoListenable.dispose);
      await t.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
        controller: player, onClose: () {},
      ))));
      await t.pumpAndSettle();
      expect(find.text(changed == 'none' ? '正在播放 · 已看 8%' : '正在播放'), findsOneWidget);
      expect(player.played, isEmpty);
    });
  }
  for (final (state, uri, position, duration, badge) in [
    (PlaybackStatus.paused, 'now.mkv', 16958, 210000, ' · 已看 8%'),
    (PlaybackStatus.playing, 'now.mkv', 175583, 210000, ' · 已看 83%'),
    (PlaybackStatus.paused, 'now.mkv', 0, 210000, ''),
    (PlaybackStatus.opening, 'now.mkv', 16958, 210000, ' · 已看 6%'),
    (PlaybackStatus.paused, 'old.mkv', 16958, 210000, ' · 已看 6%'),
    (PlaybackStatus.paused, 'now.mkv', -1, 210000, ' · 已看 6%'),
    (PlaybackStatus.paused, 'now.mkv', 16958, 0, ' · 已看 6%'),
    (PlaybackStatus.paused, 'now.mkv', 211000, 210000, ' · 已看 6%'),
  ]) {
    testWidgets('current queue snapshot $state $uri $position/$duration', (t) async {
      const path = 'now.mkv';
      final player = _QueueController(
        PlaybackQueue(entries: [_entry(path), _entry('other.mkv')], currentIndex: 0),
        recentEntries: {for (final p in [path, 'other.mkv']) p: RecentWatchEntry(
          locator: p, episodeKey: p, displayTitle: p, lastPosition: const Duration(milliseconds: 12375),
          duration: const Duration(seconds: 210), lastOpenedAt: DateTime.utc(2026),
        )},
      )..playbackState = PlaybackState(status: state, currentUri: uri,
        position: Duration(milliseconds: position), duration: Duration(milliseconds: duration));
      addTearDown(player.displayInfoListenable.dispose);
      Future<void> show() async {
        await t.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
          controller: player, onClose: () {},
        ))));
        await t.pumpAndSettle();
      }
      await show();
      expect(find.text('正在播放$badge'), findsOneWidget);
      expect(find.textContaining('续播 00:12 · 6%'), findsOneWidget);
      player.active = _entry('other.mkv').item;
      await show();
      expect(find.text('正在播放 · 已看 6%'), findsOneWidget);
      expect(player.played, isEmpty);
    });
  }
  testWidgets('completed current episode ignores stale 55% drawer text', (tester) async {
    const path = 'last.mkv';
    final controller = _QueueController(PlaybackQueue(entries: [_entry(path)], currentIndex: 0),
      recentEntries: {path: RecentWatchEntry(
        locator: path, episodeKey: path, displayTitle: path,
        lastPosition: const Duration(milliseconds: 4958),
        duration: const Duration(seconds: 9), lastOpenedAt: DateTime.utc(2026),
      )},
    )..playbackState = const PlaybackState(
      status: PlaybackStatus.completed,
      position: Duration(milliseconds: 8958),
      duration: Duration(seconds: 9),
      currentUri: path,
    );
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
      controller: controller, onClose: () {},
    ))));
    await tester.pumpAndSettle();
    expect(find.text('已看完'), findsOneWidget);
    expect(find.textContaining('正在播放'), findsNothing);
    expect(find.textContaining('55%'), findsNothing);
  });
  testWidgets('logical rows keep catalog numbering and tap the underlying episode', (
    tester,
  ) async {
    const file = 'Release 01.mkv';
    final controller = _QueueController(PlaybackQueue(
      entries: [
        for (final n in [24, 25])
          PlaybackQueueEntry(
            item: _entry(file).item, localPath: file,
            logicalEpisodeKey: LogicalEpisodeKey('show', 'ep_$n'),
            seasonNumber: n == 24 ? 1 : 2, episodeNumber: n,
            episodeDisplayTitle: '故事 $n', seriesDisplayTitle: '药屋少女的呢喃',
          ),
      ],
      currentIndex: 0,
    ), recentEntries: {
      file: RecentWatchEntry(
        locator: file, episodeKey: 'ep_24', displayTitle: file,
        lastPosition: const Duration(minutes: 24),
        duration: const Duration(minutes: 24), lastOpenedAt: DateTime.utc(2026),
      ),
    });
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
      controller: controller, onClose: () {},
    ))));
    await tester.pumpAndSettle();
    expect(find.textContaining('本地播放队列'), findsNothing);
    expect(find.text('第 24 集'), findsOneWidget);
    expect(find.text('正在播放'), findsOneWidget);
    expect(find.textContaining('100%'), findsNothing);
    expect(find.text('故事 25'), findsNothing);
    await tester.tap(find.text('第二季'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('故事 25'));
    expect(controller.played, [1]);
  });

  testWidgets('release names stay in tooltip for catalog episodes', (tester) async {
    const name = '[Group] 2.5-jigen no Ririsa - 01 [1080p].mkv';
    final controller = _QueueController(PlaybackQueue(entries: [
      PlaybackQueueEntry(item: _entry(name).item, localPath: name,
          logicalEpisodeKey: LogicalEpisodeKey('show', 's01e01'),
          seasonNumber: 1, episodeNumber: 1,
          episodeDisplayTitle: name, seriesDisplayTitle: '动画'),
    ], currentIndex: 0));
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: EpisodeQueueDrawer(
        controller: controller, onClose: () {}))));
    await tester.pumpAndSettle();
    expect(find.textContaining('[Group]'), findsNothing);
    expect(find.text('第 1 集'), findsOneWidget);
    expect(find.byTooltip(name), findsOneWidget);
  });

  testWidgets('mixed groups keep original tap indices and current highlight', (
    tester,
  ) async {
    final controller = _QueueController(PlaybackQueue(
      entries: [
        for (final path in ['Show EP01.mkv', 'Show NCOP.mkv', 'Show EP02.mkv',
          'Show PV.mkv', 'Show SP.mkv']) _entry(path),
      ],
      currentIndex: 1,
    ));
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: EpisodeQueueDrawer(
        controller: controller,
        onClose: () {},
      )),
    ));
    await tester.pumpAndSettle();

    Finder row(int index) => find.byKey(ValueKey('queue-entry-$index'));
    expect(row(2), findsNothing);
    expect(find.text('正片'), findsOneWidget);
    expect(find.text('特典'), findsOneWidget);
    expect(find.text('其他'), findsOneWidget);
    expect(find.descendant(of: row(1), matching: find.text('正在播放')),
        findsOneWidget);
    await tester.tap(find.text('正片'));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(row(0)).dy, lessThan(tester.getTopLeft(row(2)).dy));
    // Missing metadata keeps the filename-derived title as a safe fallback and
    // moves the raw filename into the hover tooltip.
    expect(
      find.descendant(of: row(0), matching: find.text('Show EP01')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row(0), matching: find.text('Show EP01.mkv')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: row(0),
        matching: find.byTooltip('Show EP01.mkv'),
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('其他'));
    await tester.pumpAndSettle();
    await tester.tap(row(3));
    await tester.tap(find.text('特典'));
    await tester.pumpAndSettle();
    await tester.tap(row(4));
    expect(controller.played, [3, 4]);
  });

  testWidgets('metadata title + tooltip prefer structured title over raw file', (
    tester,
  ) async {
    const path = '/videos/[Fansub] Show - 03 [1080p].mkv';
    final entry = _entry(path);
    final controller = _QueueController(
      PlaybackQueue(entries: [entry], currentIndex: 0),
      displayInfos: <String, MediaDisplayInfo>{
        path: const MediaDisplayInfo(
          identityKey: path,
          primaryTitle: '转生之始',
          originalFileName: '[Fansub] Show - 03 [1080p].mkv',
          source: DisplayTitleSource.bangumiMatched,
          episodeNumber: 3,
        ),
      },
    );
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EpisodeQueueDrawer(controller: controller, onClose: () {}),
      ),
    ));
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('queue-entry-0'));
    expect(
      find.descendant(of: row, matching: find.text('转生之始')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row, matching: find.text('03')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: row,
        matching: find.byTooltip('[Fansub] Show - 03 [1080p].mkv'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: row,
        matching: find.text('[Fansub] Show - 03 [1080p].mkv'),
      ),
      findsNothing,
    );
  });

  test('episode drawer source carries no hardcoded legacy blue', () {
    final source = File(
      'lib/src/ui/episode_queue_drawer.dart',
    ).readAsStringSync();
    expect(source.contains('0xFF00AEEC'), isFalse);
    expect(source.contains('00AEEC'), isFalse);
  });

  testWidgets('completed entry drops percent while in-progress keeps it', (
    tester,
  ) async {
    const done = '/videos/Show EP01.mkv';
    const partial = '/videos/Show EP02.mkv';
    final controller = _QueueController(
      PlaybackQueue(
        entries: [_entry(done), _entry(partial)],
        currentIndex: 1,
      ),
      recentEntries: <String, RecentWatchEntry>{
        done: RecentWatchEntry(
          locator: done,
          displayTitle: 'Show EP01.mkv',
          episodeKey: 'ep1',
          lastPosition: const Duration(minutes: 24),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime(2026, 12, 14),
        ),
        partial: RecentWatchEntry(
          locator: partial,
          displayTitle: 'Show EP02.mkv',
          episodeKey: 'ep2',
          lastPosition: const Duration(minutes: 12),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime(2026, 12, 14),
        ),
      },
    );
    addTearDown(controller.displayInfoListenable.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EpisodeQueueDrawer(controller: controller, onClose: () {}),
      ),
    ));
    await tester.pumpAndSettle();

    final doneRow = find.byKey(const ValueKey('queue-entry-0'));
    final partialRow = find.byKey(const ValueKey('queue-entry-1'));
    expect(
      find.descendant(of: doneRow, matching: find.text('已看完')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: doneRow, matching: find.textContaining('100%')),
      findsNothing,
    );
    expect(
      find.descendant(of: partialRow, matching: find.textContaining('50%')),
      findsOneWidget,
    );
  });

  test('auto-next skips a non-main tail while manual next opens it', () async {
    final history = LocalWatchHistoryStore(persistToDisk: false);
    final opened = <String>[];
    final coordinator = PlaybackQueueCoordinator(
      historyStore: history,
      mediaProvider: LocalFileMediaSourceProvider(historyStore: history),
      readSession: () => throw StateError('Unused'),
      openMedia: (item, {showToast = true, recent, localQueue}) async {
        opened.add(item.locator);
      },
      isOpeningBlocked: () => false,
      hasCurrentMedia: (_) => true,
      attachDroppedFiles: (_, _, _, _) async {},
      writeIdentity: (_) {},
      onConfirmedIdentity: (_) {},
      autoResume: () => false,
      seekToInheritedPosition: (_) async {},
      restoreInheritedSlot: (_, _) async {},
      readPersistableSlot: () => 0,
      onChanged: () {},
    );
    addTearDown(coordinator.dispose);
    coordinator.setLocalPlaylist(
      ['Show EP01.mkv', 'Show NCOP.mkv', 'Show PV.mkv'], 'Show EP01.mkv',
    );
    await coordinator.playNextLocalEpisode(respectSkipNonMainFeature: true);
    expect(opened, isEmpty);
    expect(coordinator.nextAutoPlayIndex(), isNull);
    expect(coordinator.nextAutoPlayEntry(), isNull);
    expect(coordinator.buildCompletedEndState().canAutoAdvance, isFalse);
    await coordinator.playNextLocalEpisode();
    expect(opened, ['Show NCOP.mkv']);
  });
}
