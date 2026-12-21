import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/desktop_library.dart';
import 'package:vela_desktop/src/app/stream_session_binding.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_data_dir.dart';
import 'package:vela_desktop/src/media/bangumi_discovery_cache.dart';
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/stream_episode_match.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/storage/credentials/memory_credential_store.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/workspace/stream_resume_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/navigation.dart';
import 'package:vela_desktop/src/ui/workspace/stream_source_snapshot_binding.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;
import 'm2_multisource_playback_w4_test.dart' show MultiSourceTestBackend;
import 'stream_play_request_test.dart'
    show
        FakeLeaseFactory,
        fixtureStrongEvidence,
        fixtureCompile,
        fixtureRulePayload,
        FakeRuleHttpClient,
        fixtureSearchBody,
        fixturePlainSeasonChapterBody,
        fixtureOk;

const _work = 'bangumi:88001';
const _second = '$_work:ep:802';

BangumiDiscoveryStore _catalog() => BangumiDiscoveryStore(
  client: HttpBangumiSearchClient(
    client: MockClient((request) async {
      if (request.url.path != '/v0/episodes') return http.Response('', 404);
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'total': 2,
            'data': [
              for (var n = 1; n <= 2; n++)
                {'id': 800 + n, 'type': 0, 'sort': n, 'name': 'Episode $n'},
            ],
          }),
        ),
        200,
        headers: {'content-type': 'application/json'},
      );
    }),
  ),
);

Future<void> _wait(
  WidgetTester tester,
  bool Function() done,
  String stage,
) async {
  for (var i = 0; i < 210 && !done(); i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  expect(done(), isTrue, reason: stage);
}

RecentWatchEntry _recent(String key, {int seconds = 0, int id = 88001}) =>
    RecentWatchEntry(
      locator: encodeStreamRecentLocator(LogicalEpisodeKey('bangumi:$id', key)),
      episodeKey: key,
      episodeNumber: 2,
      displayTitle: 'Episode 2',
      lastPosition: Duration(seconds: seconds),
      duration: const Duration(minutes: 24),
      lastOpenedAt: DateTime.utc(2026, 1, 2),
    );

void main() {
  final binding = StreamResumeBinding(repositoryResolver: () async => null);
  const first = '$_work:ep:801';
  test('latest exact chapter replaces older progress even at zero, not by ordinal or title', () async {
    final projection = await binding.resolveWorkDetail(
      subjectId: 88001,
      workId: _work,
      chapters: [
        WorkChapterViewData(
          chapterKey: first,
          title: 'Episode 1',
          durationLabel: '24:00',
          progress: .25,
          sources: const [
            WorkPlaySourceViewData(sourceId: 'online', displayName: 'Online'),
          ],
        ),
        WorkChapterViewData(
          chapterKey: _second,
          title: 'Episode 2',
          episodeNumber: 2,
        ),
      ],
    );
    expect(projection.resume.chapterKey, first);
    for (final entry in [
      _recent('$_work:ep:899'),
      _recent(_second, id: 88002),
    ]) {
      expect(
        withStreamRecent(projection, [entry]).resume,
        same(projection.resume),
      );
    }
    final overlay = withStreamRecent(projection, [_recent(_second)]);
    expect(overlay.resume.chapterKey, _second);
    expect(overlay.resume.hasProgress, isFalse);
    expect(
      overlay.chapters.where((c) => c.isCurrent).single.chapterKey,
      _second,
    );
  });

  for (final (title, episode, seconds) in [
    ('化物语', 1, 12),
    ('弹珠汽水瓶里的千岁同学 第2部分', 14, 2),
  ]) {
    testWidgets(
      '$title EP$episode keeps the local breakpoint over online history',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1200, 920));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final key = '$_work:ep:${800 + episode}';
        final projection = await binding.resolveWorkDetail(
          subjectId: 88001,
          workId: _work,
          chapters: [
            WorkChapterViewData(
              chapterKey: _second,
              title: 'Online',
              episodeNumber: 2,
            ),
            WorkChapterViewData(
              chapterKey: key,
              title: 'Local',
              episodeNumber: episode,
              absoluteEpisodeNumber: episode,
              seasonEpisodeNumber: 1,
              durationLabel: '24:00',
              progress: seconds / 1440,
              sources: const [
                WorkPlaySourceViewData(
                  sourceId: 'ls:local',
                  displayName: 'Local',
                  isLocal: true,
                ),
              ],
            ),
          ],
        );
        final overlay = withStreamRecent(projection, [
          _recent(_second, seconds: 120),
        ]);
        final plays = <WorkPlayRequest>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WorkDetailView(
                model: WorkDetailViewModel(
                  workId: _work,
                  title: title,
                  seasons: [
                    WorkSeasonViewData(
                      seasonKey: 'season',
                      label: title,
                      chapters: overlay.chapters,
                    ),
                  ],
                  resume: overlay.resume,
                ),
                onPlayChapter: plays.add,
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          tester
              .state<WorkDetailViewState>(find.byType(WorkDetailView))
              .selectedChapterKey,
          key,
        );
        expect(
          find.text('继续播放 · ${formatWorkTime(seconds * 1000)}'),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const ValueKey('work-detail-continue')));
        expect(plays.single.chapterKey, key);
        expect(plays.single.sourceId, 'ls:local');
        expect(plays.single.startPositionMs, seconds * 1000);
      },
    );
  }

  for (final (seconds, verified) in [(0, false), (120, false), (120, true)]) {
    group('EP1 → next → Home → EP2 at ${seconds}s verified=$verified', () {
      late DesktopLibrary library;
      late VelaPlayerController controller;
      late MultiSourceTestBackend backend;
      late AppearanceStore appearance;
      void output(int ms) => backend.emitState(
        PlaybackState(
          status: PlaybackStatus.playing,
          currentUri: backend.openRequests.last.uri,
          position: Duration(milliseconds: ms),
          duration: const Duration(minutes: 24),
          tracks: const [
            TrackInfo(id: '1', type: TrackType.video, isSelected: true),
          ],
        ),
      );
      setUp(() async {
        final dir = await Directory.systemTemp.createTemp('vela-fix7a-');
        final cache = BangumiDiscoveryCache.instance;
        BangumiDiscoveryCache.instance = BangumiDiscoveryCache(
          directory: Directory('${dir.path}/discovery'),
        );
        addTearDown(() {
          BangumiDiscoveryCache.instance = cache;
        });
        final data = VelaDataDir.resolve({'LOCALAPPDATA': dir.path});
        library = DesktopLibrary(
          data,
          recorder: StartupTimingRecorder()..markAppFirstFrame(),
          endOfFrame: () async {},
        );
        backend = MultiSourceTestBackend();
        final source = fixtureCompile(fixtureRulePayload(name: 'Alpha'));
        final leases = FakeLeaseFactory(
          evidenceBuilder: verified ? fixtureStrongEvidence : null,
        );
        var elapsed = 0;
        appearance = AppearanceStore(file: File(data.child('appearance.json')));
        controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: library.history,
          settingsStore: AppSettingsStore(persistToDisk: false),
          library: library,
          dataDir: data,
          credentialStore: MemoryCredentialStore(),
          streamHttpClient: FakeRuleHttpClient(
            (req) => fixtureOk(switch (req.uri.path) {
              '/r1/search' => fixtureSearchBody('Example', '/r1/work/1'),
              '/r1/work/1' => fixturePlainSeasonChapterBody(),
              _ => '<video src="/video.mp4"></video>',
            }, finalUri: req.uri.toString()),
          ),
          streamLeaseFactory: leases.open,
          watchElapsedMs: () => elapsed,
        );
        addTearDown(() async {
          controller.dispose();
          appearance.dispose();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await library.close().timeout(const Duration(seconds: 5));
          await dir.delete(recursive: true);
        });
        await library.ready();
        await controller.initialize();
        final snapshot = StreamRuleBindingSnapshot(
          rules: [
            StreamRuleStoredRule(
              document: source.document,
              enabled: true,
              compiled: source,
            ),
          ],
        );
        expect(
          await StreamSourceSnapshotBinding(
            repositoryResolver: library.resolveRepository,
          ).writeRuleSnapshot(snapshot.toJsonString()),
          isTrue,
        );
        final chapters = [
          for (var n = 1; n <= 2; n++)
            StreamPlayChapter(
              episode: LogicalEpisodeKey(_work, '$_work:ep:${800 + n}'),
              subjectId: 88001,
              query: StreamEpisodeQuery(
                aliases: const ['Example'],
                seasonNumber: 1,
                episodeNumber: n,
                episodeTitle: 'Episode $n',
              ),
              displayTitle: 'Episode $n',
              seriesTitle: 'Example',
              episodeNumber: n,
              seasonNumber: 1,
              catalogComplete: true,
            ),
        ];
        for (var n = 1; n <= 2; n++) {
          final opened = n == 1
              ? controller.openStreamPlay(
                  StreamPlayIntent(
                    workId: _work,
                    chapters: chapters,
                    selectedEpisode: chapters.first.episode,
                    rules: [source],
                  ),
                )
              : controller.playNextLocalEpisode();
          for (var i = 0; i < 300 && backend.openRequests.length < n; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(
            backend.openRequests,
            hasLength(n),
            reason: controller.activeToast?.title,
          );
          output(600);
          await opened.timeout(const Duration(seconds: 5));
          expect(
            controller.localQueueSnapshot().current!.logicalEpisodeKey,
            chapters[n - 1].episode,
          );
          if (n == 2 && seconds == 0) break;
          final position = (n == 1 ? 45 : seconds) * 1000;
          elapsed += position;
          output(position);
          await Future<void>.delayed(const Duration(milliseconds: 80));
          await controller.multiSourcePlayback.drainPendingCommits().timeout(
            const Duration(seconds: 5),
          );
        }
        final current = controller.localQueueSnapshot().current!.item;
        expect(current.kind, MediaSourceKind.communityExtension);
        expect(
          current.locator,
          encodeStreamRecentLocator(chapters.last.episode),
        );
        await controller.closeCurrentMedia().timeout(
          const Duration(seconds: 5),
        );
        // A just-switched entry may predate the effective watch threshold.
        if (seconds == 0) {
          await controller.historyStore.upsert(
            RecentWatchEntry(
              locator: current.locator,
              displayTitle: current.displayTitle,
              bangumiSubjectId: 88001,
              bangumiChineseTitle: 'Example',
              episodeKey: current.episodeIdentity!.episodeKey,
              episodeNumber: current.episodeIdentity!.episodeNumber,
              lastPosition: Duration.zero,
              duration: Duration.zero,
              lastOpenedAt: DateTime.now(),
            ),
          );
        }
        final entry = controller.recentWatch.firstWhere(
          (e) => e.episodeKey == _second,
        );
        expect(entry.streamSubjectId, 88001);
        expect(entry.episodeNumber, 2);
        expect(entry.lastPosition, Duration(seconds: seconds));
      });
      testWidgets('card selects and starts the saved episode', (tester) async {
        await tester.binding.setSurfaceSize(const Size(1440, 960));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        try {
          await tester.pumpWidget(
            MaterialApp(
              home: VelaShellPage(
                controller: controller,
                appearanceStore: appearance,
                streamStoreFactory: _catalog,
                onlineDiscoveryHeroLoader: () async => [],
              ),
            ),
          );
          final card = find.byKey(
            const ValueKey('workspace-continue-card-$_work'),
          );
          await _wait(tester, () => card.evaluate().isNotEmpty, 'Home card');
          await tester.pump(const Duration(seconds: 1));
          expect(
            find.descendant(
              of: card,
              matching: find.textContaining('继续观看 第 2 集'),
            ),
            findsOneWidget,
          );
          await tester.ensureVisible(card);
          await tester.pump();
          await tester.tap(card);
          final detail = find.byType(WorkDetailView);
          await _wait(
            tester,
            () =>
                detail.evaluate().isNotEmpty &&
                !tester.widget<WorkDetailView>(detail).model.isLoading,
            'detail',
          );
          await tester.pump(const Duration(milliseconds: 500));
          expect(
            tester.state<WorkDetailViewState>(detail).selectedChapterKey,
            _second,
          );
          final cta = find.byKey(const ValueKey('work-detail-continue'));
          expect(
            find.descendant(
              of: cta,
              matching: find.text(seconds == 0 ? '开始播放' : '继续播放 · 02:00'),
            ),
            findsOneWidget,
          );
          await tester.ensureVisible(cta);
          await tester.pump();
          await tester.tap(cta);
          await _wait(
            tester,
            () => backend.openRequests.length == 3,
            'resume open',
          );
          expect(
            backend.openRequests.last.startPosition,
            Duration(seconds: seconds),
          );
          output(seconds * 1000 + 600);
          await _wait(
            tester,
            () =>
                controller
                    .streamPlaybackSession
                    .streamSessionBinding
                    .confirmedIntent !=
                null,
            'confirmed',
          );
          expect(
            controller.localQueueSnapshot().current!.logicalEpisodeKey,
            LogicalEpisodeKey(_work, _second),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          var closed = false;
          library.close().then((_) {
            closed = true;
          });
          await _wait(tester, () => closed, 'closed');
        }
      });
    });
  }
}
