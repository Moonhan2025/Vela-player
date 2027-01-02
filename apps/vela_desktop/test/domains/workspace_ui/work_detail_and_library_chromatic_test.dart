import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, ImageFilter, PictureRecorder, TileMode;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaDataDir;
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/workspace/immersive_scrollbar.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/cards.dart';
import 'package:vela_desktop/src/ui/workspace/stream_repository_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_rule_view.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/hero_widgets.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_continue_card.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_library_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_series_drawer.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sources_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_star_orbit_empty_state.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;
import 'chromatic_theme_and_motion_integration_test.dart' show mountChromaticShell;

const _done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
const _light = VelaSurfaceTheme.chromaticLight;
const _second = BangumiSubjectCandidate(id: 2, name: 'Second', nameCn: '');

VelaVisualTokens _tokens(VelaSurfaceTheme theme) =>
    VelaVisualTokens.fromPreferences(
      AppearancePreferences(
        surfaceTheme: theme,
        qualityTier: VisualQualityTier.cinema,
      ),
    );

Future<void> _desktop(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1440, 1100));
  addTearDown(() => t.binding.setSurfaceSize(null));
}

Widget _host(Widget child, {VelaSurfaceTheme theme = _light}) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: _tokens(theme),
    child: Scaffold(body: child),
  ),
);

WorkDetailViewModel _model(int id, {File? poster}) => WorkDetailViewModel(
  workId: 'bangumi:$id',
  title: 'Work $id',
  posterFile: poster,
  gradientPlaceholder: CoverGradientSpec.fromTitle('Work $id'),
  relatedGroups: const {
    '主线': [_second],
  },
  subjectDetail: BangumiSubjectDetail(
    subjectId: id,
    rating: const BangumiSubjectRating(
      score: 8,
      total: 3,
      counts: {6: 1, 9: 2},
    ),
  ),
  seasons: [
    WorkSeasonViewData(
      seasonKey: 's',
      label: 'Season',
      chapters: [
        WorkChapterViewData(
          chapterKey: 'first',
          episodeNumber: 1,
          title: 'Episode',
          sources: const [
            WorkPlaySourceViewData(
              sourceId: 'local',
              displayName: 'Local',
              isLocal: true,
            ),
          ],
        ),
      ],
    ),
  ],
);

Widget _library(
  ValueChanged<WorkspaceSeriesCardModel> open, {
  ValueChanged<WorkspaceLibrarySort>? onSort,
  WorkspaceLibraryViewMode mode = WorkspaceLibraryViewMode.grid,
}) => WorkspaceLibraryView(
  items: [
    for (var i = 0; i < 24; i++)
      WorkspaceSeriesCardModel(
        canonicalId: 'series-$i',
        title: 'Series $i',
        episodeCount: 3,
        action: _done,
        gradientPlaceholder: CoverGradientSpec.fromTitle('Series $i'),
      ),
  ],
  hasNetworkSources: false,
  activeFilter: WorkspaceSourceFilter.all,
  onFilterChanged: (_) {},
  sort: WorkspaceLibrarySort.title,
  onSortChanged: onSort ?? (_) {},
  viewMode: mode,
  onViewModeChanged: (_) {},
  onPlaySeries: (_) => fail('Completed series must open the drawer'),
  onOpenDrawer: open,
);

Finder _key(String value) => find.byKey(ValueKey(value));

void main() {
  testWidgets('detail disk hit restores remounted continue and calendar posters at 2x', (t) async {
    t.view.devicePixelRatio = 2;
    t.view.physicalSize = const Size(3840, 2160);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    const redirect = 'https://api.bgm.tv/v0/subjects/42/image?type=large';
    const direct = 'https://lain.bgm.tv/pic/cover/l/ab/cd/42.jpg';
    const subject = BangumiSubjectCandidate(id: 42, name: 'Work', nameCn: '', coverUrl: redirect);
    final root = Directory.systemTemp.createTempSync('vela-cover-return-');
    final data = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final previous = StreamCoverCache.instance;
    final cache = StreamCoverCache.instance = StreamCoverCache(dataDir: data);
    addTearDown(() {
      cache.close();
      StreamCoverCache.instance = previous;
      StreamCoverImage.resolveForTesting = null;
      root.deleteSync(recursive: true);
    });
    final requests = <String>[];
    StreamCoverImage.resolveForTesting = (url, _) async {
      requests.add(url);
      return null;
    };
    Widget cards() => _host(Column(children: [
      SizedBox(width: 200, height: 360, child: WorkspaceContinueCard(
        model: const WorkspaceContinueCardModel(
          seriesCanonicalId: 'online', title: 'Work', action: _done,
          discoverySubject: subject, isOnlineOnly: true, remoteCoverUrl: redirect,
        ),
        onTap: () {}, onOpenDrawer: () {},
      )),
      CalendarHorizontalCard(
        subject: subject, tokens: _tokens(_light), isFavorite: false, onOpen: () {},
      ),
    ]));
    await t.pumpWidget(cards());
    await t.pumpAndSettle();
    expect(requests, [redirect, redirect]);
    expect(find.byKey(const ValueKey('cover-image-error')), findsNWidgets(2));
    final directory = Directory(data.child('stream_covers'))..createSync(recursive: true);
    final file = File('${directory.path}/${deriveThumbnailCacheKey(direct)}.jpg');
    final context = t.element(find.byType(WorkspaceContinueCard));
    await t.runAsync(() async {
      final image = await createTestImage(width: 800, height: 1200);
      final bytes = (await image.toByteData(format: ImageByteFormat.png))!;
      image.dispose();
      await file.writeAsBytes(bytes.buffer.asUint8List());
      final resolved = (await cache.resolve(direct))!;
      // Decode the actual file outside the fake clock for the backdrop, hero and shelf.
      for (final width in [160, 480, 640]) {
        if (!context.mounted) throw StateError('Cover host unmounted');
        await precacheImage(ResizeImage(FileImage(resolved), width: width), context);
      }
    });
    expect(cache.peek(direct), isNotNull);
    await t.pumpWidget(_host(WorkDetailView(model: WorkDetailViewModel(
      workId: 'bangumi:42', title: 'Work', posterUrl: redirect,
      subjectDetail: BangumiSubjectDetail(subjectId: 42, coverUrl: direct),
    ))));
    await t.pumpAndSettle();
    final detail = t.widget<StreamCoverImage>(find.byType(StreamCoverImage));
    expect((detail.workKey, detail.url), ('bangumi:42', direct));
    expect(t.widget<VelaImageFadeIn>(find.byType(VelaImageFadeIn)).ready, isTrue);
    await t.pumpWidget(cards());
    await t.pumpAndSettle();
    final posters = find.descendant(of: find.byType(StreamCoverImage), matching: find.byType(RawImage));
    expect(posters, findsNWidgets(2), reason: 'Requests: $requests');
    for (final poster in t.widgetList<RawImage>(posters)) {
      expect(poster.image?.width, 640);
    }
    expect(requests, [redirect, redirect]);
    expect(t.binding.transientCallbackCount, 0);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('repository, install stages, rules and orbit let the mist show through', (t) async {
    await _desktop(t);
    final boundary = GlobalKey();
    final pages = {
      'repository': StreamRepositoryView(model: StreamRepositoryViewModel()),
      'preview': StreamRepositoryView(model: StreamRepositoryViewModel(
        installPreview: StreamRepositoryPreview(entries: const []),
      )),
      'result': StreamRepositoryView(model: StreamRepositoryViewModel(
        installResult: const StreamRepositoryResult(title: 'Done', message: 'Installed'),
      )),
      'rules': StreamRuleView(model: StreamRuleManagerViewModel()),
      'orbit': const WorkspaceStarOrbitEmptyState(),
    };
    for (final theme in VelaSurfaceTheme.values) {
      for (final page in pages.entries) {
        await t.pumpWidget(_host(
          RepaintBoundary(key: boundary, child: SizedBox.expand(child: page.value)),
          theme: theme,
        ));
        await t.pumpAndSettle();
        // Sample the page alone, excluding the opaque shell behind it. This
        // also detects full-canvas fills recorded inside the orbit picture.
        final alphas = await t.runAsync(() async {
          final layer = t.renderObject<RenderRepaintBoundary>(find.byKey(boundary));
          final image = await layer.toImage(pixelRatio: .25);
          try {
            final rgba = (await image.toByteData())!;
            // Stay above the preview's intentionally solid bottom action bar.
            return [for (final y in [2, 120, 190]) rgba.getUint8(4 * (image.width * y + 2) + 3)];
          } finally {
            image.dispose();
          }
        });
        expect(alphas, everyElement(lessThan(255)), reason: '$theme ${page.key}');
      }
    }
  });

  testWidgets('library and local sources retain one opaque full-window canvas', (t) async {
    await _desktop(t);
    final dir = Directory.systemTemp.createTempSync('vela-stage-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final player = emptyShellFixture(dir).controller, store = AppearanceStore(directory: dir);
    final ws = WorkspaceShellCoordinator(controller: player, appearanceStore: store,
        allowFrameExtraction: false, allowRemoteCoverFetch: false);
    final prefs = ValueNotifier(AppearancePreferences.defaults);
    final thumbs = ValueNotifier(<String, File>{});
    for (final close in [player.dispose, store.dispose, ws.dispose, prefs.dispose, thumbs.dispose]) {
      addTearDown(close);
    }
    await ws.refresh();
    final canvas = GlobalKey();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: RepaintBoundary(key: canvas, child: HomeLandingSlot(
      controller: player, workspaceCoordinator: ws, appearance: prefs, thumbnails: thumbs,
      brandMarkKey: GlobalKey(), hideBrandMark: false, onOpenControlCenter: () {},
    )))));
    for (final theme in VelaSurfaceTheme.values) {
      prefs.value = AppearancePreferences(surfaceTheme: theme);
      List<int>? reference;
      for (final tab in [WorkspaceTab.discovery, WorkspaceTab.library, WorkspaceTab.sources]) {
        ws.selectTab(tab);
        await t.pumpAndSettle();
        final mask = _key('workspace-stage-mask'), mist = find.byType(ChromaticMistBackground);
        expect(t.widget<ColoredBox>(mask).color, _tokens(theme).canvasColor);
        expect(t.widget<ColoredBox>(mask).color.a, 1);
        expect(t.getRect(mist), t.getRect(mask));
        // Sample the blank gutter just inside the sidebar, using the bare discovery slot as reference.
        final pixels = await t.runAsync(() async {
          final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(canvas));
          final image = await boundary.toImage(pixelRatio: .25);
          final width = image.width;
          final bytes = (await image.toByteData())!;
          image.dispose();
          return [for (final y in [20, 140, 255]) bytes.getUint32(4 * (y * width + 19))];
        });
        expect(pixels, isNotNull);
        reference ??= pixels!;
        expect(pixels, reference);
        expect(reference.toSet(), theme == VelaSurfaceTheme.oledBlack ? {0x000000ff} : hasLength(greaterThan(1)));
        if (tab == WorkspaceTab.discovery) {
          expect(_key('workspace-discovery-slot-placeholder'), findsOneWidget);
          continue;
        }
        final view = find.byType(tab == WorkspaceTab.library ? WorkspaceLibraryView : WorkspaceSourcesView);
        final layers = find.descendant(of: view, matching: find.byType(ColoredBox));
        expect(t.widget<ColoredBox>(layers.first).color.a, 0);
      }
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('sidebar insets discovery and detail foreground only', (t) async {
    final app = await mountChromaticShell(t);
    await t.runAsync(() => app.store.setNavLayout(WorkspaceNavLayout.sidebar));
    await t.pumpAndSettle();
    await t.tap(_key('workspace-sidebar-tab-discovery'));
    // Discovery may still be showing its loading spinner during the entrance.
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    final workspace = _key('stream-workspace-discovery');
    final canvas = t.getRect(find.byType(ChromaticMistBackground));
    expect(canvas.left, 0);
    expect(t.getRect(workspace), canvas);
    expect(t.getTopLeft(_key('stream-discovery-view')).dx, WorkspaceSidebar.barWidth);
    t.widget<StreamWorkspace>(workspace).controller!.openSubject(
      const BangumiSubjectCandidate(id: 0, name: 'Local', nameCn: ''),
    );
    await t.pumpAndSettle();
    expect(find.byType(ChromaticMistBackground), findsOneWidget);
    expect(t.getRect(find.byType(WorkDetailView)), canvas);
    final backdrop = t.getRect(find.byType(AtmosphericBackdrop));
    expect(backdrop.left, 0);
    expect(backdrop.right, canvas.right);
    expect(t.getTopLeft(_key('stream-workspace-back-work')).dx, WorkspaceSidebar.barWidth + 28);
    expect(t.getTopLeft(find.byType(VelaPosterFlightTarget)).dx, WorkspaceSidebar.barWidth + 28);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 3));
  });

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('$theme detail feathers into the full-width host mist', (t) async {
      await _desktop(t);
      final tokens = _tokens(theme);
      final composite = GlobalKey(), overlay = GlobalKey();
      // Seed both real image keys. A black cover is the worst case for light-mode text.
      final poster = File('fixture-feather-${theme.name}.png');
      final recorder = PictureRecorder();
      Canvas(recorder).drawColor(
        tokens.isLight ? const Color(0xff000000) : tokens.textPrimaryColor,
        BlendMode.src,
      );
      final picture = recorder.endRecording();
      final image = picture.toImageSync(160, 240);
      picture.dispose();
      addTearDown(image.dispose);
      for (final provider in <ImageProvider>[
        FileImage(poster),
        ResizeImage(FileImage(poster), width: 160),
      ]) {
        final key = await provider.obtainKey(ImageConfiguration.empty);
        imageCache.putIfAbsent(
          key,
          () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image.clone()))),
        );
        addTearDown(() => imageCache.evict(key));
      }
      await t.pumpWidget(_host(
        RepaintBoundary(
          key: composite,
          child: Stack(fit: StackFit.expand, children: [
            ColoredBox(
              color: tokens.canvasColor,
              child: ChromaticMistBackground(tokens: tokens),
            ),
            RepaintBoundary(
              key: overlay,
              child: WorkDetailView(
                model: _model(1, poster: poster),
                onBack: () {},
                leftSafeInset: WorkspaceSidebar.barWidth,
              ),
            ),
          ]),
        ),
        theme: theme,
      ));
      await t.pumpAndSettle();
      expect(t.getTopLeft(_key('work-detail-chapter-first')).dx, greaterThanOrEqualTo(96));
      final artwork = find.byType(AtmosphericBackdrop);
      if (tokens.oledPureBlack) {
        expect(artwork, findsNothing);
      } else {
        expect(t.getRect(artwork), const Rect.fromLTWH(0, 0, 1440, 540));
        final mask = find.descendant(of: artwork, matching: find.byType(ShaderMask));
        expect(t.widget<ShaderMask>(mask).blendMode, BlendMode.dstIn);
        // A fractional scroll must not expose the GPU mask's last pixel row.
        expect(t.getRect(mask).bottom, greaterThan(t.getRect(artwork).bottom));
        // Opacity saveLayer is folded into dstIn stops; outer RepaintBoundary wraps ShaderMask.
        expect(find.descendant(of: mask, matching: find.byType(Opacity)), findsNothing);
        expect(find.descendant(of: mask, matching: find.byType(RepaintBoundary)), findsNothing);
        expect(
          find.descendant(
            of: artwork,
            matching: find.ancestor(of: mask, matching: find.byType(RepaintBoundary)),
          ),
          findsOneWidget,
        );
        final blur = find.descendant(of: mask, matching: find.byType(ImageFiltered));
        expect(t.getRect(blur), t.getRect(artwork));
        final raw = find.descendant(of: blur, matching: find.byType(RawImage));
        expect(t.widget<RawImage>(raw).image?.width, 160);
      }
      // Inspect the overlay separately so matching mist colors cannot hide an opaque tail.
      for (final key in [overlay, composite]) {
        final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(key));
        final bytes = (await t.runAsync(() async {
          final image = await boundary.toImage();
          try {
            return await image.toByteData();
          } finally {
            image.dispose();
          }
        }))!;
        int pixel(int x, int y) => bytes.getUint32(4 * (y * 1440 + x));
        int alpha(int y) => pixel(68, y) & 255;
        if (key == overlay) {
          expect(alpha(539), lessThanOrEqualTo(1));
          expect(alpha(540), 0);
          if (tokens.isLight) {
            // B7 light backdrop (38% mask + 10% top canvas mist) stays visibly luminous and preserves AAA >= 7:1.
            expect(alpha(40), inInclusiveRange(85, 130));
            expect(alpha(40), greaterThan(alpha(300)));
            expect(alpha(455), lessThanOrEqualTo(24));
          } else if (!tokens.oledPureBlack) {
            expect(alpha(40), greaterThan(alpha(455)));
            expect(alpha(455), greaterThan(alpha(465)));
            expect(alpha(465), greaterThan(0));
          }
          continue;
        }
        if (tokens.oledPureBlack) {
          for (final y in [40, 455, 465, 540]) {
            expect(pixel(68, y), 0x000000ff);
          }
        }
        if (tokens.isLight) {
          final argb = 0xff000000 | (pixel(68, 120) >> 8);
          expect(wcagContrastRatio(tokens.textPrimaryArgb, argb), greaterThanOrEqualTo(7));
        }
        // Average small patches to remove grain, staying on each side of x=68.
        for (final shift in [8, 16, 24]) {
          double channel(int x, int y) {
            var sum = 0;
            for (var i = x - 2; i <= x + 2; i++) {
              for (var j = y - 2; j <= y + 2; j++) {
                sum += (pixel(i, j) >> shift) & 255;
              }
            }
            return sum / 25;
          }
          expect(channel(65, 160), closeTo(channel(71, 160), 2));
          expect(channel(68, 455), closeTo(channel(68, 465), 4));
          expect(channel(68, 537), closeTo(channel(68, 543), 2));
        }
      }
    });

    testWidgets('$theme detail keeps four readable tabs and a finite chart', (
      t,
    ) async {
      await _desktop(t);
      final tokens = _tokens(theme);
      final model = _model(1);
      await t.pumpWidget(_host(Stack(fit: StackFit.expand, children: [
        ChromaticMistBackground(tokens: tokens),
        WorkDetailView(model: model),
      ]), theme: theme));
      await t.pumpAndSettle();
      final mist = find.byType(ChromaticMistBackground);
      expect(mist, findsOneWidget);
      expect(find.descendant(of: find.byType(WorkDetailView), matching: mist), findsNothing);
      expect(t.getRect(mist), t.getRect(find.byType(WorkDetailView)));
      expect(t.widget<ChromaticMistBackground>(mist).tokens.canvasColor, tokens.canvasColor);
      expect(
        t.widget<Text>(find.text('Work 1')).style?.color,
        tokens.textPrimaryColor,
      );
      expect(find.byType(VelaSmoothWheelScroll), findsOneWidget);
      expect(find.byType(VelaStaggeredBarReveal), findsNothing);
      await t.tap(_key('work-detail-rating-toggle'));
      await t.pumpAndSettle();
      expect(find.byType(VelaStaggeredBarReveal), findsWidgets);
      await t.tap(_key('work-detail-rating-toggle'));
      await t.pumpAndSettle();
      expect(find.byType(VelaStaggeredBarReveal), findsNothing);
      expect(t.binding.transientCallbackCount, 0);
      expect(
        t
            .widget<VelaPosterFlightTarget>(find.byType(VelaPosterFlightTarget))
            .workKey,
        model.workId,
      );
      WorkspacePill indicator(String group) => t.widget<WorkspacePill>(find.descendant(
        of: _key('work-detail-$group-group'), matching: find.byType(WorkspacePill),
      ));
      expect(indicator('mode').count, 3);
      expect(indicator('mode').index, model.sourceMode.index);
      const labels = ['选集', '角色', '制作人员', '关联系列'];
      for (final i in [1, 2, 3, 0]) {
        await t.tap(find.text(labels[i]));
        await t.pumpAndSettle();
        final pill = indicator('tab');
        expect(pill.count, 4);
        expect(pill.index, i);
        expect(
          t.widget<Text>(find.text(labels[i])).style?.color,
          tokens.textPrimaryColor,
        );
        if (i == 1) expect(_key('work-detail-tab-empty-characters'), findsOneWidget);
        if (i == 2) expect(_key('work-detail-tab-empty-staff'), findsOneWidget);
        if (i == 3) expect(find.text('Second'), findsOneWidget);
      }
      final card = _key('work-detail-chapter-first');
      final size = t.getSize(card);
      expect(size.width / size.height, closeTo(16 / 9, .01));
      expect(find.byType(VelaTactilePress), findsWidgets);
      final state = t.state<WorkDetailViewState>(find.byType(WorkDetailView));
      final pending = state.openSourcePicker(model.allChapters.single);
      await t.pumpAndSettle();
      final popover = find.byType(VelaAnchoredSpringPopover);
      expect(popover, findsOneWidget);
      expect(
        VelaAppearanceScope.of(t.element(popover)).textPrimaryColor,
        tokens.textPrimaryColor,
      );
      await t.tap(_key('work-detail-source-cancel'));
      await t.pumpAndSettle();
      await pending;
      expect(popover, findsNothing);
    });

    testWidgets('$theme scrollbar widens on scroll, then returns to rest', (
      t,
    ) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await t.pumpWidget(
        _host(
          Theme(
            data: ThemeData(platform: TargetPlatform.windows),
            child: ImmersiveScrollbar(
              controller: controller,
              child: ListView(
                controller: controller,
                children: const [SizedBox(height: 2500)],
              ),
            ),
          ),
          theme: theme,
        ),
      );
      ScrollbarThemeData style() =>
          ScrollbarTheme.of(t.element(find.byType(Scrollbar)));
      double width() => style().thickness!.resolve({})!;
      final rest = width();
      expect(
        style().thumbColor!.resolve({})!.withValues(alpha: 1),
        _tokens(theme).textPrimaryColor,
      );
      expect(
        style().thickness!.resolve({WidgetState.hovered}),
        greaterThan(rest),
      );
      controller.jumpTo(250);
      await t.pump();
      await t.pump(const Duration(milliseconds: 160));
      expect(width(), greaterThan(rest));
      await t.pump(const Duration(seconds: 1));
      await t.pumpAndSettle();
      expect(width(), rest);
      expect(t.binding.transientCallbackCount, 0);
    });
  }

  testWidgets('decoded frame replaces shimmer and finishes fading in 160ms', (
    t,
  ) async {
    await _desktop(t);
    final file = File('fixture-first-frame.jpg');
    final provider = ResizeImage(FileImage(file), width: 400);
    final key = await provider.obtainKey(ImageConfiguration.empty);
    final decoded = Completer<ImageInfo>();
    imageCache.putIfAbsent(
      key,
      () => OneFrameImageStreamCompleter(decoded.future),
    );
    addTearDown(() => imageCache.evict(key));
    final image = await t.runAsync(() => createTestImage(width: 16, height: 9));
    final pending = Completer<File?>();
    await t.pumpWidget(
      _host(
        WorkDetailView(
          model: _model(1),
          resolveLocalFrame: (_, _, _) => pending.future,
        ),
      ),
    );
    await t.pump();
    expect(find.byType(VelaSkeletonShimmer), findsOneWidget);
    pending.complete(file);
    await t.pump();
    await t.pump();
    expect(find.byType(VelaSkeletonShimmer), findsOneWidget);
    decoded.complete(ImageInfo(image: image!));
    await t.pump();
    await t.pump();
    expect(find.byType(VelaSkeletonShimmer), findsNothing);
    final fade = find.descendant(
      of: _key('work-detail-chapter-first'),
      matching: find.byType(VelaImageFadeIn),
    );
    double opacity() => t
        .widget<Opacity>(
          find.descendant(of: fade, matching: find.byType(Opacity)),
        )
        .opacity;
    await t.pump(const Duration(milliseconds: 80));
    expect(opacity(), inExclusiveRange(0, 1));
    await t.pump(const Duration(milliseconds: 80));
    expect(opacity(), 1);
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('rule status badges appear immediately with AA contrast', (
    t,
  ) async {
    await _desktop(t);
    await t.pumpWidget(
      _host(
        StreamRuleView(
          model: StreamRuleManagerViewModel(
            rules: const [
              StreamRuleEntryViewData(ruleId: 'a', name: 'A', enabled: true),
              StreamRuleEntryViewData(
                ruleId: 'b',
                name: 'B',
                compatible: false,
              ),
            ],
          ),
        ),
      ),
    );
    expect(find.byType(VelaFirstScreenStagger), findsNothing);
    for (final id in ['a', 'b']) {
      for (final kind in ['imported', 'compatible', 'enabled', 'recent']) {
        final tag = _key('stream-rule-$kind-$id');
        final text = t.widget<Text>(
          find.descendant(of: tag, matching: find.byType(Text)),
        );
        final box = t.widget<DecoratedBox>(
          find.descendant(of: tag, matching: find.byType(DecoratedBox)),
        );
        final bg = (box.decoration as BoxDecoration).color!;
        final fg = text.style!.color!;
        expect(bg.a, 1);
        expect(fg.a, 1);
        expect(
          wcagContrastRatio(fg.toARGB32(), bg.toARGB32()),
          greaterThanOrEqualTo(4.5),
        );
      }
    }
  });

  testWidgets(
    'related poster lands on the next work and releases flight and tint',
    (t) async {
      await _desktop(t);
      final flight = VelaPosterFlightController();
      final ambient = ChromaticAmbientController();
      addTearDown(flight.dispose);
      addTearDown(ambient.dispose);
      var model = _model(1);
      var backs = 0;
      await t.pumpWidget(
        _host(
          ChromaticAmbientScope(
            controller: ambient,
            child: VelaPosterFlightScope(
              controller: flight,
              child: StatefulBuilder(
                builder: (_, update) => WorkDetailView(
                  key: ValueKey(model.workId),
                  model: model,
                  onBack: () => backs++,
                  onOpenRelatedSubject: (subject) =>
                      update(() => model = _model(subject.id)),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final first = ambient.coverSourceId;
      expect(first, isNotNull);
      await t.tap(find.text('关联系列'));
      await t.pumpAndSettle();
      await t.tap(find.text('Second'));
      await t.pump();
      expect(flight.hiddenTargetWorkKey, 'bangumi:2');
      expect(flight.hasActiveOverlay, isTrue);
      // Cover sampling is deferred until after the poster flight settles.
      expect(ambient.coverSourceId, isNull);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(flight.hasActiveOverlay, isFalse);
      await t.pumpAndSettle();
      expect(ambient.coverSourceId, isNotNull);
      expect(ambient.coverSourceId, isNot(first));
      flight.captureSource(
        workKey: model.workId,
        sourceContext: t.element(find.text('Work 2')),
      );
      await t.pump();
      expect(flight.hasActiveOverlay, isTrue);
      final beforeBack = backs;
      await t.tap(_key('stream-workspace-back-work'));
      expect(backs, beforeBack + 1);
      expect(flight.hasActiveOverlay, isFalse);
      await t.pumpAndSettle();
      flight.captureSource(
        workKey: model.workId,
        sourceContext: t.element(find.text('Work 2')),
      );
      await t.pump();
      expect(flight.isFlying, isTrue);
      await t.pumpWidget(const SizedBox());
      await t.pump();
      expect(flight.hasActiveOverlay, isFalse);
      expect(ambient.coverSourceId, isNull);
    },
  );

  for (final mode in WorkspaceLibraryViewMode.values) {
    testWidgets(
      'library $mode flights survive an interrupted drawer reversal',
      (t) async {
        await _desktop(t);
        final flight = VelaPosterFlightController();
        addTearDown(flight.dispose);
        WorkspaceDrawerModel? series;
        late StateSetter rebuild;
        void open(WorkspaceSeriesCardModel card) => rebuild(() {
          series = WorkspaceDrawerModel(
            seriesCanonicalId: card.canonicalId,
            title: card.title,
            subtitle: 'Local',
            primaryActionLabel: 'Replay',
            primaryAction: _done,
          );
        });
        await t.pumpWidget(
          _host(
            VelaPosterFlightScope(
              controller: flight,
              child: StatefulBuilder(
                builder: (_, update) {
                  rebuild = update;
                  return Stack(
                    children: [
                      _library(open, mode: mode),
                      WorkspaceSeriesDrawer(
                        isOpen: series != null,
                        model: series,
                        onClose: () => update(() => series = null),
                        onPrimaryPlay: (_) {},
                        onPlayEpisode: (_) {},
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(find.byType(VelaSmoothWheelScroll), findsOneWidget);
        final stagger = t.widgetList<VelaFirstScreenStagger>(
          find.byType(VelaFirstScreenStagger),
        );
        expect(stagger.length, inInclusiveRange(1, 12));
        expect(stagger.map((s) => s.index), everyElement(lessThan(12)));
        final item = mode == WorkspaceLibraryViewMode.grid ? 'poster' : 'row';
        await t.tap(_key('workspace-library-$item-series-0'));
        await t.pump();
        expect(flight.hiddenTargetWorkKey, 'series-0');
        expect(flight.isFlying, isTrue);
        await t.pump();
        final flyingPoster = find.byWidgetPredicate(
          (w) => w is RepaintBoundary && w.child is ClipRRect && (w.child as ClipRRect).child is ColoredBox,
        );
        final box = t.renderObject<RenderBox>(flyingPoster);
        final origin = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size).size;
        if (mode == WorkspaceLibraryViewMode.grid) {
          expect(origin.aspectRatio, closeTo(2 / 3, .001));
        } else {
          expect(origin, const Size(42, 58));
        }
        final panel = _key('workspace-series-drawer-panel');
        await t.pump(const Duration(milliseconds: 90));
        expect(t.getTopLeft(panel).dx, inExclusiveRange(1020, 1440));
        await t.sendKeyEvent(LogicalKeyboardKey.escape);
        await t.pump();
        expect(flight.hasActiveOverlay, isFalse);
        expect(_key('workspace-series-drawer-scrim'), findsOneWidget);
        await t.pump(const Duration(milliseconds: 55));
        open(
          WorkspaceSeriesCardModel(
            canonicalId: 'next',
            title: 'Next',
            episodeCount: 1,
            action: _done,
          ),
        );
        await t.pumpAndSettle();
        expect(t.getTopLeft(panel).dx, 1020);
        expect(find.text('Next'), findsOneWidget);
        flight.captureSource(
          workKey: 'next',
          sourceContext: t.element(find.text('Next')),
        );
        await t.pump();
        expect(flight.hasActiveOverlay, isTrue);
        open(
          WorkspaceSeriesCardModel(
            canonicalId: 'last',
            title: 'Last',
            episodeCount: 1,
            action: _done,
          ),
        );
        await t.pump();
        expect(flight.hasActiveOverlay, isFalse);
        expect(find.text('Last'), findsOneWidget);
        await t.tap(_key('workspace-drawer-close'));
        await t.pumpAndSettle();
        expect(panel, findsNothing);
        expect(t.binding.transientCallbackCount, 0);
      },
    );
  }

  testWidgets('36px library menus and source actions retain callbacks', (
    t,
  ) async {
    await _desktop(t);
    WorkspaceLibrarySort? sort;
    await t.pumpWidget(_host(_library((_) {}, onSort: (s) => sort = s)));
    await t.pumpAndSettle();
    expect(t.getSize(find.byType(TextField)).height, 36);
    for (final label in [
      WorkspaceLibrarySort.title.label,
      WorkspaceLibraryFilter.all.label,
    ]) {
      final button = find.ancestor(
        of: find.text(label),
        matching: find.byType(OutlinedButton),
      );
      expect(t.getSize(button).height, 36);
      final style = t.widget<OutlinedButton>(button).style!;
      final shape = style.shape!.resolve({})! as RoundedRectangleBorder;
      expect(shape.borderRadius, VelaVisualTokensFlutterX.controlRadius);
    }
    await t.tap(find.text(WorkspaceLibrarySort.title.label));
    await t.pumpAndSettle();
    expect(find.byType(VelaAnchoredSpringPopover), findsOneWidget);
    expect(
      VelaAppearanceScope.of(t.element(find.byType(VelaAnchoredSpringPopover)))
          .isLight,
      isTrue,
    );
    await t.tap(find.text(WorkspaceLibrarySort.recentlyAdded.label));
    await t.pumpAndSettle();
    expect(sort, WorkspaceLibrarySort.recentlyAdded);
    var scans = 0;
    await t.pumpWidget(
      _host(
        WorkspaceSourcesView(
          endpoints: const [],
          selectedEndpointId: null,
          onSelectEndpoint: (_) {},
          onSaveEndpoint: (_) {},
          onScanAll: () => scans++,
        ),
      ),
    );
    await t.pumpAndSettle();
    final scan = _key('workspace-sources-scan-all');
    final add = _key('workspace-sources-add-primary-cta');
    expect(t.getSize(scan).height, 36);
    expect(t.getSize(add).height, 36);
    await t.tap(scan);
    expect(scans, 1);
    await t.tap(add);
    await t.pumpAndSettle();
    expect(_key('workspace-sources-form-pane'), findsOneWidget);
  });

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('add source keeps the unique primary action pair $theme', (t) async {
      await _desktop(t);
      final tokens = _tokens(theme);
      var saves = 0;
      var scans = 0;
      await t.pumpWidget(_host(
        WorkspaceSourcesView(
          endpoints: const [],
          selectedEndpointId: null,
          onSelectEndpoint: (_) {},
          onSaveEndpoint: (_) => saves++,
          onScanAll: () => scans++,
        ),
        theme: theme,
      ));
      await t.pumpAndSettle();
      final add = _key('workspace-sources-add-primary-cta');
      expect(find.byWidgetPredicate((w) => w is FilledButton), findsOneWidget);
      expect(t.widget(_key('workspace-sources-scan-all')), isA<OutlinedButton>());
      expect(t.getSize(add).height, 36);
      final style = t.widget<FilledButton>(add).style!;
      for (final state in <Set<WidgetState>>[
        {}, {WidgetState.hovered}, {WidgetState.pressed}, {WidgetState.focused},
      ]) {
        expect(style.backgroundColor!.resolve(state), tokens.actionAccentColor);
        expect(style.foregroundColor!.resolve(state), tokens.onActionAccentColor);
      }
      await t.tap(add);
      await t.pumpAndSettle();
      final form = _key('workspace-sources-form-pane');
      expect(form, findsOneWidget);
      await t.tap(find.descendant(of: form, matching: find.text('取消')));
      await t.pumpAndSettle();
      expect(form, findsNothing);
      expect(saves, 0);
      expect(scans, 0);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('light workspace choice chips stay opaque with AA contrast under dark root ThemeData', (t) async {
    for (final accent in VelaAccentPalette.values) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(
          surfaceTheme: VelaSurfaceTheme.chromaticLight,
          accent: accent,
        ),
      );
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: WorkDetailView(
                      model: _model(1).withSeasons([
                        ..._model(1).seasons,
                        WorkSeasonViewData(seasonKey: 's2', label: 'Season 2', chapters: []),
                      ]),
                      onBack: () {},
                      onSourceModeChanged: (_) {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final modes = _key('work-detail-mode-group');
      final group = t.widget<Container>(modes).decoration! as BoxDecoration;
      final pill = t.widget<WorkspacePill>(find.descendant(of: modes, matching: find.byType(WorkspacePill)));
      expect(pill.count, 3);
      for (final mode in WorkSourceMode.values) {
        final fg = t.widget<Text>(find.descendant(of: modes, matching: find.text(mode.label))).style!.color!;
        final bg = (mode.index == pill.index ? pill.decoration as BoxDecoration : group).color!;
        expect(bg.a, 1.0);
        expect(wcagContrastRatio(fg.toARGB32(), bg.toARGB32()), greaterThanOrEqualTo(4.5));
      }
      final chips = t.widgetList<ChoiceChip>(find.byType(ChoiceChip)).toList();
      expect(chips, isNotEmpty);
      for (final chip in chips) {
        expect(chip.showCheckmark, isFalse);
        final bg = chip.selected ? chip.selectedColor! : chip.backgroundColor!;
        expect(bg.a, 1.0);
        final fg = chip.labelStyle!.color!;
        expect(wcagContrastRatio(fg.toARGB32(), bg.toARGB32()), greaterThanOrEqualTo(4.5));
      }
    }
  });

  testWidgets('light work detail de-dyes empty cover, flattens info tags, and moves watch stats right', (t) async {
    await _desktop(t);
    final tokens = _tokens(_light);
    final model = WorkDetailViewModel(
      workId: 'bangumi:99',
      title: 'Work 99',
      subjectDetail: BangumiSubjectDetail(
        subjectId: 99,
        summary: 'A synopsis that should stay constrained for comfortable wide-screen reading.',
        tags: const [BangumiSubjectTag(name: '科幻', count: 120), BangumiSubjectTag(name: '原创', count: 90)],
        collection: const BangumiSubjectCollectionStats(collect: 12000, doing: 340, wish: 560),
      ),
      seasons: _model(99).seasons,
    );
    await t.pumpWidget(_host(WorkDetailView(model: model, onBack: () {}, onPlayChapter: (_) {})));
    await t.pumpAndSettle();
    // Missing cover renders nothing in light mode (no ShaderMask wash).
    expect(
      find.descendant(of: find.byType(AtmosphericBackdrop), matching: find.byType(ShaderMask)),
      findsNothing,
    );
    // Watch stats live cleanly inside the right column.
    final rightCol = _key('work-detail-hero-right-column');
    expect(find.descendant(of: rightCol, matching: _key('work-detail-watch-stats')), findsOneWidget);
    expect(find.descendant(of: rightCol, matching: find.text('看过')), findsOneWidget);
    // Info tags are flat quiet pills with zero drop shadow.
    final tagBoxes = t.widgetList<Container>(
      find.descendant(of: _key('work-detail-top-tags'), matching: find.byType(Container)),
    );
    expect(tagBoxes, hasLength(2));
    for (final box in tagBoxes) {
      final dec = box.decoration! as BoxDecoration;
      expect(dec.color, tokens.insetSurfaceColor);
      expect(dec.boxShadow, isNull);
    }
    // Primary CTA uses accessible action accent ramp.
    final cta = t.widget<FilledButton>(_key('work-detail-continue'));
    expect(cta.style?.backgroundColor?.resolve({}), tokens.actionAccentColor);
    expect(cta.style?.foregroundColor?.resolve({}), tokens.onActionAccentColor);
  });

  testWidgets('AtmosphericBackdrop gates blur and cover callback behind active flight', (t) async {
    await _desktop(t);
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final poster = File('fixture-flight-backdrop.png');
    final recorder = PictureRecorder();
    Canvas(recorder).drawColor(const Color(0xff445566), BlendMode.src);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(160, 240);
    picture.dispose();
    addTearDown(image.dispose);
    final provider = ResizeImage(FileImage(poster), width: 160);
    final key = await provider.obtainKey(ImageConfiguration.empty);
    imageCache.putIfAbsent(
      key,
      () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image.clone()))),
    );
    addTearDown(() => imageCache.evict(key));

    var readyCalls = 0;
    await t.pumpWidget(_host(const Text('source'), theme: VelaSurfaceTheme.chromaticDark));
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Builder(
            builder: (context) => Stack(
              children: [
                const Text('origin'),
                SizedBox(
                  width: 1440,
                  height: 540,
                  child: AtmosphericBackdrop(
                    file: poster,
                    url: null,
                    gradientPlaceholder: null,
                    onCoverReady: (_) => readyCalls++,
                  ),
                ),
              ],
            ),
          ),
        ),
        theme: VelaSurfaceTheme.chromaticDark,
      ),
    );
    await t.pump();
    // Direct mount without active flight renders immediately at full opacity.
    expect(find.byType(ImageFiltered), findsOneWidget);
    expect(find.byType(ShaderMask), findsOneWidget);
    final initialFade = find.descendant(
      of: find.byType(AtmosphericBackdrop),
      matching: find.byType(FadeTransition),
    );
    expect(t.widget<FadeTransition>(initialFade).opacity.value, 1.0);
    expect(readyCalls, 1);
    expect(t.binding.transientCallbackCount, 0);

    // Mount a fresh backdrop while a flight is actively transitioning.
    readyCalls = 0;
    final origin = t.element(find.text('origin'));
    flight.captureSource(workKey: 'w1', sourceContext: origin);
    expect(flight.isTransitioning, isTrue);
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: SizedBox(
            key: const ValueKey('second-backdrop'),
            width: 1440,
            height: 540,
            child: AtmosphericBackdrop(
              key: const ValueKey('gated-backdrop'),
              file: poster,
              url: null,
              gradientPlaceholder: null,
              onCoverReady: (_) => readyCalls++,
            ),
          ),
        ),
        theme: VelaSurfaceTheme.chromaticDark,
      ),
    );
    await t.pump();
    expect(find.byType(ImageFiltered), findsNothing);
    expect(find.byType(ShaderMask), findsNothing);
    expect(readyCalls, 0);

    // Settle the flight and confirm 180ms fade-in + outer RepaintBoundary + post-flight callback.
    flight.cancelActiveFlight();
    await t.pump();
    expect(find.byType(ShaderMask), findsOneWidget);
    expect(find.byType(ImageFiltered), findsOneWidget);
    expect(find.descendant(of: find.byType(ShaderMask), matching: find.byType(Opacity)), findsNothing);
    expect(
      find.ancestor(of: find.byType(ShaderMask), matching: find.byType(RepaintBoundary)),
      findsWidgets,
    );
    final fade = find.descendant(of: _key('gated-backdrop'), matching: find.byType(FadeTransition));
    await t.pump(const Duration(milliseconds: 80));
    expect(t.widget<FadeTransition>(fade).opacity.value, inExclusiveRange(0.0, 1.0));
    expect(readyCalls, 1);
    await t.pump(const Duration(milliseconds: 100));
    expect(t.widget<FadeTransition>(fade).opacity.value, 1.0);
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('detail keeps actions and tabs anchored as provisional episodes resolve', (t) async {
    await _desktop(t);
    final base = _model(1);
    Future<void> render({bool loading = false, bool preview = false}) async {
      final model = WorkDetailViewModel(
        workId: base.workId,
        title: base.title,
        isLoading: loading,
        failureMessage: preview ? 'Temporary directory' : null,
        subjectDetail: loading ? null : BangumiSubjectDetail(
          subjectId: 1, eps: 12, date: '2026-05-01', summary: 'Synopsis. ' * 70,
          rating: base.subjectDetail!.rating,
          tags: [
            const BangumiSubjectTag(name: '2026', count: 50),
            for (final tag in ['A', 'B', 'C', 'D', 'E', 'a'])
              BangumiSubjectTag(name: tag, count: 10),
          ],
        ),
        seasons: [
          if (preview)
            WorkSeasonViewData(seasonKey: 's', label: 'Season', chapters: [
              WorkChapterViewData(chapterKey: 'provisional:1', title: 'Episode'),
            ])
          else if (!loading)
            ...base.seasons,
        ],
      );
      await t.pumpWidget(_host(WorkDetailView(model: model, onRetryLoading: () {})));
      await t.pumpAndSettle();
    }
    double top(String key) => t.getTopLeft(_key('work-detail-$key')).dy;
    await render(loading: true);
    final play = top('continue'), tab = top('tab-episodes');
    await render(preview: true);
    expect(find.text('Temporary directory'), findsOneWidget);
    expect(top('continue'), closeTo(play, 1));
    expect(top('tab-episodes'), closeTo(tab, 1));
    await render();
    expect(find.text('Temporary directory'), findsNothing);
    expect(top('continue'), closeTo(play, 1));
    expect(top('tab-episodes'), closeTo(tab, 1));
    expect(find.text('+1'), findsOneWidget);
    expect(find.text('E'), findsNothing);
    await t.tap(_key('work-detail-tags-toggle'));
    await t.pumpAndSettle();
    expect(find.text('E'), findsOneWidget);
    expect(find.text('a'), findsNothing);
    expect(find.text('2026'), findsNothing);
    await t.tap(_key('work-detail-tags-toggle'));
    await t.pumpAndSettle();
    expect(find.text('E'), findsNothing);
    expect(top('continue'), closeTo(play, 1));
  });

  testWidgets('loading hero right column holds static skeleton height without tickers', (t) async {
    await _desktop(t);
    final loadingModel = WorkDetailViewModel(
      workId: 'bangumi:77',
      title: 'Loading Work',
      isLoading: true,
    );
    await t.pumpWidget(_host(WorkDetailView(model: loadingModel)));
    await t.pump();
    final rightCol = _key('work-detail-hero-right-column');
    expect(_key('work-detail-hero-skeleton'), findsOneWidget);
    expect(find.descendant(of: rightCol, matching: find.byType(VelaSkeletonShimmer)), findsNothing);
    expect(find.descendant(of: rightCol, matching: find.byType(CircularProgressIndicator)), findsNothing);
    final loadingHeight = t.getSize(rightCol).height;
    expect(loadingHeight, greaterThanOrEqualTo(220));

    final resolvedModel = WorkDetailViewModel(
      workId: 'bangumi:77',
      title: 'Loading Work',
      subjectDetail: BangumiSubjectDetail(
        subjectId: 77,
        date: '2026-04-01',
        eps: 12,
        studio: 'Studio Vela',
        summary: 'Line one synopsis.\nLine two synopsis.\nLine three synopsis.',
        rating: const BangumiSubjectRating(score: 8.4, total: 1200, counts: {8: 500, 9: 400}),
        collection: const BangumiSubjectCollectionStats(collect: 900, doing: 300, wish: 200),
        tags: const [BangumiSubjectTag(name: '科幻', count: 50), BangumiSubjectTag(name: '原创', count: 40)],
      ),
    );
    await t.pumpWidget(_host(WorkDetailView(model: resolvedModel)));
    await t.pumpAndSettle();
    expect(_key('work-detail-hero-skeleton'), findsNothing);
    final resolvedHeight = t.getSize(_key('work-detail-hero-right-column')).height;
    expect((resolvedHeight - loadingHeight).abs(), lessThanOrEqualTo(90));
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('failed still keeps this episode thumbnail until a new batch retries successfully', (t) async {
    await _desktop(t);
    const url = 'https://image.tmdb.org/t/p/w500/retry.jpg';
    final cache = PaintingBinding.instance.imageCache;
    final local = File('local-fallback.jpg');
    final key = await ResizeImage(FileImage(local), width: 400).obtainKey(ImageConfiguration.empty);
    final thumb = await t.runAsync(() => createTestImage(width: 10, height: 9));
    cache.putIfAbsent(key, () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: thumb!))));
    addTearDown(() => cache.evict(key));
    final bytes = await t.runAsync(() async {
      final image = await createTestImage(width: 20, height: 9);
      final png = await image.toByteData(format: ImageByteFormat.png);
      image.dispose();
      return png!.buffer.asUint8List();
    });
    final root = Directory.systemTemp.createTempSync('detail-retry-');
    final prior = StreamCoverCache.instance;
    var attempts = 0;
    final art = StreamCoverCache.instance = StreamCoverCache(
      dataDir: VelaDataDir.resolve({'LOCALAPPDATA': root.path}),
      resolveHostForTesting: (_) async => [InternetAddress('8.8.8.8')],
      clientFactory: () async => MockClient((request) async {
        expect(request.url.toString(), url);
        if (++attempts == 1) return http.Response('', 429, headers: {'retry-after': '0'});
        return http.Response.bytes(bytes!, 200, headers: {'content-type': 'image/png'});
      }),
    );
    addTearDown(() async {
      StreamCoverCache.instance = prior;
      art.close();
      await root.delete(recursive: true);
    });
    WorkDetailViewModel model(int generation) => WorkDetailViewModel(
      generation: generation,
      workId: 'retry-still', title: 'Still',
      seasons: [
        WorkSeasonViewData(seasonKey: 's', label: 'Season', chapters: [
          WorkChapterViewData(chapterKey: 'ep', title: 'Episode', episodeNumber: 1, stillUrl: url, thumbnailFile: local),
        ]),
      ],
    );
    final image = find.descendant(of: _key('work-detail-chapter-still-ep'), matching: find.byType(RawImage));
    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 150 && !ready(); i++) {
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 5));
      }
      expect(ready(), isTrue);
    }
    await t.pumpWidget(_host(WorkDetailView(model: model(1))));
    await waitFor(() => attempts == 1);
    await t.pumpAndSettle();
    expect(t.widget<RawImage>(image).image?.width, 10);
    expect(attempts, 1);
    await t.pump(const Duration(seconds: 15));
    await t.pumpAndSettle();
    expect(attempts, 1);
    expect(t.widget<RawImage>(image).image?.width, 10);
    await t.pumpWidget(_host(WorkDetailView(model: model(2))));
    await waitFor(() => attempts == 2 && (t.widget<RawImage>(image).image?.width ?? 0) > 10);
    await t.pumpAndSettle();
    expect(t.widget<RawImage>(image).image?.width, greaterThanOrEqualTo(20));
    expect(attempts, 2);
  });

  testWidgets('chapters never copy the poster during or after flight', (t) async {
    await _desktop(t);
    t.view.devicePixelRatio = 2.0;
    addTearDown(t.view.resetDevicePixelRatio);
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    const coverUrl = 'https://lain.bgm.tv/pic/cover/l/aa/bb/55.jpg';
    final model = WorkDetailViewModel(
      workId: 'bangumi:55',
      title: 'Fallback Grid',
      posterUrl: coverUrl,
      seasons: [
        WorkSeasonViewData(
          seasonKey: 's',
          label: 'Season',
          chapters: [
            for (var i = 1; i <= 4; i++)
              WorkChapterViewData(chapterKey: 'ep$i', episodeNumber: i, title: 'EP $i'),
          ],
        ),
      ],
    );
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: const Text('src'),
        ),
      ),
    );
    // Start a flight while origin is still mounted, then swap to WorkDetailView.
    flight.captureSource(workKey: 'bangumi:55', sourceContext: t.element(find.text('src')));
    expect(flight.isTransitioning, isTrue);
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: WorkDetailView(key: const ValueKey('detail-flying'), model: model),
        ),
      ),
    );
    await t.pump();
    for (var i = 1; i <= 4; i++) {
      final card = _key('work-detail-chapter-ep$i');
      expect(find.descendant(of: card, matching: find.byType(VelaSkeletonShimmer)), findsNothing);
      expect(find.descendant(of: card, matching: find.byType(StreamCoverImage)), findsNothing);
    }
    flight.cancelActiveFlight();
    await t.pump();
    await t.pump();
    for (var i = 1; i <= 4; i++) {
      final card = _key('work-detail-chapter-ep$i');
      expect(card, findsOneWidget);
      expect(find.descendant(of: card, matching: find.byType(StreamCoverImage)), findsNothing);
      expect(find.descendant(of: card, matching: find.byType(RawImage)), findsNothing);
      expect(find.descendant(of: card, matching: find.byType(VelaSkeletonShimmer)), findsNothing);
    }
  });

  testWidgets('1280x720 work detail exposes episode 1 cleanly above fold and keeps invariants', (t) async {
    t.view.devicePixelRatio = 1.0;
    t.view.physicalSize = const Size(1280, 720);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);

    WorkDetailViewModel detailModel({
      required String summary,
      BangumiSubjectRating? rating,
      BangumiSubjectCollectionStats? collection,
      List<BangumiSubjectTag> tags = const [],
    }) => WorkDetailViewModel(
      workId: 'bangumi:104',
      title: 'First Screen Episode Test',
      originalTitle: 'Original Title',
      subjectDetail: BangumiSubjectDetail(
        subjectId: 104,
        date: '2026-04-01',
        eps: 12,
        studio: 'Studio Vela',
        summary: summary,
        rating: rating,
        collection: collection ?? const BangumiSubjectCollectionStats(),
        tags: tags,
      ),
      seasons: [
        for (var s = 1; s <= 2; s++)
          WorkSeasonViewData(
            seasonKey: 's$s',
            label: '第 $s 季',
            chapters: [
              for (var i = 1; i <= 6; i++)
                WorkChapterViewData(
                  chapterKey: 'ep$i',
                  episodeNumber: i,
                  title: 'Episode Title $i',
                  sources: const [
                    WorkPlaySourceViewData(sourceId: 'local', displayName: 'Local', isLocal: true),
                  ],
                ),
            ],
          ),
      ],
    );

    Widget wrapDetail(WorkDetailViewModel model) => _host(
      WorkDetailView(
        model: model,
        leftSafeInset: WorkspaceSidebar.barWidth,
        enabledOnlineSourceCount: 3,
        onBack: () {},
        onPlayChapter: (_) {},
        onFavoriteChanged: (_) {},
        onOpenSourceProbeSheet: () {},
        onSourceModeChanged: (_) {},
      ),
    );

    // 1. Short synopsis + multi-season at 1280x720
    await t.pumpWidget(wrapDetail(detailModel(summary: 'A concise two-line synopsis for first-screen clarity.')));
    await t.pumpAndSettle();

    expect(t.takeException(), isNull);
    expect(t.getTopLeft(find.byType(VelaPosterFlightTarget)).dx, WorkspaceSidebar.barWidth + 28);
    expect(t.getSize(find.byType(VelaPosterFlightTarget)).width, 168.0);
    expect(t.getSize(find.byType(AtmosphericBackdrop)).height, 540.0);

    final rightCol = _key('work-detail-hero-right-column');
    final actions = _key('work-detail-hero-actions');
    expect(find.descendant(of: rightCol, matching: actions), findsOneWidget);
    for (final k in [
      'work-detail-continue',
      'work-detail-favorite',
      'work-detail-open-source-probe',
      'work-detail-hero-overflow',
    ]) {
      expect(find.descendant(of: actions, matching: _key(k)), findsOneWidget);
    }

    final ep1 = _key('work-detail-chapter-ep1');
    final ep1Rect = t.getRect(ep1);
    expect(ep1Rect.top, lessThan(540));
    expect(ep1Rect.bottom, lessThanOrEqualTo(720));
    expect(ep1.hitTestable(), findsOneWidget);
    final ep1Num = find.descendant(of: ep1, matching: find.text('01'));
    expect(ep1Num, findsOneWidget);
    expect(t.getRect(ep1Num).bottom, lessThan(720));

    // 2. With rating histogram + stats + tags + multi-season at 1280x720
    await t.pumpWidget(
      wrapDetail(
        detailModel(
          summary: 'Line one synopsis.\nLine two synopsis.\nLine three synopsis.',
          rating: const BangumiSubjectRating(score: 8.7, total: 2400, counts: {8: 900, 9: 1100}),
          collection: const BangumiSubjectCollectionStats(collect: 1200, doing: 340, wish: 560),
          tags: const [BangumiSubjectTag(name: '科幻', count: 50), BangumiSubjectTag(name: '原创', count: 40)],
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final ratedEp1Rect = t.getRect(_key('work-detail-chapter-ep1'));
    expect(ratedEp1Rect.bottom, lessThanOrEqualTo(720));
    expect(_key('work-detail-chapter-ep1').hitTestable(), findsOneWidget);

    // 3. Long synopsis collapsed & expanded at 1280x720
    await t.pumpWidget(
      wrapDetail(
        detailModel(summary: List.filled(8, 'Long synopsis sentence providing plenty of vertical height.').join(' ')),
      ),
    );
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    final toggle = _key('work-detail-synopsis-toggle');
    double toggleY() => t.getTopLeft(toggle).dy;
    final collapsed = toggleY();
    await t.tap(toggle);
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
    final midway = toggleY();
    await t.pumpAndSettle();
    final expanded = toggleY();
    expect(midway, inExclusiveRange(collapsed, expanded));
    await t.tap(toggle);
    await t.pump();
    await t.pump(const Duration(milliseconds: 60));
    expect(toggleY(), inExclusiveRange(collapsed, expanded));
    await t.pumpAndSettle();
    expect(toggleY(), closeTo(collapsed, 0.1));
    expect(t.takeException(), isNull);

    // 4. Full HD 1920x1080 uses larger 204px poster cleanly
    t.view.physicalSize = const Size(1920, 1080);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(t.getSize(find.byType(VelaPosterFlightTarget)).width, 204.0);
    expect(t.getSize(find.byType(AtmosphericBackdrop)).height, 540.0);

    // 5. Narrow layout (< 720px) keeps actions under poster in left column
    t.view.physicalSize = const Size(600, 900);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    expect(_key('work-detail-hero-actions'), findsNothing);
    expect(_key('work-detail-continue'), findsOneWidget);
    expect(_key('work-detail-favorite'), findsOneWidget);
  });

  testWidgets('AtmosphericBackdrop reuses canonical foreground cache key and blurs at sigma 16', (t) async {
    await _desktop(t);
    for (final dpr in <double>[1.0, 2.0]) {
      final expectedWidth = canonicalPosterCacheWidth(dpr);
      expect(expectedWidth, dpr > 1.5 ? 640 : 480);
      final poster = File('fixture-backdrop-dpr-$dpr.png');
      final recorder = PictureRecorder();
      Canvas(recorder).drawColor(const Color(0xff334455), BlendMode.src);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(expectedWidth, (expectedWidth * 1.5).round());
      picture.dispose();
      addTearDown(image.dispose);
      final canonicalProvider = ResizeImage.resizeIfNeeded(
        expectedWidth,
        null,
        FileImage(poster),
      );
      final key = await canonicalProvider.obtainKey(ImageConfiguration.empty);
      imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image.clone()))),
      );
      addTearDown(() => imageCache.evict(key));

      t.view.devicePixelRatio = dpr;
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(
        _host(
          SizedBox(
            width: 1440,
            height: 540,
            child: AtmosphericBackdrop(
              file: poster,
              url: null,
              gradientPlaceholder: null,
              onCoverReady: (_) {},
            ),
          ),
          theme: VelaSurfaceTheme.chromaticDark,
        ),
      );
      await t.pump();
      final blur = t.widget<ImageFiltered>(
        find.descendant(
          of: find.byType(AtmosphericBackdrop),
          matching: find.byType(ImageFiltered),
        ),
      );
      expect(
        blur.imageFilter,
        ImageFilter.blur(sigmaX: 16, sigmaY: 16, tileMode: TileMode.clamp),
      );
      final backdropImage = blur.child! as Image;
      expect(backdropImage.image, canonicalProvider);
      expect(backdropImage.fit, BoxFit.cover);
      expect(backdropImage.alignment, const Alignment(0, -0.25));
      final raw = t.widget<RawImage>(
        find.descendant(
          of: find.byType(AtmosphericBackdrop),
          matching: find.byType(RawImage),
        ),
      );
      expect(raw.image?.width, expectedWidth);
    }
  });
}
