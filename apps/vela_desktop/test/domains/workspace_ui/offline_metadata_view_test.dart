import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaDataDir;
import 'package:vela_desktop/src/media/bangumi/index.dart'
    show StreamCoverCache;
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart' show VelaOverflowText, VelaTooltip;
import 'package:vela_desktop/src/ui/workspace/offline_metadata_notice.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/hero_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_home_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';

const _item = MediaItem(
  id: '1',
  providerId: 'installed',
  kind: MediaSourceKind.communityExtension,
  displayTitle: '片源第一集',
  locator: 'test:episode',
);
const _action = SeriesPlaybackAction.online(
  state: SeriesPlaybackState.unwatched,
);

void main() {
  late OfflineSession session;
  late Completer<MetadataPatch?> response;
  late List<MediaItem> opened;
  late List<WorkPlayRequest> plays;
  late int progress;
  late int probes;
  String? manual;
  MetadataPatch? cache;

  setUp(() {
    manual = null;
    cache = null;
    progress = 12000;
    probes = 0;
    opened = [];
    plays = [];
    session = OfflineSession(
      key: 'w',
      chain: MetadataChain({
        MetadataSourceTier.bangumiPrimary: (_, _) => response.future,
      }),
      snapshot: () => (
        progress: Duration(milliseconds: progress),
        manualTitle: manual,
        cached: cache,
      ),
      commit: (patch) => cache = patch,
      queue: () => const PlaybackQueue.empty(),
      calendar: () => ['周一 番剧甲', '周三 番剧乙'],
      searchSource: (q) => q == '片源' ? [_item] : [],
      searchIndex: (q) => q == '片源' ? [_item] : [],
      open: (_) => fail('UI must use existing playback intents'),
      startDanmaku: (_) {},
    );
  });

  Widget shell(Widget child, {bool scoped = true}) => MaterialApp(
    home: Scaffold(
      body: scoped
          ? OfflineMetadataScope(
              workId: 'w',
              session: session,
              onOpenItem: opened.add,
              child: child,
            )
          : child,
    ),
  );

  Widget home({bool empty = false, VoidCallback? sources}) => WorkspaceHomeView(
    layoutMode: HomeLayoutMode.efficiencyGrid,
    continueItems: const [],
    libraryItems: [
      if (!empty)
        WorkspaceSeriesCardModel(
          canonicalId: 'w',
          title: '原始标题',
          episodeCount: 2,
          action: _action,
          remoteCoverUrl: 'https://example.invalid/cover.jpg',
        ),
    ],
    onOpenSourcesTap: sources,
    onPlayContinue: (_) {},
    onOpenContinueDrawer: (_) {},
    onPlaySeries: (_) {},
    onOpenSeriesDrawer: (_) {},
  );

  Widget detail({
    String id = 'w',
    File? file,
    bool chapters = true,
    String? failure,
  }) => WorkDetailView(
    model: WorkDetailViewModel(
      workId: id,
      title: '原始标题',
      posterFile: file,
      failureMessage: failure,
      resume: WorkResumeViewData(chapterKey: 'ep1', positionMs: progress),
      seasons: [
        if (chapters)
          WorkSeasonViewData(
            seasonKey: 's',
            label: '正片',
            chapters: [
              for (var n = 1; n <= 2; n++)
                WorkChapterViewData(
                  chapterKey: 'ep$n',
                  title: '第$n集',
                  episodeNumber: n,
                  sources: const [
                    WorkPlaySourceViewData(
                      sourceId: 'stream-rule:r:1',
                      displayName: '已装来源',
                    ),
                  ],
                ),
            ],
          ),
      ],
    ),
    onOpenSourceProbeSheet: () => probes++,
    onPlayChapter: plays.add,
  );

  Future<void> wide(WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
  }

  testWidgets('overflow follows text scale and resize, including a real tooltip', (tester) async {
    const name = 'Single line';
    Future<void> render(double width, double scale) async {
      await tester.pumpWidget(shell(MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: SizedBox(
          width: width,
          child: const VelaOverflowText(name, style: TextStyle(fontSize: 14)),
        ),
      )));
      await tester.pumpAndSettle();
    }
    await render(220, 1);
    expect(find.byType(VelaTooltip), findsNothing);
    await render(220, 2);
    expect(find.byType(VelaTooltip), findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(find.byType(VelaOverflowText)));
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();
    expect(find.text(name), findsNWidgets(2));
    await mouse.removePointer();
    await tester.pump(const Duration(milliseconds: 500));
    await render(500, 2);
    expect(find.byType(VelaTooltip), findsNothing);
    expect(find.text(name), findsOneWidget);
  });

  testWidgets('clipped calendar scrolls to the end inside its original notice', (tester) async {
    session.lostNetwork();
    await tester.pumpWidget(shell(const SizedBox(
      width: 264, child: OfflineMetadataNotice(home: true),
    )));
    final text = find.textContaining('日历快照');
    expect(text, findsOneWidget);
    expect(find.ancestor(of: text, matching: find.byType(Tooltip)), findsNothing);
    expect(find.ancestor(of: text, matching: find.byType(VelaTooltip)), findsNothing);
    final view = find.ancestor(of: text, matching: find.byType(Scrollable));
    final position = tester.state<ScrollableState>(view).position;
    expect(position.maxScrollExtent, greaterThan(0));
    expect(tester.getSemantics(text).label, contains('周三 番剧乙'));
    await tester.drag(view, const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(position.pixels, position.maxScrollExtent);
    expect(find.text('搜索片源'), findsOneWidget);
  });

  testWidgets('detail only exposes a full-title popup on overflow', (tester) async {
    await wide(tester);
    await tester.pumpWidget(shell(detail(), scoped: false));
    await tester.pumpAndSettle();
    expect(find.text('原始标题'), findsWidgets);
    expect(find.byTooltip('原始标题'), findsNothing);
    expect(find.ancestor(of: find.text('原始标题'), matching: find.byType(VelaTooltip)), findsNothing);
  });

  testWidgets(
    'home omits offline metadata status row while empty state remains operable',
    (tester) async {
      await wide(tester);
      session.lostNetwork();
      await tester.pumpWidget(shell(home(empty: true)));
      expect(find.byType(OfflineMetadataNotice), findsNothing);
      expect(find.textContaining('暂无作品资料缓存'), findsNothing);
      expect(find.textContaining('日历快照'), findsNothing);
      expect(find.text('搜索片源'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'home offline snapshot preserves manual title and suppresses CDN without status row',
    (tester) async {
      session.lostNetwork();
      cache = const MetadataPatch(
        'w',
        '旧标题',
        cover: 'https://example.invalid/cache.jpg',
      );
      manual = '人工标题';
      await tester.pumpWidget(shell(home()));
      expect(find.byType(OfflineMetadataNotice), findsNothing);
      expect(find.textContaining('显示已保存的资料'), findsNothing);
      final poster = tester.widget<VelaPosterCard>(find.byType(VelaPosterCard));
      expect(poster.title, manual);
      expect(poster.remoteCoverUrl, isNull);
      expect(find.byType(StreamCoverImage), findsNothing);
    },
  );

  testWidgets(
    'unscoped home omits metadata notice and history buttons; detail keeps source and chapter actions',
    (tester) async {
      await wide(tester);
      var sources = 0;
      var history = 0;
      await tester.pumpWidget(
        shell(
          WorkspaceHomeView(
            layoutMode: HomeLayoutMode.efficiencyGrid,
            continueItems: const [],
            libraryItems: [
              WorkspaceSeriesCardModel(
                canonicalId: 'w',
                title: '原始标题',
                episodeCount: 2,
                action: _action,
                remoteCoverUrl: 'https://example.invalid/cover.jpg',
              ),
            ],
            onOpenSourcesTap: () => sources++,
            onHistory: () => history++,
            onPlayContinue: (_) {},
            onOpenContinueDrawer: (_) {},
            onPlaySeries: (_) {},
            onOpenSeriesDrawer: (_) {},
          ),
          scoped: false,
        ),
      );
      expect(find.byType(OfflineMetadataNotice), findsNothing);
      expect(find.text('查看来源'), findsNothing);
      expect(find.text('观看历史'), findsNothing);
      expect(sources, 0);
      expect(history, 0);
      // With continuing items present, home still omits the redundant history button
      // while preserving '查看全部 ›'.
      await tester.pumpWidget(
        shell(
          WorkspaceHomeView(
            layoutMode: HomeLayoutMode.efficiencyGrid,
            continueItems: const [
              WorkspaceContinueCardModel(
                seriesCanonicalId: 'w',
                title: '原始标题',
                action: SeriesPlaybackAction.online(
                  state: SeriesPlaybackState.watching,
                  progress: 0.5,
                  startPositionMs: 1000,
                ),
              ),
            ],
            libraryItems: [
              WorkspaceSeriesCardModel(
                canonicalId: 'w2',
                title: '另一部',
                episodeCount: 2,
                action: _action,
              ),
            ],
            onHistory: () => history++,
            onViewAllLibrary: () {},
            onPlayContinue: (_) {},
            onOpenContinueDrawer: (_) {},
            onPlaySeries: (_) {},
            onOpenSeriesDrawer: (_) {},
          ),
          scoped: false,
        ),
      );
      expect(find.byType(OfflineMetadataNotice), findsNothing);
      expect(find.text('观看历史'), findsNothing);
      expect(find.text('继续观看'), findsOneWidget);
      expect(find.text('查看全部 ›'), findsOneWidget);
      await tester.pumpWidget(shell(detail(failure: '资料获取失败'), scoped: false));
      await tester.pumpAndSettle();
      expect(find.text('资料获取失败'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('work-detail-open-source-probe')),
      );
      expect(probes, 1);
      await tester.tap(find.byKey(const ValueKey('work-detail-chapter-ep2')));
      expect(plays.single.chapterKey, 'ep2');
      expect(plays.single.startPositionMs, 0);
    },
  );

  testWidgets(
    'offline detail has manual title, scoped artwork and no fake playback',
    (tester) async {
      await wide(tester);
      session.lostNetwork();
      manual = '手动修正';
      cache = const MetadataPatch(
        'w',
        '缓存标题',
        cover: 'https://example.invalid/cdn.jpg',
      );
      await tester.pumpWidget(shell(detail(chapters: false)));
      expect(find.text('手动修正'), findsOneWidget);
      expect(find.byType(StreamCoverImage), findsNothing);
      expect(find.byIcon(Icons.movie_outlined), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('work-detail-continue')));
      expect(plays, isEmpty);
      await tester.tap(find.text('搜索片源'));
      expect(probes, 1);
      await tester.pumpWidget(shell(detail(id: 'other', chapters: false)));
      expect(find.text('手动修正'), findsNothing);
      expect(find.text('原始标题'), findsOneWidget);
    },
  );

  testWidgets(
    'cache file takes precedence, rejected CDN returns to placeholder',
    (tester) async {
      await wide(tester);
      const url = 'https://lain.bgm.tv/cover.jpg';
      final root = Directory.systemTemp.createTempSync('offline-poster-');
      final old = StreamCoverCache.instance;
      final calls = <String>[];
      final covers = StreamCoverCache.instance = StreamCoverCache(
        dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
        resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
        clientFactory: () async => MockClient((request) async {
          calls.add(request.url.path);
          if (request.url.path == '/failed.jpg') return http.Response('', 503);
          return http.Response.bytes(
            base64Decode(
              'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMwSpn2HwAEJAIsVIWyawAAAABJRU5ErkJggg==',
            ),
            200,
            headers: {'content-type': 'image/png'},
          );
        }),
      );
      addTearDown(() async {
        StreamCoverCache.instance = old;
        covers.close();
        await root.delete(recursive: true);
      });
      final file = await tester.runAsync(() => covers.resolve(url));
      expect(file, isNotNull);
      // Finish both FileImage reads outside FakeAsync so Windows can release
      // the real cache file before the temporary directory is removed.
      await tester.pumpWidget(shell(const SizedBox.shrink()));
      final context = tester.element(find.byType(Scaffold));
      await tester.runAsync(() async {
        final provider = FileImage(file!);
        await precacheImage(provider, context);
        if (context.mounted) {
          await precacheImage(ResizeImage(provider, width: 160), context);
        }
      });
      cache = const MetadataPatch('w', '缓存标题', cover: url);
      await tester.pumpWidget(shell(detail(chapters: false)));
      final blur = tester.widget<ImageFiltered>(find.descendant(
        of: find.byType(AtmosphericBackdrop),
        matching: find.byType(ImageFiltered),
      ));
      final boundary = find.descendant(
        of: find.byType(AtmosphericBackdrop),
        matching: find.byType(RepaintBoundary),
      );
      expect(boundary, findsOneWidget);
      expect(find.descendant(of: boundary, matching: find.byType(ShaderMask)), findsOneWidget);
      expect(find.descendant(of: boundary, matching: find.byWidget(blur)), findsOneWidget);
      expect((blur.child! as Image).image, ResizeImage(FileImage(file!), width: 160));
      expect(find.byType(StreamCoverImage), findsNothing);
      expect(
        find.byWidgetPredicate(
          (w) => w is Image && w.image == FileImage(file),
        ),
        findsOneWidget,
      );
      cache = const MetadataPatch(
        'w',
        '缓存标题',
        cover: 'https://lain.bgm.tv/failed.jpg',
      );
      await tester.pumpWidget(shell(detail(chapters: false)));
      for (
        var i = 0;
        i < 40 &&
            find.byKey(const ValueKey('cover-image-error')).evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(calls, ['/cover.jpg', '/failed.jpg']);
      expect(find.byKey(const ValueKey('cover-image-error')), findsOneWidget);
      expect(find.byIcon(Icons.movie_outlined), findsWidgets);
    },
  );

  testWidgets(
    'failed recovery retains the snapshot and permits episode selection',
    (tester) async {
      await wide(tester);
      cache = const MetadataPatch('w', '保存的标题');
      session.lostNetwork();
      response = Completer();
      final result = session.recover();
      await tester.pumpWidget(shell(detail()));
      response.completeError(MetadataFailure.disconnected);
      await tester.pump();
      expect(session.phase, ConnectionPhase.online);
      expect(
        (await result).attempts.single.failure,
        MetadataFailure.disconnected,
      );
      await tester.pumpWidget(shell(detail(failure: '资料刷新失败')));
      await tester.pumpAndSettle();
      expect(find.text('保存的标题'), findsOneWidget);
      expect(find.text('资料刷新失败'), findsOneWidget);
      expect(find.textContaining('正在刷新资料'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('work-detail-chapter-ep2')));
      expect(plays.single.chapterKey, 'ep2');
      expect(plays.single.reason, WorkPlayReason.chapterTap);
    },
  );

  testWidgets(
    'progress edit and manual title survive recovery and page disposal',
    (tester) async {
      await wide(tester);
      session.lostNetwork();
      response = Completer();
      final result = session.recover();
      await tester.pumpWidget(shell(detail()));
      expect(find.textContaining('正在刷新资料'), findsOneWidget);
      progress = 55000;
      manual = '新修正';
      await tester.pumpWidget(shell(detail()));
      await tester.tap(find.byKey(const ValueKey('work-detail-continue')));
      expect(plays.single.startPositionMs, 55000);
      expect(plays.single.reason, WorkPlayReason.continueWatching);
      await tester.pumpWidget(const SizedBox.shrink());
      response.complete(const MetadataPatch('w', '恢复的资料'));
      await tester.pump();
      expect(cache?.title, '恢复的资料');
      await result;
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(shell(detail()));
      expect(find.text('新修正'), findsOneWidget);
      expect(find.textContaining('正在刷新资料'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('work-detail-continue')));
      expect(plays.last.startPositionMs, 55000);
    },
  );
}
