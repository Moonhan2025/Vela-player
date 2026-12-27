import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/gestures.dart';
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
import 'package:vela_desktop/src/media/bangumi_search_client.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/storage/sqlite_library_repository.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_home_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

Widget _wrapWithAppearance(Widget child) {
  final tokens = VelaVisualTokens.fromPreferences(
    AppearancePreferences.defaults,
  );
  return MaterialApp(
    theme: ThemeData.dark(useMaterial3: true),
    home: VelaAppearanceScope(
      tokens: tokens,
      child: Scaffold(body: child),
    ),
  );
}

final class _FailingStreamWorkspaceStore implements StreamWorkspaceStore {
  @override
  Future<List<StreamFavorite>> listFavorites({int limit = 500}) async {
    throw StateError('forced storage failure');
  }

  @override
  Future<void> addFavorite({
    required String workId,
    required String label,
    required Map<String, Object?> payload,
  }) async {}

  @override
  Future<void> removeFavorite(String workId) async {}

  @override
  Future<String?> readRuleSnapshot() async => null;

  @override
  Future<bool> writeRuleSnapshot(String rawJson) async => true;
}

void main() {
  group('v1.2.0 WorkspaceSidebar', () {
    testWidgets(
      'renders 68px rail with 首页 -> 发现 -> 番剧库 -> 片源 order and no import button',
      (tester) async {
        WorkspaceTab? tappedTab;
        var searchTaps = 0;
        var settingsTaps = 0;

        await tester.pumpWidget(
          _wrapWithAppearance(
            Row(
              children: <Widget>[
                WorkspaceSidebar(
                  activeTab: WorkspaceTab.home,
                  onTabSelected: (tab) => tappedTab = tab,
                  onSearchTap: () => searchTaps++,
                  onOpenSettings: () => settingsTaps++,
                ),
                const Expanded(child: SizedBox.expand()),
              ],
            ),
          ),
        );

        final sidebarFinder = find.byKey(
          const ValueKey<String>('workspace-sidebar'),
        );
        expect(sidebarFinder, findsOneWidget);
        expect(tester.getSize(sidebarFinder).width, WorkspaceSidebar.barWidth);
        expect(WorkspaceSidebar.barWidth, 68.0);

        final homeTop = tester
            .getTopLeft(
              find.byKey(const ValueKey<String>('workspace-sidebar-tab-home')),
            )
            .dy;
        final discoveryTop = tester
            .getTopLeft(
              find.byKey(
                const ValueKey<String>('workspace-sidebar-tab-discovery'),
              ),
            )
            .dy;
        final libraryTop = tester
            .getTopLeft(
              find.byKey(
                const ValueKey<String>('workspace-sidebar-tab-library'),
              ),
            )
            .dy;
        final sourcesTop = tester
            .getTopLeft(
              find.byKey(
                const ValueKey<String>('workspace-sidebar-tab-sources'),
              ),
            )
            .dy;

        expect(homeTop, lessThan(discoveryTop));
        expect(discoveryTop, lessThan(libraryTop));
        expect(libraryTop, lessThan(sourcesTop));

        expect(find.text('导入'), findsNothing);
        expect(find.text('+ 导入'), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('workspace-top-bar-import-button')),
          findsNothing,
        );
        expect(find.byType(Tooltip), findsNothing);

        await tester.tap(
          find.byKey(const ValueKey<String>('workspace-sidebar-tab-discovery')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('workspace-sidebar-search')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('workspace-sidebar-settings')),
        );
        await tester.pump();

        expect(tappedTab, WorkspaceTab.discovery);
        expect(searchTaps, 1);
        expect(settingsTaps, 1);
      },
    );
  });

  group('v1.2.0 BangumiSubjectDetail.tryParse', () {
    test('parses 1-10 rating buckets, collection stats, tags, and studio infobox', () {
      final detail = BangumiSubjectDetail.tryParse(<String, Object?>{
        'id': 400602,
        'name': '葬送のフリーレン',
        'name_cn': '葬送的芙莉莲',
        'platform': 'TV',
        'summary': '打倒魔王之后的故事。',
        'date': '2023-09-29',
        'total_episodes': 28,
        'rating': <String, Object?>{
          'score': 8.6,
          'total': 32000,
          'rank': 12,
          'count': <String, Object?>{
            '1': 120,
            '2': 80,
            '3': 100,
            '4': 200,
            '5': 400,
            '6': 900,
            '7': 3000,
            '8': 8500,
            '9': 11000,
            '10': 7700,
          },
        },
        'collection': <String, Object?>{
          'collect': 25000,
          'doing': 9000,
          'wish': 6000,
          'on_hold': 1200,
          'dropped': 300,
        },
        'tags': <Object?>[
          <String, Object?>{'name': '治愈', 'count': 4200},
          <String, Object?>{'name': '奇幻', 'count': 9800},
          <String, Object?>{'name': 'MADHOUSE', 'count': 5100},
        ],
        'infobox': <Object?>[
          <String, Object?>{'key': '制作', 'value': 'Fallback Studio'},
          <String, Object?>{'key': '动画制作', 'value': 'MADHOUSE'},
        ],
      });

      expect(detail, isNotNull);
      expect(detail!.subjectId, 400602);
      expect(detail.nameCn, '葬送的芙莉莲');
      expect(detail.eps, 28);
      expect(detail.studio, 'MADHOUSE');
      expect(detail.rating, isNotNull);
      expect(detail.rating!.score, 8.6);
      expect(detail.rating!.rank, 12);
      expect(detail.rating!.total, 32000);
      expect(detail.rating!.countFor(9), 11000);
      expect(detail.rating!.countFor(1), 120);
      expect(detail.collection.collect, 25000);
      expect(detail.collection.doing, 9000);
      expect(detail.collection.wish, 6000);
      expect(
        detail.tags.map((t) => t.name).toList(),
        <String>['奇幻', 'MADHOUSE', '治愈'],
      );
    });

    test('extracts multi-studio list from infobox and falls back to 制作', () {
      final listStudio = BangumiSubjectDetail.tryParse(<String, Object?>{
        'id': 1001,
        'name': 'Test Show',
        'infobox': <Object?>[
          <String, Object?>{
            'key': '动画制作',
            'value': <Object?>[
              <String, Object?>{'v': 'CloverWorks'},
              <String, Object?>{'v': 'WIT STUDIO'},
            ],
          },
        ],
      });
      expect(listStudio?.studio, 'CloverWorks / WIT STUDIO');

      final fallbackStudio = BangumiSubjectDetail.tryParse(<String, Object?>{
        'id': 1002,
        'name': 'Fallback Show',
        'infobox': <Object?>[
          <String, Object?>{'key': '制作', 'value': 'Kyoto Animation'},
        ],
      });
      expect(fallbackStudio?.studio, 'Kyoto Animation');
    });
  });

  group('v1.2.0 WorkspaceShellCoordinator online merge & dedup', () {
    late VelaDataDir data;
    late DesktopLibrary library;
    late SqliteLibraryRepository db;
    late VelaPlayerController controller;
    late WorkspaceShellCoordinator shell;
    late Directory temp;
    final now = DateTime.utc(2026, 12, 19, 10, 0);

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('vela_v120_merge_');
      data = VelaDataDir.resolve(<String, String>{'LOCALAPPDATA': temp.path});
      library = DesktopLibrary(data);
      db = await SqliteLibraryRepository.open(data);
      controller = VelaPlayerController(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(
          stateFilePath: data.child('history.json'),
        ),
        settingsStore: AppSettingsStore(persistToDisk: false),
        library: library,
        catalogRepository: db,
        dataDir: data,
      );
      shell = WorkspaceShellCoordinator(
        controller: controller,
        appearanceStore: AppearanceStore(
          file: File(data.child('appearance.json')),
        ),
        allowRemoteCoverFetch: false,
        allowFrameExtraction: false,
      )..attach();
    });

    tearDown(() async {
      shell.dispose();
      controller.dispose();
      await library.close();
      await db.close();
      if (await temp.exists()) {
        await temp.delete(recursive: true);
      }
    });

    test('T17 history preserves each online chapter and home uses the most recent progress', () async {
      for (final number in [51, 52]) {
        final key = 'bangumi:568244:ep:$number';
        await controller.historyStore.upsert(RecentWatchEntry(
          locator: encodeStreamRecentLocator(LogicalEpisodeKey('bangumi:568244', key)),
          episodeKey: key, episodeNumber: number,
          displayTitle: number == 52 ? '最后一册' : '上一册',
          bangumiChineseTitle: number == 51 ? '药屋少女的呢喃 第三季' : null,
          lastPosition: Duration(minutes: number - 50),
          duration: const Duration(minutes: 10),
          lastOpenedAt: now.add(Duration(minutes: number)),
        ));
      }
      await shell.refresh();
      final rows = await shell.historyRows();
      expect(rows, hasLength(2));
      expect(rows.map((e) => e.title), everyElement('药屋少女的呢喃 第三季'));
      expect(rows.first.detail, '第 52 集 · 最后一册 · 20%');
      expect(rows.last.detail, '第 51 集 · 上一册 · 10%');
      expect(shell.continueItems.single.title, rows.first.title);
      expect(shell.continueItems.single.discoverySubject!.nameCn, rows.first.title);
      expect(shell.continueItems.single.action.progress, .2);
      expect(shell.paletteSeries.single.title, rows.first.title);
    });

    test(
      'merges online favorites & vela-stream history while deduplicating local-first by Bangumi ID and normalized title',
      () async {
        await db.m4Transaction((tx) async {
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: 'local-101',
              displayTitle: '本地优先番剧',
              originalTitle: 'Local First Anime',
              externalIds: const <String, String>{'bangumi': '101'},
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.putEpisode(
            LibraryEpisodeRecord(
              seriesCanonicalId: 'local-101',
              episodeKey: 'ep_01',
              title: '第 1 集',
              updatedAt: now,
            ),
          );
          await tx.putSeries(
            LibrarySeriesRecord(
              canonicalId: 'local-title',
              displayTitle: '星际牛仔',
              originalTitle: 'Cowboy Bebop',
              externalIds: const <String, String>{},
              createdAt: now,
              updatedAt: now,
            ),
          );
          await tx.putEpisode(
            LibraryEpisodeRecord(
              seriesCanonicalId: 'local-title',
              episodeKey: 'ep_01',
              title: '第 1 集',
              updatedAt: now,
            ),
          );
        });

        await db.addStreamFavorite(
          workId: 'bangumi:101',
          label: '本地优先番剧',
          payload: const <String, Object?>{
            'id': 101,
            'name': 'Local First Anime',
            'nameCn': '本地优先番剧',
          },
          now: now,
        );
        await db.addStreamFavorite(
          workId: 'bangumi:202',
          label: '星际牛仔',
          payload: const <String, Object?>{
            'id': 202,
            'name': 'Cowboy Bebop',
            'nameCn': '星际牛仔',
          },
          now: now,
        );
        await db.addStreamFavorite(
          workId: 'bangumi:303',
          label: '纯在线追番',
          payload: const <String, Object?>{
            'id': 303,
            'name': 'Pure Online Show',
            'nameCn': '纯在线追番',
          },
          now: now,
        );
        await controller.historyStore.upsert(
          RecentWatchEntry(
            locator: 'vela-stream://bangumi:404/ep_02',
            displayTitle: '在线历史番剧',
            bangumiSubjectId: 404,
            bangumiChineseTitle: '在线历史番剧',
            episodeKey: 'ep_02',
            lastPosition: const Duration(minutes: 6),
            duration: const Duration(minutes: 24),
            lastOpenedAt: now.add(const Duration(minutes: 5)),
          ),
        );

        await shell.refresh();

        final ids = shell.libraryItems.map((c) => c.canonicalId).toList();
        expect(ids, contains('local-101'));
        expect(ids, contains('local-title'));
        expect(ids, isNot(contains('bangumi:101')));
        expect(ids, isNot(contains('bangumi:202')));

        final onlineCards = shell.libraryItems
            .where((c) => c.isOnlineOnly)
            .toList();
        expect(onlineCards.map((c) => c.title).toSet(), <String>{
          '纯在线追番',
          '在线历史番剧',
        });
        final favOnline = onlineCards.firstWhere((c) => c.title == '纯在线追番');
        expect(
          favOnline.remoteCoverUrl,
          Uri.https('api.bgm.tv', '/v0/subjects/303/image', const <String, String>{
            'type': 'large',
          }).toString(),
        );
        expect(
          shell.continueItems.any(
            (c) =>
                c.title == '在线历史番剧' &&
                c.isOnlineOnly &&
                c.action.kind == SeriesPlaybackActionKind.play &&
                c.remoteCoverUrl ==
                    Uri.https('api.bgm.tv', '/v0/subjects/404/image', const <String, String>{
                      'type': 'large',
                    }).toString(),
          ),
          isTrue,
        );
      },
    );
  });

  group('v1.2.0 WorkDetailView cinema hero & U4 play phase', () {
    WorkDetailViewModel buildModel() {
      return WorkDetailViewModel(
        workId: 'bangumi:400602',
        title: '葬送的芙莉莲',
        originalTitle: '葬送のフリーレン',
        subtitle: '共 28 集',
        metadata: const <String>['2023-09-29', 'TV'],
        gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
        sourceMode: WorkSourceMode.localFirst,
        selectedSeasonKey: 's1',
        selectedChapterKey: 'ep1',
        resume: const WorkResumeViewData(
          chapterKey: 'ep1',
          positionMs: 120000,
          durationMs: 1440000,
          knownCut: true,
        ),
        subjectDetail: BangumiSubjectDetail(
          subjectId: 400602,
          name: '葬送のフリーレン',
          nameCn: '葬送的芙莉莲',
          date: '2023-09-29',
          eps: 28,
          studio: 'MADHOUSE',
          summary: '打倒魔王之后，精灵魔法使芙莉莲踏上了重新认识人类的旅途。',
          rating: const BangumiSubjectRating(
            score: 8.6,
            total: 32000,
            rank: 12,
            counts: <int, int>{
              1: 100,
              2: 80,
              3: 90,
              4: 180,
              5: 400,
              6: 900,
              7: 3000,
              8: 8500,
              9: 11000,
              10: 7700,
            },
          ),
          tags: const <BangumiSubjectTag>[
            BangumiSubjectTag(name: '奇幻', count: 9800),
            BangumiSubjectTag(name: '治愈', count: 4200),
          ],
          collection: const BangumiSubjectCollectionStats(
            collect: 25000,
            doing: 9000,
            wish: 6000,
          ),
        ),
        seasons: <WorkSeasonViewData>[
          WorkSeasonViewData(
            seasonKey: 's1',
            label: '第 1 季',
            chapters: <WorkChapterViewData>[
              WorkChapterViewData(
                chapterKey: 'ep1',
                episodeNumber: 1,
                title: '冒险的终点',
                durationLabel: '24:00',
              ),
              WorkChapterViewData(
                chapterKey: 'ep2',
                episodeNumber: 2,
                title: '没必要是魔法',
                durationLabel: '24:00',
              ),
            ],
          ),
        ],
      );
    }

    testWidgets(
      'renders cinema hero without BackdropFilter, supports back capsule, card tap cancellation, and floating pill on other tabs',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var backCount = 0;
        var cancelCount = 0;
        final phase = StreamPlayPhaseState(
          workId: 'bangumi:400602',
          chapterKey: 'ep1',
          phase: StreamPlayPhase.sniffingStream,
          startedAt: DateTime.now().subtract(const Duration(seconds: 2)),
          subjectId: 400602,
          episodeNumber: 1,
        );

        await tester.pumpWidget(
          _wrapWithAppearance(
            WorkDetailView(
              model: buildModel(),
              onBack: () => backCount++,
              playPhase: phase,
              onCancelPlayPhase: () => cancelCount++,
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('stream-workspace-back-work')),
          findsOneWidget,
        );
        final chart = find.byKey(const ValueKey('work-detail-rating-histogram'));
        final toggle = find.byKey(const ValueKey('work-detail-rating-toggle'));
        expect(chart, findsNothing);
        await tester.tap(toggle);
        await tester.pump();
        expect(chart, findsOneWidget);
        await tester.tap(toggle);
        await tester.pump();
        expect(chart, findsNothing);
        expect(find.textContaining('MADHOUSE'), findsOneWidget);
        expect(find.text('奇幻'), findsOneWidget);
        expect(find.text('看过'), findsOneWidget);
        expect(find.text('在看'), findsOneWidget);
        expect(find.text('想看'), findsOneWidget);

        expect(
          find.byKey(const ValueKey<String>('work-detail-play-phase-ep1')),
          findsNothing,
        );
        expect(find.textContaining('嗅探视频流'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey<String>('stream-workspace-back-work')),
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('work-detail-chapter-ep1')),
        );
        await tester.pump();
        expect(backCount, 1);
        expect(cancelCount, 1);

        await tester.tap(find.byKey(const ValueKey('work-detail-tab-characters')));
        await tester.pump();
        expect(find.byKey(const ValueKey('work-detail-tab-empty-characters')), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('work-detail-tab-relations')));
        await tester.pump();
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('work-detail-floating-play-phase')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(
            const ValueKey<String>('work-detail-floating-cancel-phase'),
          ),
        );
        await tester.pump();
        expect(cancelCount, 2);

        await tester.pumpWidget(
          _wrapWithAppearance(
            WorkDetailView(
              model: buildModel(),
              playPhase: null,
            ),
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('work-detail-play-phase-ep1')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('work-detail-floating-play-phase')),
          findsNothing,
        );
      },
    );
  });

  group('v1.2.0 StreamWorkspace top-right notice safe area', () {
    testWidgets('positions error toast at top-right (top: 16, right: 20)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final store = BangumiDiscoveryStore(
        client: HttpBangumiSearchClient(
          client: MockClient((request) async {
            final isCalendar = request.url.path.endsWith('/calendar');
            // An empty season now starts a real disk fallback. Keep this
            // layout fixture self-contained with a valid discovery response.
            const items = [
              {'id': 1, 'name': 'Fixture', 'eps': 12},
            ];
            final payload = isCalendar
                ? const [
                    {
                      'weekday': {'id': 1},
                      'items': items,
                    },
                  ]
                : const {'total': 1, 'data': items};
            return http.Response.bytes(
              utf8.encode(jsonEncode(payload)),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }),
        ),
      );

      await tester.pumpWidget(
        _wrapWithAppearance(
          StreamWorkspace(
            embedded: true,
            workspaceStore: _FailingStreamWorkspaceStore(),
            storeFactory: () => store,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final noticeFinder = find.byKey(
        const ValueKey<String>('stream-workspace-notice'),
      );
      expect(noticeFinder, findsOneWidget);

      final positioned = tester.widget<Positioned>(
        find
            .ancestor(of: noticeFinder, matching: find.byType(Positioned))
            .first,
      );
      expect(positioned.top, 44);
      expect(positioned.right, 24);
      expect(positioned.left, isNull);
    });
  });

  group('v1.1.0 polish: heat seasonal filter, calendar score & AniZip stills', () {
    test(
      'fetchCurrentSeason sorts by heat, parses rating.score/rank, and filters 0-ep coverless entries',
      () async {
        String? capturedSort;
        final cover = Uri.https(
          'api.bgm.tv',
          '/v0/subjects/9002/image',
          const <String, String>{'type': 'large'},
        ).toString();
        final client = HttpBangumiSearchClient(
          client: MockClient((request) async {
            final body = jsonDecode(request.body) as Map<String, Object?>;
            capturedSort = body['sort'] as String?;
            return http.Response.bytes(
              utf8.encode(
                jsonEncode(<String, Object?>{
                  'total': 2,
                  'data': <Object?>[
                    <String, Object?>{
                      'id': 9001,
                      'name': 'Dirty Entry',
                      'name_cn': '脏数据条目',
                      'type': 2,
                      'eps': 0,
                    },
                    <String, Object?>{
                      'id': 9002,
                      'name': 'Frieren',
                      'name_cn': '葬送的芙莉莲',
                      'type': 2,
                      'eps': 28,
                      'images': <String, Object?>{'large': cover},
                      'rating': <String, Object?>{'score': 8.9, 'rank': 5},
                    },
                  ],
                }),
              ),
              200,
              headers: const <String, String>{
                'content-type': 'application/json',
              },
            );
          }),
        );

        final page = await client.fetchCurrentSeason(
          now: DateTime.utc(2026, 12, 20),
        );
        expect(capturedSort, 'heat');
        expect(page.items.map((e) => e.id), <int>[9002]);
        expect(page.items.single.score, 8.9);
        expect(page.items.single.rank, 5);
      },
    );

    test(
      'fetchEpisodeStills resolves AniList id then parses AniZip episodes and caches silently',
      () async {
        var aniListCalls = 0;
        var aniZipCalls = 0;
        final ep1Still = Uri.https(
          'api.bgm.tv',
          '/v0/subjects/400602/image',
          const <String, String>{'type': 'large'},
        ).toString();
        final client = HttpBangumiSearchClient(
          client: MockClient((request) async {
            if (request.url.host == 'graphql.anilist.co') {
              aniListCalls++;
              final body = jsonDecode(request.body) as Map<String, Object?>;
              final variables = body['variables'] as Map<String, Object?>?;
              final title = variables?['title'] as String?;
              if (title == '葬送のフリーレン') {
                return http.Response.bytes(
                  utf8.encode(
                    jsonEncode(<String, Object?>{
                      'data': <String, Object?>{
                        'Page': <String, Object?>{
                          'media': <Object?>[
                            <String, Object?>{
                              'id': 111111,
                              'title': <String, Object?>{
                                'native': 'Other Show',
                                'romaji': 'Other Show',
                              },
                            },
                            <String, Object?>{
                              'id': 154587,
                              'idMal': 52991,
                              'title': <String, Object?>{
                                'native': '葬送のフリーレン',
                                'romaji': 'Sousou no Frieren',
                              },
                            },
                          ],
                        },
                      },
                    }),
                  ),
                  200,
                  headers: const <String, String>{
                    'content-type': 'application/json',
                  },
                );
              }
              return http.Response('error', 502);
            }
            if (request.url.host == 'api.ani.zip' &&
                request.url.queryParameters['anilist_id'] == '154587') {
              aniZipCalls++;
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode(<String, Object?>{
                    'episodes': <String, Object?>{
                      '1': <String, Object?>{
                        'episodeNumber': 1,
                        'image': ep1Still,
                      },
                      '2': <String, Object?>{
                        'episodeNumber': 2,
                        'image': 'not-https-url',
                      },
                      'S1': <String, Object?>{
                        'image': ep1Still,
                      },
                    },
                  }),
                ),
                200,
                headers: const <String, String>{
                  'content-type': 'application/json',
                },
              );
            }
            return http.Response('error', 502);
          }),
        );

        final stills = await client.fetchEpisodeStills(
          400602,
          name: '葬送のフリーレン',
          nameCn: '葬送的芙莉莲',
        );
        expect(stills, <int, String>{1: ep1Still});
        expect(aniListCalls, 1);
        expect(aniZipCalls, 1);

        final cached = await client.fetchEpisodeStills(
          400602,
          name: '葬送のフリーレン',
          nameCn: '葬送的芙莉莲',
        );
        expect(cached, stills);
        expect(aniListCalls, 1);
        expect(aniZipCalls, 1);

        final fallback = await client.fetchEpisodeStills(
          999999,
          name: 'Unknown Anime',
        );
        expect(fallback, isEmpty);
      },
    );

    testWidgets('WorkDetailView renders 16:9 still card when stillUrl is set', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ep1Still = Uri.https(
        'api.bgm.tv',
        '/v0/subjects/400602/image',
        const <String, String>{'type': 'large'},
      ).toString();
      final model = WorkDetailViewModel(
        workId: 'bangumi:400602',
        title: '葬送的芙莉莲',
        gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
        selectedSeasonKey: 's1',
        selectedChapterKey: 'ep1',
        seasons: <WorkSeasonViewData>[
          WorkSeasonViewData(
            seasonKey: 's1',
            label: '第 1 季',
            chapters: <WorkChapterViewData>[
              WorkChapterViewData(
                chapterKey: 'ep1',
                episodeNumber: 1,
                title: '冒险的终点',
                durationLabel: '24:00',
                stillUrl: ep1Still,
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(_wrapWithAppearance(WorkDetailView(model: model)));
      await tester.pump();

      expect(
        find.byKey(const ValueKey<String>('work-detail-chapter-still-ep1')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('work-detail-source-summary-ep1')),
        findsNothing,
      );
      expect(find.byType(BackdropFilter), findsNothing);
    });

    test(
      'applyStreamEpisodeStills maps cross-season cumulative episode numbers to relative AniZip stills',
      () {
        final still1 = Uri.https('api.bgm.tv', '/v0/subjects/1/image').toString();
        final still2 = Uri.https('api.bgm.tv', '/v0/subjects/2/image').toString();
        final seasons = <WorkSeasonViewData>[
          WorkSeasonViewData(
            seasonKey: 's2',
            label: '第 2 季',
            chapters: <WorkChapterViewData>[
              WorkChapterViewData(
                chapterKey: 'ep26',
                seasonEpisodeNumber: 1,
                episodeNumber: 26,
                title: '第 26 集',
              ),
              WorkChapterViewData(
                chapterKey: 'ep27',
                seasonEpisodeNumber: 2,
                episodeNumber: 27,
                title: '第 27 集',
              ),
              WorkChapterViewData(
                chapterKey: 'sp1',
                episodeNumber: 1,
                kind: WorkChapterKind.special,
                title: 'SP1',
              ),
            ],
          ),
        ];
        final mapped = applyStreamEpisodeStills(seasons, <int, String>{
          1: still1,
          2: still2,
        });
        expect(mapped.single.chapters[0].stillUrl, still1);
        expect(mapped.single.chapters[1].stillUrl, still2);
        expect(mapped.single.chapters[2].stillUrl, isNull);
      },
    );

    testWidgets(
      'WorkDetailView shows bottom-center floating play phase capsule immediately while loading',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var cancelled = 0;
        final model = WorkDetailViewModel(
          workId: 'bangumi:400602',
          title: '葬送的芙莉莲',
          gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
          selectedSeasonKey: 's1',
          selectedChapterKey: 'ep1',
          seasons: <WorkSeasonViewData>[
            WorkSeasonViewData(
              seasonKey: 's1',
              label: '第 1 季',
              chapters: <WorkChapterViewData>[
                WorkChapterViewData(
                  chapterKey: 'ep1',
                  episodeNumber: 1,
                  title: '冒险的终点',
                ),
              ],
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapWithAppearance(
            WorkDetailView(
              model: model,
              playPhase: StreamPlayPhaseState(
                workId: 'bangumi:400602',
                chapterKey: 'ep1',
                phase: StreamPlayPhase.matchingRoute,
                startedAt: DateTime.now(),
                episodeNumber: 1,
              ),
              onCancelPlayPhase: () => cancelled++,
            ),
          ),
        );
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('work-detail-floating-play-phase')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey<String>('work-detail-floating-cancel-phase')),
        );
        await tester.pump();
        expect(cancelled, 1);
      },
    );

    testWidgets(
      'Home Continue card taps to detail, hover quick-play resumes, and Recent Additions deduplicates by canonicalId & subjectId',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final watchingAction = SeriesPlaybackAction.online(
          state: SeriesPlaybackState.watching,
          label: '继续观看 第 3 集',
          progress: 0.45,
        );
        final unwatchedAction = SeriesPlaybackAction.online(
          state: SeriesPlaybackState.unwatched,
          label: '在线追番',
        );
        const sharedSubject = BangumiSubjectCandidate(
          id: 400602,
          name: '葬送のフリーレン',
          nameCn: '葬送的芙莉莲',
        );
        final continueItems = <WorkspaceContinueCardModel>[
          WorkspaceContinueCardModel(
            seriesCanonicalId: 'local:frieren',
            title: '葬送的芙莉莲',
            action: watchingAction,
            discoverySubject: sharedSubject,
            gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
          ),
        ];
        final libraryItems = <WorkspaceSeriesCardModel>[
          WorkspaceSeriesCardModel(
            canonicalId: 'local:frieren',
            title: '葬送的芙莉莲',
            episodeCount: 28,
            action: watchingAction,
            discoverySubject: sharedSubject,
            gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
          ),
          WorkspaceSeriesCardModel(
            canonicalId: 'bangumi:400602',
            title: '葬送的芙莉莲（在线同源）',
            episodeCount: 28,
            action: unwatchedAction,
            discoverySubject: sharedSubject,
            isOnlineOnly: true,
            gradientPlaceholder: CoverGradientSpec.fromTitle('葬送的芙莉莲'),
          ),
          WorkspaceSeriesCardModel(
            canonicalId: 'bangumi:500001',
            title: '青之箱',
            episodeCount: 25,
            action: unwatchedAction,
            isOnlineOnly: true,
            gradientPlaceholder: CoverGradientSpec.fromTitle('青之箱'),
          ),
        ];

        final detailOpened = <String>[];
        final quickPlayed = <String>[];

        await tester.pumpWidget(
          _wrapWithAppearance(
            WorkspaceHomeView(
              layoutMode: HomeLayoutMode.efficiencyGrid,
              continueItems: continueItems,
              libraryItems: libraryItems,
              onPlayContinue: (item) => quickPlayed.add(item.seriesCanonicalId),
              onOpenContinueDrawer: (item) =>
                  detailOpened.add(item.seriesCanonicalId),
              onPlaySeries: (_) {},
              onOpenSeriesDrawer: (_) {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Both same canonicalId and same Bangumi subjectId are excluded from Recent Additions.
        expect(
          find.byKey(const ValueKey<String>('workspace-home-poster-local:frieren')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('workspace-home-poster-bangumi:400602')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey<String>('workspace-home-poster-bangumi:500001')),
          findsOneWidget,
        );

        final continueCard = find.byKey(
          const ValueKey<String>('workspace-continue-card-local:frieren'),
        );
        await tester.tap(continueCard);
        await tester.pump();
        expect(detailOpened, <String>['local:frieren']);
        expect(quickPlayed, isEmpty);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(continueCard));
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: continueCard,
            matching: find.byKey(const ValueKey<String>('vela-poster-quick-play')),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: continueCard,
            matching: find.byIcon(Icons.more_horiz_rounded),
          ),
          findsNothing,
        );
        expect(quickPlayed, isEmpty);
      },
    );
  });
}
