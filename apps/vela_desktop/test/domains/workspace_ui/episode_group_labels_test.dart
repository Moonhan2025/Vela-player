// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/playback_orchestrator/index.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart'
    show RecentWatchEntry;
import 'package:vela_desktop/src/ui/episode_groups.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

class _StubQueueController implements VelaPlayerController {
  _StubQueueController(this.queue)
    : displayInfoListenable =
          ValueNotifier<Map<String, MediaDisplayInfo>>(const {});

  final PlaybackQueue queue;
  final playedIndices = <int>[];

  @override
  PlaybackState playbackState = const PlaybackState(status: PlaybackStatus.playing);

  @override
  MediaItem? get currentItem => queue.current?.item;

  @override
  final ValueNotifier<Map<String, MediaDisplayInfo>> displayInfoListenable;

  @override
  String displayIdentityKeyFor(String path) => path;

  @override
  void requestDisplayInfoForPaths(List<String> rawPaths) {}

  @override
  PlaybackQueue localQueueSnapshot() => queue;

  @override
  RecentWatchEntry? recentEntryForLocator(String locator) => null;

  @override
  Future<void> playLocalQueueIndex(int index) async => playedIndices.add(index);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PlaybackQueueEntry _queueEntry(String fileName, {int? season, bool special = false}) =>
    PlaybackQueueEntry(
      localPath: 'C:/anime/$fileName',
      episodeDisplayTitle: fileName,
      seasonNumber: season,
      isNonMainFeatureOverride: special ? true : null,
      item: MediaItem(
        id: fileName,
        providerId: 'local',
        kind: MediaSourceKind.localFile,
        displayTitle: fileName,
        locator: 'C:/anime/$fileName',
      ),
    );

void main() {
  group('EpisodeGroups.label table-driven rules', () {
    final cases = <({String name, int? season, bool special, String expected})>[
      // OVA / OAD with digits, underscores, brackets, and CJK prefix
      (name: 'OVA1.mkv', season: null, special: false, expected: 'OVA / OAD'),
      (name: 'OVA_01.mkv', season: null, special: false, expected: 'OVA / OAD'),
      (name: 'OAD_02.mkv', season: null, special: false, expected: 'OVA / OAD'),
      (name: '[OVA01].mkv', season: null, special: false, expected: 'OVA / OAD'),
      (name: '番剧OVA1.mkv', season: null, special: false, expected: 'OVA / OAD'),
      (name: 'Show - oad03 [1080p].mkv', season: null, special: true, expected: 'OVA / OAD'),
      // 其他 (NCOP/NCED/PV/CM/MENU/TRAILER + localized terms)
      (name: '[NCOP01].mkv', season: null, special: false, expected: '其他'),
      (name: '_NCOP_01.mkv', season: null, special: false, expected: '其他'),
      (name: 'NCED-02.mkv', season: null, special: false, expected: '其他'),
      (name: 'PV01.mkv', season: null, special: false, expected: '其他'),
      (name: 'CM_02.mkv', season: null, special: false, expected: '其他'),
      (name: 'MENU_01.mkv', season: null, special: false, expected: '其他'),
      (name: 'TRAILER2.mkv', season: null, special: false, expected: '其他'),
      (name: '第01话 预告.mkv', season: null, special: false, expected: '其他'),
      (name: 'BD 菜单.mkv', season: null, special: false, expected: '其他'),
      (name: '制作花絮.mkv', season: null, special: false, expected: '其他'),
      // Anti-false-positive controls must stay 正片
      (name: 'SUPERNOVA.mkv', season: null, special: false, expected: '正片'),
      (name: 'MENUET.mkv', season: null, special: false, expected: '正片'),
      (name: '5cm per second.mkv', season: null, special: false, expected: '正片'),
      (name: 'PREVIEW.mkv', season: null, special: false, expected: '正片'),
      (name: 'BROAD.mkv', season: null, special: false, expected: '正片'),
      (name: 'LOAD.mkv', season: null, special: false, expected: '正片'),
      // Existing classifications remain intact
      (name: '小剧场 01.mkv', season: null, special: false, expected: '小剧场'),
      (name: 'Mini_Theater 02.mkv', season: null, special: false, expected: '小剧场'),
      (name: 'SP01.mkv', season: 0, special: false, expected: '特典'),
      (name: 'Special.mkv', season: null, special: true, expected: '特典'),
      (name: '剧场版.mkv', season: null, special: false, expected: '剧场版'),
      (name: 'Episode 01.mkv', season: null, special: false, expected: '正片'),
      (name: 'Episode 01.mkv', season: 1, special: false, expected: '第一季'),
      (name: 'Episode 01.mkv', season: 2, special: false, expected: '第二季'),
      (name: 'S03E01.mkv', season: null, special: false, expected: '第三季'),
    ];

    for (final c in cases) {
      test(
        '${c.name} (season=${c.season}, special=${c.special}) -> ${c.expected}',
        () {
          expect(
            EpisodeGroups.label(c.name, season: c.season, special: c.special),
            c.expected,
          );
        },
      );
    }
  });

  group('EpisodeGroups preserves original playback indices', () {
    testWidgets('standalone EpisodeGroups passes original indices per tab', (
      WidgetTester tester,
    ) async {
      final names = [
        'SUPERNOVA.mkv', // 0 -> 正片
        'OVA_01.mkv', // 1 -> OVA / OAD
        '[NCOP01].mkv', // 2 -> 其他
        'OAD_02.mkv', // 3 -> OVA / OAD
        'TRAILER2.mkv', // 4 -> 其他
        '5cm per second.mkv', // 5 -> 正片
      ];
      final tapped = <int>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EpisodeGroups(
              current: 0,
              labels: [for (final n in names) EpisodeGroups.label(n)],
              builder: (indices) => ListView(
                children: [
                  for (final i in indices)
                    TextButton(
                      key: ValueKey('row-$i'),
                      onPressed: () => tapped.add(i),
                      child: Text(names[i]),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Default tab is 正片 (indices 0, 5)
      await tester.tap(find.byKey(const ValueKey('row-5')));
      expect(tapped, [5]);

      await tester.tap(find.byKey(const ValueKey('episode-group-OVA / OAD')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('row-1')));
      await tester.tap(find.byKey(const ValueKey('row-3')));
      expect(tapped, [5, 1, 3]);

      await tester.tap(find.byKey(const ValueKey('episode-group-其他')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('row-2')));
      await tester.tap(find.byKey(const ValueKey('row-4')));
      expect(tapped, [5, 1, 3, 2, 4]);
    });

    testWidgets(
      'EpisodeQueueDrawer dispatches original queue indices across OVA / OAD, 其他, and 正片 tabs',
      (WidgetTester tester) async {
        final queue = PlaybackQueue(
          currentIndex: 0,
          entries: [
            _queueEntry('SUPERNOVA.mkv'), // 0 -> 正片
            _queueEntry('OVA1.mkv'), // 1 -> OVA / OAD
            _queueEntry('_NCOP_01.mkv'), // 2 -> 其他
            _queueEntry('MENUET.mkv'), // 3 -> 正片
            _queueEntry('OAD_02.mkv'), // 4 -> OVA / OAD
            _queueEntry('PV01.mkv'), // 5 -> 其他
          ],
        );

        Future<List<int>> tapEntry(String group, int expectedIndex) async {
          final controller = _StubQueueController(queue);
          addTearDown(controller.displayInfoListenable.dispose);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: EpisodeQueueDrawer(
                  controller: controller,
                  onClose: () {},
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final tab = find.byKey(ValueKey('episode-group-$group'));
          await tester.ensureVisible(tab);
          await tester.tap(tab);
          await tester.pumpAndSettle();
          final tile = find.byKey(ValueKey('queue-entry-$expectedIndex'));
          expect(tile, findsOneWidget);
          await tester.tap(tile);
          await tester.pump();
          return controller.playedIndices;
        }

        expect(await tapEntry('正片', 3), [3]);
        expect(await tapEntry('OVA / OAD', 1), [1]);
        expect(await tapEntry('OVA / OAD', 4), [4]);
        expect(await tapEntry('其他', 2), [2]);
        expect(await tapEntry('其他', 5), [5]);
      },
    );

    testWidgets(
      'WorkspaceSeriesDrawer dispatches original episode models across grouped tabs',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final episodes = [
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'ep-1',
            episodeNumber: 1,
            title: 'SUPERNOVA',
            originalFileName: 'SUPERNOVA.mkv',
            isCurrent: true,
            sources: const [
              WorkspaceDrawerSourceOption(
                sourceKey: (endpointId: 'local', providerItemId: 'i0'),
                endpointName: '本地',
                protocol: MediaSourceProtocol.localDirectory,
                availability: SourceItemAvailability.available,
                summaryLabel: '1080p',
              ),
            ],
          ),
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'ova-1',
            title: 'OVA1',
            originalFileName: '[Group]OVA1.mkv',
            sources: const [
              WorkspaceDrawerSourceOption(
                sourceKey: (endpointId: 'local', providerItemId: 'i1'),
                endpointName: '本地',
                protocol: MediaSourceProtocol.localDirectory,
                availability: SourceItemAvailability.available,
                summaryLabel: '1080p',
              ),
            ],
          ),
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'other-1',
            title: 'NCOP01',
            originalFileName: '[NCOP01].mkv',
            sources: const [
              WorkspaceDrawerSourceOption(
                sourceKey: (endpointId: 'local', providerItemId: 'i2'),
                endpointName: '本地',
                protocol: MediaSourceProtocol.localDirectory,
                availability: SourceItemAvailability.available,
                summaryLabel: '1080p',
              ),
            ],
          ),
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'oad-2',
            title: 'OAD_02',
            originalFileName: 'OAD_02.mkv',
            sources: const [
              WorkspaceDrawerSourceOption(
                sourceKey: (endpointId: 'local', providerItemId: 'i3'),
                endpointName: '本地',
                protocol: MediaSourceProtocol.localDirectory,
                availability: SourceItemAvailability.available,
                summaryLabel: '1080p',
              ),
            ],
          ),
          WorkspaceDrawerEpisodeModel(
            episodeKey: 'other-2',
            title: 'CM_02',
            originalFileName: 'CM_02.mkv',
            sources: const [
              WorkspaceDrawerSourceOption(
                sourceKey: (endpointId: 'local', providerItemId: 'i4'),
                endpointName: '本地',
                protocol: MediaSourceProtocol.localDirectory,
                availability: SourceItemAvailability.available,
                summaryLabel: '1080p',
              ),
            ],
          ),
        ];

        final model = WorkspaceDrawerModel(
          seriesCanonicalId: 's-special',
          title: 'Special Naming Test',
          subtitle: '5 items',
          primaryActionLabel: '继续播放',
          primaryAction: const SeriesPlaybackAction.online(
            state: SeriesPlaybackState.watching,
          ),
          episodes: episodes,
        );
        final played = <String>[];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Stack(
                fit: StackFit.expand,
                children: [
                  WorkspaceSeriesDrawer(
                    isOpen: true,
                    model: model,
                    onClose: () {},
                    onPrimaryPlay: (_) {},
                    onPlayEpisode: (ep) => played.add(ep.episodeKey),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 正片 tab
        final ep1 = find.byKey(const ValueKey('workspace-drawer-episode-ep-1'));
        await tester.ensureVisible(ep1);
        await tester.tap(ep1);
        await tester.pump();
        expect(played, ['ep-1']);

        // OVA / OAD tab
        await tester.tap(find.byKey(const ValueKey('episode-group-OVA / OAD')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('workspace-drawer-episode-ova-1')), findsOneWidget);
        final oad2 = find.byKey(const ValueKey('workspace-drawer-episode-oad-2'));
        expect(oad2, findsOneWidget);
        await tester.ensureVisible(oad2);
        await tester.tap(oad2);
        await tester.pump();
        expect(played, ['ep-1', 'oad-2']);

        // 其他 tab
        await tester.tap(find.byKey(const ValueKey('episode-group-其他')));
        await tester.pumpAndSettle();
        final other1 = find.byKey(const ValueKey('workspace-drawer-episode-other-1'));
        expect(other1, findsOneWidget);
        expect(find.byKey(const ValueKey('workspace-drawer-episode-other-2')), findsOneWidget);
        await tester.ensureVisible(other1);
        await tester.tap(other1);
        await tester.pump();
        expect(played, ['ep-1', 'oad-2', 'other-1']);
      },
    );
  });
}
