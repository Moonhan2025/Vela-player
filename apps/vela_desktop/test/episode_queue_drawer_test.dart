// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_queue_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';

class _QueueController implements VelaPlayerController {
  _QueueController(this.queue);

  final PlaybackQueue queue;
  final played = <int>[];

  @override
  final ValueNotifier<Map<String, MediaDisplayInfo>> displayInfoListenable =
      ValueNotifier({});

  @override
  String displayIdentityKeyFor(String path) => path;

  @override
  void requestDisplayInfoForPaths(List<String> rawPaths) {}

  @override
  PlaybackQueue localQueueSnapshot() => queue;

  @override
  RecentWatchEntry? recentEntryForLocator(String locator) => null;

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
    expect(tester.getTopLeft(row(2)).dy, lessThan(tester.getTopLeft(row(1)).dy));
    expect(find.text('正片'), findsOneWidget);
    expect(find.text('特典 / 非正片'), findsOneWidget);
    expect(find.descendant(of: row(1), matching: find.text('正在播放')),
        findsOneWidget);
    await tester.tap(row(3));
    await tester.tap(row(4));
    expect(controller.played, [3, 4]);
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
