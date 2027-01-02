import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart' show SpringSimulation;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaDataDir;
import 'package:vela_desktop/src/media/bangumi/index.dart' show StreamCoverCache;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/shell/workspace_shell_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/offline_metadata_notice.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/discovery_pill_bar.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

import '../../m2_shell_integration_w6_test.dart' show emptyShellFixture;

const _light = AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticLight);
final _tokens = VelaVisualTokens.fromPreferences(_light);
Widget _host(Widget child, [AppearancePreferences prefs = _light]) => MaterialApp(
  theme: velaDesktopTheme(AppFontConfig.defaults, prefs.accent),
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(prefs),
    child: Scaffold(backgroundColor: VelaVisualTokens.fromPreferences(prefs).canvasColor, body: child),
  ),
);

Finder _key(String name) => find.byKey(ValueKey(name));
Finder get _add => _key('stream-discovery-manage-sources');
Finder get _shimmer => find.byWidgetPredicate((w) => w is VelaSkeletonShimmer && w.active);

void _expectRim(WidgetTester tester, Finder root, BorderRadius radius) {
  final frames = tester.widgetList<Container>(
    find.descendant(of: root, matching: find.byType(Container)),
  );
  final decoration = frames
      .map((w) => w.foregroundDecoration)
      .whereType<BoxDecoration>()
      .singleWhere((d) => d.borderRadius == radius && d.border != null);
  expect(decoration.border, _tokens.glassRimDecoration(radius).border);
  expect(decoration.border!.top.width, 1);
  expect(decoration.color?.a ?? 0, 0, reason: 'the foreground must not cover the image');
  expect(decoration.boxShadow ?? [], isEmpty);
}

Widget _discovery({
  VoidCallback? manage,
  ValueChanged<BangumiSubjectCandidate>? open,
  ValueChanged<BangumiSubjectCandidate>? favorite,
  StreamDiscoveryPageStatus status = StreamDiscoveryPageStatus.complete,
}) => StreamDiscoveryView(
  hasConfiguredSources: true,
  onOpenSubject: open ?? (_) {},
  onManageSources: manage ?? () {},
  onToggleFavorite: favorite,
  loadCurrentSeason: (_) async => StreamDiscoveryPageResult(
    status: status,
    items: List.generate(
      14,
      (i) => BangumiSubjectCandidate(id: i + 1, name: 'Anime ${i + 1}', nameCn: ''),
    ),
  ),
);

Future<void> _size(WidgetTester tester, Size size) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

Widget _home([List<WorkspaceSeriesCardModel> items = const []]) => WorkspaceHomeView(
  layoutMode: HomeLayoutMode.efficiencyGrid, continueItems: const [], libraryItems: items,
  onPlayContinue: (_) {}, onOpenContinueDrawer: (_) {}, onPlaySeries: (_) {}, onOpenSeriesDrawer: (_) {},
);

Widget _systemLight(Size size, Widget child) => MaterialApp(home: Scaffold(body: MediaQuery(
  data: MediaQueryData(size: size, platformBrightness: Brightness.light), child: child,
)));

void main() {
  testWidgets('discovery mounts nearby rows only and restores the first poster after a long drag', (tester) async {
    await _size(tester, const Size(1280, 800));
    final requests = <String>{};
    StreamCoverImage.resolveForTesting = (url, _) async {
      requests.add(url);
      return null;
    };
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    await tester.pumpWidget(_host(StreamDiscoveryView(
      hasConfiguredSources: true,
      onOpenSubject: (_) {},
      onManageSources: () {},
      pageSize: 120,
      loadCurrentSeason: (_) async => StreamDiscoveryPageResult(
        status: StreamDiscoveryPageStatus.complete,
        items: List.generate(120, (i) => BangumiSubjectCandidate(
          id: i + 1, name: 'Season ${i + 1}', nameCn: '', coverUrl: 'https://example.org/${i + 1}.jpg',
        )),
      ),
    )));
    await tester.pumpAndSettle();
    final first = _key('stream-discovery-subject-currentSeason-1');
    final last = _key('stream-discovery-subject-currentSeason-120');
    final start = tester.getTopLeft(first);
    final position = Scrollable.of(tester.element(first)).position;
    expect(requests.length, inInclusiveRange(5, 25));
    expect(last, findsNothing);
    final extent = position.maxScrollExtent;
    for (final fraction in [.5, 1.0, .75, .0]) {
      position.jumpTo(fraction * extent);
      await tester.pumpAndSettle();
      expect(find.byType(StreamCoverImage).evaluate().length, inInclusiveRange(1, 25));
      expect(position.pixels, closeTo(fraction * extent, 1));
      if (fraction == 1) {
        expect(first, findsNothing);
        expect(last.hitTestable(), findsOneWidget);
      }
    }
    expect(tester.getTopLeft(first), start);
    expect(requests.length, lessThan(100));
    requests.clear();
    final drag = position.drag(DragStartDetails(globalPosition: Offset.zero), () {});
    for (var i = 0; i < 4; i++) {
      final delta = Offset(0, -extent / 4);
      drag.update(DragUpdateDetails(
        globalPosition: Offset.zero, delta: delta, primaryDelta: delta.dy,
      ));
      await tester.pump(const Duration(milliseconds: 12));
    }
    expect(requests, isEmpty, reason: 'skip covers swept past during a fast drag');
    drag.end(DragEndDetails(primaryVelocity: 0));
    await tester.pumpAndSettle();
    expect(requests, contains('https://example.org/120.jpg'));
    expect(requests.length, lessThanOrEqualTo(25));
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cover resolver errors and stalls release shimmer and use the supplied fallback', (tester) async {
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    var failures = 0;
    final stalled = Completer<File?>();
    StreamCoverImage.resolveForTesting = (url, _) {
      if (url.endsWith('sync')) throw StateError('sync');
      if (url.endsWith('future')) return Future.error(StateError('async'));
      return stalled.future;
    };
    for (final mode in ['sync', 'future', 'stall']) {
      await tester.pumpWidget(_host(StreamCoverImage(
        url: 'https://example.org/$mode',
        placeholder: const Text('fallback'),
        onFailure: () => failures++,
      )));
      await tester.pump();
      if (mode == 'stall') {
        expect(_shimmer, findsOneWidget);
        await tester.pump(StreamCoverCache.instance.timeout);
      }
      await tester.pumpAndSettle();
      expect(find.text('fallback'), findsOneWidget);
      expect(find.byIcon(Icons.image_outlined), findsNothing);
      expect(_shimmer, findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    }
    expect(failures, 2);
    stalled.complete(null);
    await tester.pump();
    expect(failures, 3);
  });

  for (final mode in ['url', 'work', 'stalled decode']) {
    testWidgets('cover backfill handles failed and slow tiles by $mode', (tester) async {
      final sameUrl = mode == 'url';
      final previous = StreamCoverCache.instance;
      StreamCoverCache.instance = StreamCoverCache();
      addTearDown(() {
        StreamCoverCache.instance = previous;
        StreamCoverImage.resolveForTesting = null;
      });
      final file = File('backfill-$sameUrl.png');
      final provider = FileImage(file);
      final pending = Completer<ImageInfo>();
      final cache = PaintingBinding.instance.imageCache;
      cache.putIfAbsent(provider, () => OneFrameImageStreamCompleter(pending.future));
      addTearDown(() => cache.evict(provider));
      final slow = Completer<File?>();
      if (mode == 'stalled decode') {
        final stalled = File('stalled.png');
        final image = FileImage(stalled);
        cache.putIfAbsent(image, () => OneFrameImageStreamCompleter(Completer<ImageInfo>().future));
        addTearDown(() => cache.evict(image));
        slow.complete(stalled);
      }
      var attempts = 0;
      var failures = 0;
      var slowResolved = 0;
      StreamCoverImage.resolveForTesting = (_, _) => switch (++attempts) {
        1 => Future.value(null),
        2 => slow.future,
        _ => Future.value(file),
      };
      Widget tile(String name) => SizedBox(
        width: 100, height: 150,
        child: StreamCoverImage(
          url: sameUrl ? ' https://example.org/art ' : 'https://example.org/$name',
          workKey: sameUrl ? null : 'bangumi:42',
          cacheWidth: null,
          placeholder: Text(name),
          onResolved: (result) {
            if (name == 'slow' && result == file) slowResolved++;
          },
          onFailure: () => failures++,
        ),
      );
      await tester.pumpWidget(_host(Row(children: [tile('failed'), tile('slow')])));
      await tester.pump();
      expect(failures, 1);
      expect(find.text('failed'), findsOneWidget);
      await tester.pumpWidget(_host(Row(children: [tile('failed'), tile('slow'), tile('detail')])));
      await tester.pump();
      expect(find.byType(Image), findsNWidgets(sameUrl ? 3 : slow.isCompleted ? 2 : 1));
      await tester.pump(StreamCoverCache.instance.timeout);
      await tester.pump();
      expect(find.text('detail'), findsOneWidget);
      expect(tester.binding.transientCallbackCount, 0);
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(_tokens.accentColor, ui.BlendMode.src);
      final picture = recorder.endRecording();
      pending.complete(ImageInfo(image: picture.toImageSync(2, 3)));
      picture.dispose();
      await tester.pump(); // Deliver the image stream.
      await tester.pump(); // Decode frame publishes the work key after painting.
      await tester.pump(); // Paint the subscribed tiles.
      expect(find.byType(Image), findsNWidgets(3));
      if (!slow.isCompleted) slow.completeError(StateError('late'));
      await tester.pumpAndSettle();
      expect(slowResolved, 1);
      expect(failures, 1);
      expect(tester.widgetList<VelaImageFadeIn>(find.byType(VelaImageFadeIn)).where((w) => w.ready), hasLength(3));
      expect(tester.binding.transientCallbackCount, 0);
    });
  }

  testWidgets('home omits metadata notice while standalone notice stays readable offline, recovering and missing', (tester) async {
    final pending = Completer<MetadataPatch?>();
    final session = OfflineSession(
      key: 'w', chain: MetadataChain({MetadataSourceTier.bangumiPrimary: (_, _) => pending.future}),
      snapshot: () => (progress: Duration.zero, manualTitle: null, cached: null),
      commit: (_) {}, queue: () => const PlaybackQueue.empty(), calendar: () => [],
      searchSource: (_) => [], searchIndex: (_) => [], open: (_) {}, startDanmaku: (_) {},
    );
    Future<void> verify(String label) async {
      await tester.pumpWidget(_host(OfflineMetadataScope(
        workId: 'w', session: session, onOpenItem: (_) {},
        child: _home(),
      )));
      expect(find.byType(OfflineMetadataNotice), findsNothing);
      await tester.pumpWidget(_host(OfflineMetadataScope(
        workId: 'w', session: session, onOpenItem: (_) {},
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _tokens.elevatedSurfaceColor.withValues(alpha: .94),
          ),
          child: const OfflineMetadataNotice(workId: 'w'),
        ),
      )));
      final fill = _tokens.elevatedSurfaceColor.withValues(alpha: .94);
      final fg = tester.widget<Text>(find.textContaining(label)).style!.color!;
      for (final base in [_tokens.canvasColor, Colors.black, Colors.white]) {
        final bg = Color.alphaBlend(fill, base);
        expect(wcagContrastRatio(fg.toARGB32(), bg.toARGB32()), greaterThanOrEqualTo(4.5), reason: label);
      }
    }
    await verify('暂无作品资料缓存');
    session.lostNetwork();
    await verify('Bangumi 离线');
    final recovery = session.recover();
    await verify('正在刷新资料');
    pending.complete(null);
    await recovery;
  });

  testWidgets('search and library actions are legible and operable in every light accent', (tester) async {
    await _size(tester, const Size(1280, 800));
    for (final accent in VelaAccentPalette.values) {
      final prefs = _light.copyWith(accent: accent);
      final tokens = VelaVisualTokens.fromPreferences(prefs);
      final calls = <String>[];
      Future<void> tap(String label) async {
        final text = find.text(label);
        final fg = DefaultTextStyle.of(tester.element(text)).style.color!;
        expect(wcagContrastRatio(fg.toARGB32(), tokens.canvasArgb), greaterThanOrEqualTo(4.5), reason: '$label $accent');
        final button = find.ancestor(of: text, matching: find.bySubtype<ButtonStyleButton>());
        final style = tester.widget<ButtonStyleButton>(button).style!;
        expect(style.foregroundColor!.resolve({WidgetState.disabled}), tokens.textDisabledColor);
        final hover = style.overlayColor!.resolve({WidgetState.hovered})!;
        expect(hover.a, greaterThan(0));
        final bg = Color.alphaBlend(hover, tokens.canvasColor);
        expect(wcagContrastRatio(fg.toARGB32(), bg.toARGB32()), greaterThanOrEqualTo(4.5));
        await tester.tap(text);
        await tester.pumpAndSettle();
      }
      await tester.pumpWidget(_host(StreamDiscoveryView(
        initialSection: StreamDiscoverySection.search, onFallbackSearch: calls.add,
        onOpenSubject: (_) {}, onManageSources: () {},
      ), prefs));
      await tester.pumpAndSettle();
      await tester.enterText(_key('stream-discovery-search-field'), ' test ');
      await tap('仅搜本地');
      expect(find.text('本地番剧库暂不可用'), findsOneWidget);
      expect(calls, isEmpty);
      await tap('直搜播放来源和本地番剧库');
      expect(calls, ['test']);
      await tester.pumpWidget(_host(WorkspaceLibraryView(
        items: WorkspaceLibraryItems([], markVisible: (_) {}, reset: () async => calls.add('reset'),
          dismiss: () {}, showWarning: true, filter: WorkspaceLibraryFilter.all, onFilter: (_) {}),
        hasNetworkSources: false, activeFilter: WorkspaceSourceFilter.all, onFilterChanged: (_) {},
        sort: WorkspaceLibrarySort.title, onSortChanged: (_) {}, viewMode: WorkspaceLibraryViewMode.grid,
        onViewModeChanged: (_) {}, onPlaySeries: (_) {}, onOpenDrawer: (_) {}, onImportTap: () => calls.add('import'),
      ), prefs));
      await tester.pumpAndSettle();
      await tap('导入媒体或扫描片源');
      await tap('重置自动匹配');
      await tap('重新匹配');
      expect(calls, ['test', 'import', 'reset']);
    }
  });

  testWidgets('landing applies the 42px inset once in both layouts and releases hero tint', (
    tester,
  ) async {
    await _size(tester, const Size(1280, 800));
    final dir = Directory.systemTemp.createTempSync('vela-chromatic-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final fixture = emptyShellFixture(dir);
    addTearDown(fixture.controller.dispose);
    await fixture.seed();
    final store = AppearanceStore(directory: dir);
    addTearDown(store.dispose);
    final ws = WorkspaceShellCoordinator(
      controller: fixture.controller,
      appearanceStore: store,
      allowFrameExtraction: false,
      allowRemoteCoverFetch: false,
    );
    addTearDown(ws.dispose);
    await ws.refresh();
    final appearance = ValueNotifier(const AppearancePreferences(
      navLayout: WorkspaceNavLayout.topBar, followSystemBrightness: true,
    ));
    final thumbs = ValueNotifier(<String, File>{});
    final ambient = ChromaticAmbientController();
    addTearDown(ambient.dispose);
    addTearDown(appearance.dispose);
    addTearDown(thumbs.dispose);
    await tester.pumpWidget(_systemLight(const Size(1280, 800), ChromaticAmbientScope(
      controller: ambient,
      child: HomeLandingSlot(
        controller: fixture.controller, workspaceCoordinator: ws, appearance: appearance,
        thumbnails: thumbs, brandMarkKey: GlobalKey(), hideBrandMark: false, onOpenControlCenter: () {},
      ),
    )));
    await tester.pumpAndSettle();
    final hero = find.byType(WorkspaceCinemaHero);
    final mist = tester.widget<ChromaticMistBackground>(find.byType(ChromaticMistBackground));
    expect(mist.tokens.isLight, isTrue);
    expect(mist.mediaVisible, isFalse);
    expect(tester.getTopLeft(hero).dy, 42);
    expect(
      tester.widget<Text>(_key('workspace-hero-title')).style!.color,
      _tokens.textPrimaryColor,
    );
    final cta = tester.widget<FilledButton>(_key('workspace-hero-primary-cta'));
    expect(cta.style?.backgroundColor?.resolve({}), _tokens.actionAccentColor);
    expect(cta.style?.foregroundColor?.resolve({}), _tokens.onActionAccentColor);
    final first = ambient.coverSourceId;
    expect(first, isNotNull);
    ws.selectHeroIndex(1);
    await tester.pumpAndSettle();
    expect(ambient.coverSourceId, isNotNull);
    expect(ambient.coverSourceId, isNot(first));
    appearance.value = appearance.value.copyWith(navLayout: WorkspaceNavLayout.sidebar);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(hero).dy, 42);
    expect(tester.getTopLeft(hero).dx, WorkspaceSidebar.barWidth + 28);
    expect(tester.getRect(find.byType(HomeMatrixBackground)), const Rect.fromLTWH(0, 0, 1280, 800));
    expect(tester.getTopLeft(_key('workspace-sidebar-inset-stage')).dx, WorkspaceSidebar.barWidth);
    appearance.value = appearance.value.copyWith(homeLayoutMode: HomeLayoutMode.efficiencyGrid);
    await tester.pumpAndSettle();
    expect(hero, findsNothing);
    expect(ambient.coverSourceId, isNull);
    expect(find.byType(WorkspaceContinueCard), findsOneWidget);
    expect(tester.widget<Text>(find.text('最近添加')).style!.color, _tokens.textPrimaryColor);
    expect(find.byType(VelaSmoothWheelScroll), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('legacy home local open uses the primary action pair $theme', (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela-open-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final controller = emptyShellFixture(dir).controller;
      addTearDown(controller.dispose);
      final prefs = AppearancePreferences(surfaceTheme: theme, reduceMotion: true);
      final tokens = VelaVisualTokens.fromPreferences(prefs);
      await tester.pumpWidget(_host(EmptyStageHome(
        controller: controller, appearancePreferences: prefs,
      ), prefs));
      final trigger = find.ancestor(of: find.text('打开本地视频'),
          matching: find.byWidgetPredicate((w) => w is FilledButton));
      expect(trigger.hitTestable(), findsOneWidget);
      final button = tester.widget<FilledButton>(trigger);
      expect(button.onPressed != null, !controller.busy);
      for (final state in <Set<WidgetState>>[
        {}, {WidgetState.hovered}, {WidgetState.pressed}, {WidgetState.focused},
      ]) {
        expect(button.style!.backgroundColor!.resolve(state), tokens.actionAccentColor);
        expect(button.style!.foregroundColor!.resolve(state), tokens.onActionAccentColor);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('empty home follows live brightness and disables the grid on OLED', (tester) async {
    final dir = Directory.systemTemp.createTempSync('vela-empty-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final controller = emptyShellFixture(dir).controller;
    addTearDown(controller.dispose);
    for (final theme in [VelaSurfaceTheme.chromaticDark, VelaSurfaceTheme.oledBlack]) {
      await tester.pumpWidget(_systemLight(const Size(800, 600), EmptyStageHome(
        controller: controller,
        appearancePreferences: AppearancePreferences(surfaceTheme: theme, followSystemBrightness: true),
      )));
      final mask = _key('empty-stage-mask');
      final tokens = VelaAppearanceScope.of(tester.element(mask));
      final oled = theme == VelaSurfaceTheme.oledBlack;
      expect(tokens.isLight, !oled);
      expect(tester.widget<ColoredBox>(mask).color.a, 1);
      expect(find.byType(HomeMatrixBackground), oled ? findsNothing : findsOneWidget);
      if (oled) expect(tester.widget<ColoredBox>(mask).color, tokens.canvasColor);
    }
  });

  testWidgets('wide home has six portrait columns and twelve distinct stagger slots', (tester) async {
    await _size(tester, const Size(1920, 1080));
    final action = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'sample',
      episodes: const [],
      sources: const [],
      selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
    );
    final items = List.generate(15, (i) => WorkspaceSeriesCardModel(
      canonicalId: 'local-$i', title: 'Title $i', action: action, episodeCount: i + 1,
    ));
    await tester.pumpWidget(_host(_home(items)));
    await tester.pumpAndSettle();
    final cards = find.byType(VelaPosterCard);
    expect(cards, findsNWidgets(12));
    _expectRim(tester, cards.first, VelaVisualTokensFlutterX.posterRadius);
    expect(tester.getTopLeft(cards.at(5)).dy, tester.getTopLeft(cards.first).dy);
    expect(tester.getTopLeft(cards.at(6)).dy, greaterThan(tester.getTopLeft(cards.first).dy));
    final slots = tester.widgetList<VelaFirstScreenStagger>(find.byType(VelaFirstScreenStagger));
    expect(slots.map((s) => s.index), List.generate(12, (i) => i));
    final art = find.descendant(of: cards.first, matching: find.byType(AspectRatio));
    expect(tester.getSize(art).aspectRatio, closeTo(2 / 3, .001));
    expect(
      find.descendant(of: cards.first, matching: find.byType(VelaTactilePress)),
      findsOneWidget,
    );
    await tester.binding.setSurfaceSize(const Size(500, 450));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(cards.at(3)).dy, greaterThan(tester.getTopLeft(cards.first).dy));
    final wheel = tester.widget<VelaSmoothWheelScroll>(find.byType(VelaSmoothWheelScroll));
    expect(wheel.controller.position.maxScrollExtent, greaterThan(60));
    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(cards.first),
        scrollDelta: const Offset(0, 60),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 55));
    expect(wheel.controller.offset, inExclusiveRange(0, 60));
    await tester.pumpAndSettle();
    expect(wheel.controller.offset, 60);
  });

  testWidgets('poster press preserves secondary click, drag and keyboard activation', (
    tester,
  ) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final calls = <String>[];
    await tester.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Center(
            child: SizedBox(
              width: 160,
              child: VelaPosterCard(
                title: 'Local',
                workKey: 'local-a',
                onTap: () => calls.add('open-${flight.generationId}'),
                onSecondaryTapUp: (_) => calls.add('secondary'),
              ),
            ),
          ),
        ),
      ),
    );
    final card = find.byType(VelaPosterCard);
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(card));
    await tester.pumpAndSettle();
    await mouse.down(tester.getCenter(card));
    await tester.pump();
    await mouse.up();
    await mouse.removePointer();
    expect(calls, ['secondary']);
    await tester.drag(card, const Offset(0, -80));
    await tester.pumpAndSettle();
    expect(calls, ['secondary']);
    final before = flight.generationId;
    Focus.of(tester.element(find.text('Local'))).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(flight.generationId, greaterThan(before));
    expect(calls, ['secondary', 'open-${flight.generationId}']);
    flight.cancelActiveFlight();
    await tester.pumpAndSettle();
  });

  testWidgets('local poster shimmers until first frame, fades and stops, including on error', (
    tester,
  ) async {
    final cache = PaintingBinding.instance.imageCache;
    for (final outcome in ['ready', 'failed', 'late']) {
      final file = File('art-$outcome.png');
      final provider = FileImage(file);
      final pending = Completer<ImageInfo>();
      cache.putIfAbsent(provider, () => OneFrameImageStreamCompleter(pending.future));
      addTearDown(() => cache.evict(provider));
      await tester.pumpWidget(
        _host(
          Center(
            child: SizedBox(
              width: 170,
              child: VelaPosterCard(title: 'Artwork', posterFile: file, onTap: () {}),
            ),
          ),
        ),
      );
      expect(_shimmer, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 35));
      if (outcome == 'late') {
        await tester.pump(StreamCoverCache.instance.timeout);
        await tester.pump();
        expect(_shimmer, findsNothing);
        expect(tester.binding.transientCallbackCount, 0);
      }
      if (outcome == 'failed') {
        pending.completeError(StateError('invalid artwork'));
      } else {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawColor(_tokens.accentColor, ui.BlendMode.src);
        final picture = recorder.endRecording();
        pending.complete(ImageInfo(image: picture.toImageSync(2, 3)));
        picture.dispose();
      }
      await tester.pump();
      await tester.pump();
      expect(_shimmer, findsNothing);
      if (outcome != 'failed') {
        final fade = find.byType(VelaImageFadeIn);
        expect(tester.widget<VelaImageFadeIn>(fade).ready, isTrue);
        final opacity = find.descendant(of: fade, matching: find.byType(Opacity));
        await tester.pump(const Duration(milliseconds: 80));
        expect(tester.widget<Opacity>(opacity).opacity, inExclusiveRange(0, 1));
        await tester.pump(const Duration(milliseconds: 80));
        expect(tester.widget<Opacity>(opacity).opacity, 1);
      }
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
    }
  });

  testWidgets('online cover keeps a transparent one pixel rim at 150% and no idle shimmer', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1.5;
    addTearDown(tester.view.resetDevicePixelRatio);
    const radius = BorderRadius.all(Radius.circular(13));
    await tester.pumpWidget(
      _host(
        Center(
          child: RepaintBoundary(
            key: const ValueKey('rim-sample'),
            child: SizedBox(
              width: 160,
              height: 240,
              child: StreamCoverImage(
                url: null,
                borderRadius: radius,
                placeholder: ColoredBox(color: _tokens.surfaceColor),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    _expectRim(tester, find.byType(StreamCoverImage), radius);
    final boundary = tester.renderObject<RenderRepaintBoundary>(_key('rim-sample'));
    final image = boundary.toImageSync(pixelRatio: tester.view.devicePixelRatio);
    addTearDown(image.dispose);
    expect(image.width, 240);
    expect(image.height, 360);
    final pixels = await tester.runAsync(
      () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
    );
    int channel(int x, int y, int c) => pixels!.getUint8(4 * (image.width * y + x) + c);
    expect(channel(0, 0, 3), 0);
    expect(channel(120, 0, 3), 255);
    // A 1 logical pixel dark hairline rim on light surface at 1.5x spans a full row and a blended row.
    expect(channel(120, 0, 0), lessThan(channel(120, 1, 0)));
    expect(channel(120, 1, 0), lessThan(channel(120, 2, 0)));
    expect(channel(120, 2, 0), channel(120, 180, 0));
    final curve = [
      for (var y = 0; y < 20; y++)
        for (var x = 0; x < 20; x++) channel(x, y, 3),
    ];
    expect(curve.any((a) => a > 0 && a < 255), isTrue, reason: 'anti-aliased corner');
    expect(_shimmer, findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
  });

  for (final mode in ['balanced', 'lite', 'reduced']) {
    testWidgets('source action responds to hover, touch and keyboard ($mode)', (tester) async {
      final lite = mode == 'lite';
      final reduced = mode == 'reduced';
      await _size(tester, Size(lite ? 360 : 1000, 720));
      var opens = 0;
      await tester.pumpWidget(
        _host(
          _discovery(manage: () => opens++),
          _light.copyWith(
            reduceMotion: reduced,
            qualityTier: lite ? VisualQualityTier.lite : VisualQualityTier.balanced,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final bar = find.byType(DiscoveryPillBar);
      expect(find.descendant(of: bar, matching: _add), findsOneWidget);
      expect(find.ancestor(of: _add, matching: find.byType(Tooltip)), findsNothing);
      expect(find.byTooltip('添加播放来源'), findsNothing);
      final action = find.bySemanticsLabel('添加播放来源');
      expect(action, findsOneWidget);
      expect(tester.getSemantics(action).flagsCollection.isButton, isTrue);
      for (final label in ['季度新番', '放送日历', '热门排行', '我的追番', '番剧索引']) {
        expect(find.descendant(of: bar, matching: find.text(label)), findsOneWidget);
      }
      final pill = tester.widget<WorkspacePill>(
        find.descendant(of: bar, matching: find.byType(WorkspacePill)),
      );
      expect(pill.count, 5);
      expect(pill.index, 0);
      final collapsed = tester.getSize(_add).width;
      expect(collapsed, lessThan(50));
      await tester.tap(_add);
      expect(opens, 1);
      await tester.pumpAndSettle();
      expect(tester.getSize(_add).width, collapsed);
      Focus.of(tester.element(find.text('添加播放来源'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(opens, 2);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final center = tester.getCenter(_add);
      await mouse.moveTo(center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 45));
      final middle = tester.getSize(_add).width;
      expect(middle, greaterThan(collapsed));
      await tester.pump(const Duration(milliseconds: 65));
      final at110 = tester.getSize(_add).width;
      await tester.pumpAndSettle();
      final expanded = tester.getSize(_add).width;
      expect(expanded, greaterThan(middle));
      if (reduced) {
        expect(at110, expanded);
      } else {
        final spec = lite ? VelaMotionTokens.snappy : VelaMotionTokens.bouncy;
        final spring = SpringSimulation(toSpringDescription(spec), 0, 1, 0);
        expect((at110 - collapsed) / (expanded - collapsed), closeTo(spring.x(.110), .001));
      }
      expect(tester.getRect(_add).contains(center), isTrue);
      await mouse.down(center);
      await mouse.up();
      expect(opens, 3);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(tester.getSize(_add).width, collapsed);
    });
  }

  testWidgets('discovery captures the matching poster before open, never for favorite', (
    tester,
  ) async {
    await _size(tester, const Size(1280, 800));
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    int? openedAtGeneration;
    var favorites = 0;
    await tester.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Stack(
            children: [
              _discovery(
                open: (item) {
                  expect(item.id, 1);
                  openedAtGeneration = flight.generationId;
                },
                favorite: (_) => favorites++,
              ),
              const Positioned(
                right: 0,
                bottom: 0,
                child: VelaPosterFlightTarget(
                  workKey: 'bangumi:1',
                  child: SizedBox(width: 80, height: 120),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final slots = tester.widgetList<VelaFirstScreenStagger>(
      find.byType(VelaFirstScreenStagger, skipOffstage: false),
    );
    expect(slots.map((s) => s.index), List.generate(12, (i) => i));
    final initial = flight.generationId;
    await tester.tap(_key('stream-discovery-favorite-currentSeason-1'));
    expect(favorites, 1);
    expect(flight.generationId, initial);
    final poster = _key('stream-discovery-subject-currentSeason-1');
    final rect = tester.getRect(poster);
    await tester.tap(poster);
    expect(openedAtGeneration, greaterThan(initial));
    await tester.pump();
    await tester.pump();
    expect(flight.hiddenTargetWorkKey, 'bangumi:1');
    expect(flight.isFlying, isTrue);
    final overlay = find.byWidgetPredicate(
      (w) => w is ClipRRect && w.child is ColoredBox && (w.child! as ColoredBox).child == null,
    );
    expect(tester.getRect(overlay.last), rect);
    await tester.pumpAndSettle();
    expect(flight.hasActiveOverlay, isFalse);
  });

  testWidgets('partial result notice uses AA light surface and dark text', (tester) async {
    await tester.pumpWidget(_host(_discovery(status: StreamDiscoveryPageStatus.partial)));
    await tester.pumpAndSettle();
    final banner = _key('stream-discovery-partial-currentSeason');
    final bg = (tester.widget<Container>(banner).decoration! as BoxDecoration).color!;
    final fg = tester
        .widget<Text>(find.descendant(of: banner, matching: find.byType(Text)))
        .style!
        .color!;
    expect(bg.computeLuminance(), greaterThan(fg.computeLuminance()));
    expect(wcagContrastRatio(bg.toARGB32(), fg.toARGB32()), greaterThanOrEqualTo(4.5));
  });

  testWidgets('light hero uses editorial light surface for portrait fallback and cinema banner for landscape still', (tester) async {
    await _size(tester, const Size(1280, 720));
    final action = SeriesPlaybackActionResolver.resolve(
      resolvedSeriesId: 'hero-a',
      episodes: const [],
      sources: const [],
      selection: SourceSelectionPolicy(identity: IdentityResolutionEngine(const [])),
    );
    final landscape = File('hero-landscape.png');
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const Color(0xff223344), ui.BlendMode.src);
    final pic = recorder.endRecording();
    final img = pic.toImageSync(32, 18);
    pic.dispose();
    addTearDown(img.dispose);
    final key = await FileImage(landscape).obtainKey(ImageConfiguration.empty);
    imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: img.clone()))));
    addTearDown(() => imageCache.evict(key));

    // Route A: Light editorial hero without landscape backdrop.
    await tester.pumpWidget(_host(WorkspaceCinemaHero(
      items: [
        WorkspaceHeroItem(
          seriesCanonicalId: 'hero-a',
          title: 'Portrait Hero',
          statusText: 'EP 01',
          primaryButtonLabel: '继续播放',
          action: action,
        ),
      ],
      selectedIndex: 0,
      onSelectIndex: (_) {},
      onPlay: (_) {},
      onOpenDrawer: (_) {},
    )));
    await tester.pumpAndSettle();
    final cardA = tester.widget<Container>(_key('workspace-hero-card'));
    expect((cardA.decoration! as BoxDecoration).color, _tokens.surfaceColor);
    expect(tester.widget<Text>(_key('workspace-hero-title')).style!.color, _tokens.textPrimaryColor);
    final ctaA = tester.widget<FilledButton>(_key('workspace-hero-primary-cta'));
    expect(ctaA.style?.backgroundColor?.resolve({}), _tokens.actionAccentColor);
    expect(ctaA.style?.foregroundColor?.resolve({}), _tokens.onActionAccentColor);

    // Route B: True landscape still keeps dark cinema scrim + light ink.
    await tester.pumpWidget(_host(WorkspaceCinemaHero(
      items: [
        WorkspaceHeroItem(
          seriesCanonicalId: 'hero-b',
          title: 'Landscape Hero',
          statusText: 'EP 02',
          primaryButtonLabel: '继续播放',
          action: action,
          officialLandscapeBackdropFile: landscape,
        ),
      ],
      selectedIndex: 0,
      onSelectIndex: (_) {},
      onPlay: (_) {},
      onOpenDrawer: (_) {},
    )));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workspace-hero-title')).style!.color, _tokens.playbackForeground);
  });

  testWidgets('relations, cinema hero, library list/grid, and home shelves share canonical poster cache keys', (
    tester,
  ) async {
    await _size(tester, const Size(1280, 900));
    addTearDown(tester.view.resetDevicePixelRatio);
    final localPoster = File('all-entry-canonical-poster.jpg');
    const remoteUrl = 'https://lain.bgm.tv/all-entry-canonical.jpg';
    const relatedSubject = BangumiSubjectCandidate(
      id: 204,
      name: 'Related Series',
      nameCn: '关联系列作品',
      coverUrl: remoteUrl,
    );
    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    final localSeries = WorkspaceSeriesCardModel(
      canonicalId: 'local:204',
      title: 'Local Canonical',
      episodeCount: 12,
      action: done,
      posterFile: localPoster,
    );
    final remoteSeries = WorkspaceSeriesCardModel(
      canonicalId: 'remote:204',
      title: 'Remote Canonical',
      episodeCount: 12,
      action: done,
      remoteCoverUrl: remoteUrl,
      discoverySubject: relatedSubject,
      isOnlineOnly: true,
    );

    for (final (dpr, expectedWidth) in [(1.0, 480), (1.5, 480), (2.0, 640)]) {
      tester.view.devicePixelRatio = dpr;
      final expectedProvider = ResizeImage(FileImage(localPoster), width: expectedWidth);

      // 1. WorkDetail Relations (_RelatedCard) uses canonical cacheWidth, never 144.
      await tester.pumpWidget(
        _host(
          WorkDetailView(
            model: WorkDetailViewModel(
              workId: 'bangumi:204',
              title: 'Parent',
              posterFile: localPoster,
              relatedGroups: const {'续集': [relatedSubject]},
            ),
            onOpenRelatedSubject: (_) {},
          ),
        ),
      );
      await tester.pump();
      final detailPoster = tester.widget<Image>(
        find.descendant(
          of: find.byType(VelaPosterFlightTarget),
          matching: find.byType(Image),
        ).first,
      );
      expect(detailPoster.image, expectedProvider, reason: 'detail dpr=$dpr');
      await tester.tap(_key('work-detail-tab-relations'));
      await tester.pumpAndSettle();
      final relatedCover = tester.widget<StreamCoverImage>(find.byType(StreamCoverImage).last);
      expect(relatedCover.cacheWidth, expectedWidth, reason: 'relations dpr=$dpr');

      // 2. WorkspaceCinemaHero portrait poster & remote cover share canonical cache keys.
      await tester.pumpWidget(
        _host(
          Column(
            children: [
              SizedBox(
                key: const ValueKey('hero-local-box'),
                height: 360,
                child: WorkspaceCinemaHero(
                  items: [
                    WorkspaceHeroItem(
                      seriesCanonicalId: 'local:204',
                      title: 'Hero Local',
                      statusText: 'EP 01',
                      primaryButtonLabel: '继续播放',
                      action: done,
                      highResPosterFile: localPoster,
                    ),
                    WorkspaceHeroItem(
                      seriesCanonicalId: 'remote:204',
                      title: 'Hero Remote',
                      statusText: 'EP 02',
                      primaryButtonLabel: '继续播放',
                      action: done,
                      remoteCoverUrl: remoteUrl,
                      discoverySubject: relatedSubject,
                    ),
                  ],
                  selectedIndex: 0,
                  onSelectIndex: (_) {},
                  onPlay: (_) {},
                  onOpenDrawer: (_) {},
                ),
              ),
              SizedBox(
                key: const ValueKey('hero-remote-box'),
                height: 360,
                child: WorkspaceCinemaHero(
                  items: [
                    WorkspaceHeroItem(
                      seriesCanonicalId: 'remote:204',
                      title: 'Hero Remote',
                      statusText: 'EP 02',
                      primaryButtonLabel: '继续播放',
                      action: done,
                      remoteCoverUrl: remoteUrl,
                      discoverySubject: relatedSubject,
                    ),
                  ],
                  selectedIndex: 0,
                  onSelectIndex: (_) {},
                  onPlay: (_) {},
                  onOpenDrawer: (_) {},
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      final heroLocalPoster = tester.widget<Image>(_key('workspace-hero-poster'));
      expect(heroLocalPoster.image, expectedProvider, reason: 'hero local dpr=$dpr');
      final heroRemoteCover = tester.widget<StreamCoverImage>(_key('workspace-hero-remote-cover'));
      expect(heroRemoteCover.cacheWidth, expectedWidth, reason: 'hero remote dpr=$dpr');

      // 3. WorkspaceLibraryView List View (_LibraryListRow) local + remote rows.
      await tester.pumpWidget(
        _host(
          WorkspaceLibraryView(
            items: [localSeries, remoteSeries],
            hasNetworkSources: false,
            activeFilter: WorkspaceSourceFilter.all,
            onFilterChanged: (_) {},
            sort: WorkspaceLibrarySort.title,
            onSortChanged: (_) {},
            viewMode: WorkspaceLibraryViewMode.list,
            onViewModeChanged: (_) {},
            onPlaySeries: (_) {},
            onOpenDrawer: (_) {},
          ),
        ),
      );
      await tester.pump();
      final listLocalImage = tester.widget<Image>(
        find.descendant(
          of: _key('workspace-library-row-local:204'),
          matching: find.byType(Image),
        ),
      );
      expect(listLocalImage.image, expectedProvider, reason: 'library list local dpr=$dpr');
      final listRemoteCover = tester.widget<StreamCoverImage>(
        find.descendant(
          of: _key('workspace-library-row-remote:204'),
          matching: find.byType(StreamCoverImage),
        ),
      );
      expect(listRemoteCover.cacheWidth, expectedWidth, reason: 'library list remote dpr=$dpr');
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('relations, cinema hero, and library list/grid capture canonical ImageProvider on flight', (
    tester,
  ) async {
    await _size(tester, const Size(1280, 900));
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.resetDevicePixelRatio);
    const expectedWidth = 640;

    final tempDir = Directory.systemTemp.createTempSync('vela-flight-sweep-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final localPoster = File('${tempDir.path}${Platform.pathSeparator}poster.jpg')..writeAsBytesSync(const [1, 2, 3]);
    const remoteUrl = 'https://lain.bgm.tv/flight-sweep-related.jpg';
    final dataDir = VelaDataDir.resolve({'LOCALAPPDATA': tempDir.path});
    final cacheDir = Directory(dataDir.child('stream_covers'))..createSync(recursive: true);
    final cachedRemoteFile = File('${cacheDir.path}${Platform.pathSeparator}${deriveThumbnailCacheKey(remoteUrl)}.jpg')
      ..writeAsBytesSync(const [1, 2, 3]);
    final previousCache = StreamCoverCache.instance;
    StreamCoverCache.instance = StreamCoverCache(dataDir: dataDir);
    addTearDown(() => StreamCoverCache.instance = previousCache);
    await tester.runAsync(() => StreamCoverCache.instance.resolve(remoteUrl));
    expect(StreamCoverCache.instance.peek(remoteUrl)?.path, cachedRemoteFile.path);

    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    const relatedSubject = BangumiSubjectCandidate(
      id: 305,
      name: 'Related Flight',
      nameCn: '关联飞入',
      coverUrl: remoteUrl,
    );
    final localSeries = WorkspaceSeriesCardModel(
      canonicalId: 'local:305',
      title: 'Local Flight',
      episodeCount: 6,
      action: done,
      posterFile: localPoster,
    );

    ImageProvider? frozenOverlayProvider() {
      final overlayImages = tester.widgetList<Image>(
        find.descendant(
          of: find.byWidgetPredicate((w) => w is RepaintBoundary && w.child is ClipRRect),
          matching: find.byType(Image),
        ),
      );
      return overlayImages.isEmpty ? null : overlayImages.last.image;
    }

    // A. Relations card flight captures canonical ResizeImage(cachedFile, 640).
    {
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      await tester.pumpWidget(
        _host(
          VelaPosterFlightScope(
            controller: flight,
            child: WorkDetailView(
              model: WorkDetailViewModel(
                workId: 'bangumi:1',
                title: 'Parent',
                relatedGroups: const {'续集': [relatedSubject]},
              ),
              onOpenRelatedSubject: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(_key('work-detail-tab-relations'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关联飞入'));
      await tester.pump();
      expect(flight.hasActiveOverlay, isTrue);
      expect(frozenOverlayProvider(), ResizeImage(FileImage(cachedRemoteFile), width: expectedWidth));
      flight.cancelActiveFlight();
      await tester.pumpAndSettle();
    }

    // B. Cinema Hero capture uses canonical ResizeImage(localPoster, 640).
    {
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      await tester.pumpWidget(
        _host(
          VelaPosterFlightScope(
            controller: flight,
            child: WorkspaceCinemaHero(
              items: [
                WorkspaceHeroItem(
                  seriesCanonicalId: 'local:305',
                  title: 'Hero Flight',
                  statusText: 'EP 01',
                  primaryButtonLabel: '继续播放',
                  action: done,
                  highResPosterFile: localPoster,
                ),
              ],
              selectedIndex: 0,
              onSelectIndex: (_) {},
              onPlay: (_) {},
              onOpenDrawer: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(_key('workspace-hero-drawer-button'));
      await tester.pump();
      expect(flight.hasActiveOverlay, isTrue);
      expect(frozenOverlayProvider(), ResizeImage(FileImage(localPoster), width: expectedWidth));
      flight.cancelActiveFlight();
      await tester.pumpAndSettle();
    }

    // C. Library List row & Grid drawer capture use canonical ResizeImage(localPoster, 640).
    for (final mode in WorkspaceLibraryViewMode.values) {
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      await tester.pumpWidget(
        _host(
          VelaPosterFlightScope(
            controller: flight,
            child: WorkspaceLibraryView(
              items: [localSeries],
              hasNetworkSources: false,
              activeFilter: WorkspaceSourceFilter.all,
              onFilterChanged: (_) {},
              sort: WorkspaceLibrarySort.title,
              onSortChanged: (_) {},
              viewMode: mode,
              onViewModeChanged: (_) {},
              onPlaySeries: (_) {},
              onOpenDrawer: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        mode == WorkspaceLibraryViewMode.list
            ? _key('workspace-library-row-local:305')
            : _key('workspace-library-poster-local:305'),
      );
      await tester.pump();
      expect(flight.hasActiveOverlay, isTrue, reason: 'mode=$mode');
      expect(frozenOverlayProvider(), ResizeImage(FileImage(localPoster), width: expectedWidth), reason: 'mode=$mode');
      flight.cancelActiveFlight();
      await tester.pumpAndSettle();
    }
      await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('portrait hero uses cohesive left-poster lockup with fixed 32px gap across themes and widths', (
    tester,
  ) async {
    final poster = File('lockup-poster.png');
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const Color(0xff334455), ui.BlendMode.src);
    final pic = recorder.endRecording();
    final img = pic.toImageSync(20, 30);
    pic.dispose();
    addTearDown(img.dispose);
    final cacheKey = await FileImage(poster).obtainKey(ImageConfiguration.empty);
    imageCache.putIfAbsent(cacheKey, () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: img.clone()))));
    addTearDown(() => imageCache.evict(cacheKey));

    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    final items = [
      WorkspaceHeroItem(
        seriesCanonicalId: 'p1',
        title: '短标题作品',
        statusText: 'EP 03 · 继续观看',
        primaryButtonLabel: '继续播放',
        action: done,
        highResPosterFile: poster,
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 'p2',
        title: '这是一部标题特别特别长需要换行显示的番剧作品名称',
        statusText: 'EP 01',
        primaryButtonLabel: '继续播放',
        action: done,
        highResPosterFile: poster,
      ),
    ];

    for (final size in [const Size(1280, 720), const Size(1920, 1080)]) {
      await tester.binding.setSurfaceSize(size);
      final heroHeight = size.width >= 1560 ? 300.0 : 284.0;
      for (final theme in [
        VelaSurfaceTheme.chromaticLight,
        VelaSurfaceTheme.chromaticDark,
        VelaSurfaceTheme.oledBlack,
      ]) {
        await tester.pumpWidget(
          _host(
            WorkspaceCinemaHero(
              items: items,
              selectedIndex: 0,
              height: heroHeight,
              onSelectIndex: (_) {},
              onPlay: (_) {},
              onOpenDrawer: (_) {},
            ),
            AppearancePreferences(surfaceTheme: theme),
          ),
        );
        await tester.pumpAndSettle();
        final posterRect = tester.getRect(_key('workspace-hero-poster'));
        final titleRect = tester.getRect(_key('workspace-hero-title'));
        expect(posterRect.right, lessThan(titleRect.left), reason: '$size $theme');
        expect(titleRect.left - posterRect.right, inInclusiveRange(20, 48), reason: '$size $theme');
        expect(posterRect.width / posterRect.height, closeTo(2 / 3, 0.02), reason: '$size $theme');
        expect(tester.widget<Text>(_key('workspace-hero-title')).style?.fontSize, 30.0);
        if (theme == VelaSurfaceTheme.oledBlack) {
          expect(_key('workspace-hero-32px-backdrop'), findsNothing);
        }
      }

      // Long title steps down gracefully to 26.0 px.
      await tester.pumpWidget(
        _host(
          WorkspaceCinemaHero(
            items: items,
            selectedIndex: 1,
            height: heroHeight,
            onSelectIndex: (_) {},
            onPlay: (_) {},
            onOpenDrawer: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(_key('workspace-hero-title')).style?.fontSize, 26.0);
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('switcher is non-overlapping, orientation-aware, handles missing art and rapid switching', (
    tester,
  ) async {
    Future<void> seedImage(File file, int w, int h, Color color) async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
      final pic = recorder.endRecording();
      final img = pic.toImageSync(w, h);
      pic.dispose();
      addTearDown(img.dispose);
      final key = await FileImage(file).obtainKey(ImageConfiguration.empty);
      imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: img.clone()))));
      addTearDown(() => imageCache.evict(key));
    }

    final landscapeFile = File('sw-landscape.png');
    final portraitFile = File('sw-portrait.png');
    await seedImage(landscapeFile, 32, 18, const Color(0xff224466));
    await seedImage(portraitFile, 20, 30, const Color(0xff664422));

    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    final allFour = [
      WorkspaceHeroItem(
        seriesCanonicalId: 's0',
        title: 'Portrait One',
        statusText: 'EP 01',
        primaryButtonLabel: '播放一',
        action: done,
        highResPosterFile: portraitFile,
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 's1',
        title: 'Landscape Two',
        statusText: 'EP 02',
        primaryButtonLabel: '播放二',
        action: done,
        officialLandscapeBackdropFile: landscapeFile,
      ),
      const WorkspaceHeroItem(
        seriesCanonicalId: 's2',
        title: '无图识别标题',
        statusText: 'EP 03',
        primaryButtonLabel: '播放三',
        action: done,
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 's3',
        title: 'Portrait Four',
        statusText: 'EP 04',
        primaryButtonLabel: '播放四',
        action: done,
        highResPosterFile: portraitFile,
      ),
    ];

    // 1 item -> 0 switcher chips; 2 items -> 2 chips.
    for (final count in [1, 2]) {
      await tester.pumpWidget(
        _host(
          WorkspaceCinemaHero(
            items: allFour.take(count).toList(),
            selectedIndex: 0,
            height: 284,
            onSelectIndex: (_) {},
            onPlay: (_) {},
            onOpenDrawer: (_) {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var i = 0; i < 4; i++) {
        expect(_key('workspace-hero-switcher-$i'), i < count && count > 1 ? findsOneWidget : findsNothing);
      }
    }

    // 4 items at 1280x720 AND 960x540 -> ZERO overlap with poster, title, or buttons.
    for (final size in [const Size(1280, 720), const Size(960, 540)]) {
      await tester.binding.setSurfaceSize(size);
      var selected = 0;
      await tester.pumpWidget(
        _host(
          StatefulBuilder(
            builder: (context, setState) => WorkspaceCinemaHero(
              items: allFour,
              selectedIndex: selected,
              height: 284,
              onSelectIndex: (i) => setState(() => selected = i),
              onPlay: (_) {},
              onOpenDrawer: (_) {},
            ),
          ),
          const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticDark),
        ),
      );
      await tester.pumpAndSettle();
      final posterRect = tester.getRect(_key('workspace-hero-poster'));
      final titleRect = tester.getRect(_key('workspace-hero-title'));
      final ctaRect = tester.getRect(_key('workspace-hero-primary-cta'));
      final drawerRect = tester.getRect(_key('workspace-hero-drawer-button'));

      for (var i = 0; i < 4; i++) {
        final chip = _key('workspace-hero-switcher-$i');
        expect(chip, findsOneWidget);
        expect(find.descendant(of: chip, matching: find.byType(Tooltip)), findsNothing);
        final rect = tester.getRect(chip);
        expect(rect.overlaps(posterRect), isFalse, reason: '$size chip $i overlaps poster');
        expect(rect.overlaps(titleRect), isFalse, reason: '$size chip $i overlaps title');
        expect(rect.overlaps(ctaRect), isFalse, reason: '$size chip $i overlaps cta');
        expect(rect.overlaps(drawerRect), isFalse, reason: '$size chip $i overlaps drawer');
      }

      // Orientation-aware chip sizes & recognizable missing-art chip text.
      final portraitChipSize = tester.getSize(_key('workspace-hero-switcher-0'));
      expect(portraitChipSize.height, greaterThan(portraitChipSize.width));
      expect(portraitChipSize, const Size(40, 60));
      final landscapeChipSize = tester.getSize(_key('workspace-hero-switcher-1'));
      expect(landscapeChipSize.width, greaterThan(landscapeChipSize.height));
      expect(landscapeChipSize, const Size(84, 48));
      final missingChip = _key('workspace-hero-switcher-2');
      expect(find.descendant(of: missingChip, matching: find.text('无图识别标题')), findsOneWidget);

      // Rapid switching 0 <-> 3 updates title & CTA accurately.
      await tester.tap(_key('workspace-hero-switcher-3'));
      await tester.pump();
      await tester.tap(_key('workspace-hero-switcher-0'));
      await tester.pump();
      await tester.tap(_key('workspace-hero-switcher-3'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(_key('workspace-hero-title')).data, 'Portrait Four');
      expect(find.descendant(of: _key('workspace-hero-primary-cta'), matching: find.text('播放四')), findsOneWidget);
      await tester.tap(_key('workspace-hero-switcher-0'));
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(_key('workspace-hero-title')).data, 'Portrait One');
      expect(find.descendant(of: _key('workspace-hero-primary-cta'), matching: find.text('播放一')), findsOneWidget);

      // Changing layout must keep the keyboard on the same chip, even when
      // a mouse click selects a different work before the next Tab.
      final second = _key('workspace-hero-switcher-1');
      bool focused(Finder chip) => find.descendant(
        of: chip,
        matching: find.byElementPredicate((e) => e == FocusManager.instance.primaryFocus?.context),
      ).evaluate().isNotEmpty;
      for (var i = 0; i < 6 && !focused(second); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(focused(second), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(selected, 1);
      expect(focused(second), isTrue);
      await tester.tap(missingChip, kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(selected, 2);
      expect(focused(second), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(selected, 1);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(focused(missingChip), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(selected, 2);
      expect(focused(missingChip), isTrue);
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('missing-art hero keeps zero tickers, steady height, and legible mixed-mode missing chip', (
    tester,
  ) async {
    final poster = File('arc-poster.png');
    final landscape = File('arc-landscape.png');
    for (final (file, w, h) in [(poster, 20, 30), (landscape, 32, 18)]) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const Color(0xff334455), ui.BlendMode.src);
      final pic = recorder.endRecording();
      final img = pic.toImageSync(w, h);
      pic.dispose();
      addTearDown(img.dispose);
      final key = await FileImage(file).obtainKey(ImageConfiguration.empty);
      imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(Future.value(ImageInfo(image: img.clone()))));
      addTearDown(() => imageCache.evict(key));
    }

    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    final missing = const WorkspaceHeroItem(
      seriesCanonicalId: 'm0',
      title: '纯无图焦点',
      statusText: '共 12 集',
      primaryButtonLabel: '继续播放',
      action: done,
    );
    final withPoster = WorkspaceHeroItem(
      seriesCanonicalId: 'm1',
      title: '有海报焦点',
      statusText: '共 12 集',
      primaryButtonLabel: '继续播放',
      action: done,
      highResPosterFile: poster,
    );
    final withLandscape = WorkspaceHeroItem(
      seriesCanonicalId: 'm2',
      title: '有横图焦点',
      statusText: '共 12 集',
      primaryButtonLabel: '继续播放',
      action: done,
      officialLandscapeBackdropFile: landscape,
    );

    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    var selected = 0;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (context, setState) => WorkspaceHomeView(
            layoutMode: HomeLayoutMode.cinemaFocus,
            continueItems: const [],
            libraryItems: const [],
            heroItems: [missing, withPoster, withLandscape],
            selectedHeroIndex: selected,
            onSelectHeroIndex: (i) => setState(() => selected = i),
            onPlayContinue: (_) {},
            onOpenContinueDrawer: (_) {},
            onPlaySeries: (_) {},
            onOpenSeriesDrawer: (_) {},
          ),
        ),
        const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticDark),
      ),
    );
    await tester.pumpAndSettle();

    expect(_key('workspace-hero-gradient'), findsOneWidget);
    expect(tester.binding.transientCallbackCount, 0);
    final h0 = tester.getSize(_key('workspace-hero-card')).height;
    expect(h0, 284);

    // Switching to portrait keeps exact height.
    await tester.tap(_key('workspace-hero-switcher-1'));
    await tester.pumpAndSettle();
    expect(tester.getSize(_key('workspace-hero-card')).height, h0);

    // Switching to landscape keeps exact height.
    await tester.tap(_key('workspace-hero-switcher-2'));
    await tester.pumpAndSettle();
    expect(tester.getSize(_key('workspace-hero-card')).height, h0);

    // In light mode with an active wide landscape backdrop, a missing-art
    // switcher chip must use a dark surface with >= 4.5:1 text contrast.
    await tester.pumpWidget(
      _host(
        WorkspaceCinemaHero(
          items: [
            WorkspaceHeroItem(
              seriesCanonicalId: 'mix-wide',
              title: '横图主项',
              statusText: '',
              primaryButtonLabel: '播放',
              action: done,
              officialLandscapeBackdropFile: landscape,
            ),
            const WorkspaceHeroItem(
              seriesCanonicalId: 'mix-miss',
              title: '我推的孩子',
              statusText: '',
              primaryButtonLabel: '播放',
              action: done,
            ),
          ],
          selectedIndex: 0,
          height: 284,
          onSelectIndex: (_) {},
          onPlay: (_) {},
          onOpenDrawer: (_) {},
        ),
        _light,
      ),
    );
    await tester.pumpAndSettle();
    final missChip = _key('workspace-hero-switcher-1');
    final chipBox = tester.widget<AnimatedContainer>(
      find.descendant(of: missChip, matching: find.byType(AnimatedContainer)),
    );
    final chipBg = (chipBox.decoration! as BoxDecoration).color!;
    final chipText = tester.widget<Text>(
      find.descendant(of: missChip, matching: find.text('我推的孩子')),
    );
    final compositedBg = Color.alphaBlend(chipBg, const Color(0xFF0A0B0F));
    expect(
      wcagContrastRatio(chipText.style!.color!.toARGB32(), compositedBg.toARGB32()),
      greaterThanOrEqualTo(4.5),
    );

    // At 1920x1080 hero height is 300.
    await tester.binding.setSurfaceSize(const Size(1920, 1080));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      _host(
        WorkspaceHomeView(
          layoutMode: HomeLayoutMode.cinemaFocus,
          backgroundTexture: HomeBackgroundTexture.precisionGrid,
          continueItems: const [],
          libraryItems: const [],
          heroItems: [
            const WorkspaceHeroItem(seriesCanonicalId: 'a0', title: '无图番剧', statusText: '', primaryButtonLabel: '播放', action: done),
            WorkspaceHeroItem(seriesCanonicalId: 'a1', title: '竖图番剧', statusText: '', primaryButtonLabel: '播放', action: done, highResPosterFile: poster),
            WorkspaceHeroItem(seriesCanonicalId: 'a2', title: '横图番剧', statusText: '', primaryButtonLabel: '播放', action: done, officialLandscapeBackdropFile: landscape),
          ],
          onPlayContinue: (_) {},
          onOpenContinueDrawer: (_) {},
          onPlaySeries: (_) {},
          onOpenSeriesDrawer: (_) {},
        ),
        const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticDark),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(_key('workspace-hero-card')).height, 300);
  });

  testWidgets('missing-art switcher fallback activates when remote cover fails', (tester) async {
    addTearDown(() => StreamCoverImage.resolveForTesting = null);
    StreamCoverImage.resolveForTesting = (_, _) async => null;
    const done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
    await tester.pumpWidget(
      _host(
        WorkspaceCinemaHero(
          items: const [
            WorkspaceHeroItem(
              seriesCanonicalId: 'f0',
              title: '主项',
              statusText: '',
              primaryButtonLabel: '播放',
              action: done,
            ),
            WorkspaceHeroItem(
              seriesCanonicalId: 'f1',
              title: '加载失败回退',
              statusText: '',
              primaryButtonLabel: '播放',
              action: done,
              remoteCoverUrl: 'https://example.org/broken-cover.jpg',
            ),
          ],
          selectedIndex: 0,
          height: 284,
          onSelectIndex: (_) {},
          onPlay: (_) {},
          onOpenDrawer: (_) {},
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    final failedChip = _key('workspace-hero-switcher-1');
    expect(find.descendant(of: failedChip, matching: find.text('加载失败回退')), findsOneWidget);
    expect(tester.getSize(failedChip), const Size(104, 52));
  });

  testWidgets('B7 HomeMatrixBackground boosts light hero ambient light without changing dark', (
    tester,
  ) async {
    final topTint = ValueNotifier<int?>(0xFF3A7AFE);
    final leftTint = ValueNotifier<int?>(0xFFFF5E7E);
    final recentTint = ValueNotifier<int?>(0xFF22AA88);
    addTearDown(topTint.dispose);
    addTearDown(leftTint.dispose);
    addTearDown(recentTint.dispose);

    for (final (theme, expectedUpper, expectedLower) in [
      (VelaSurfaceTheme.chromaticLight, 0.32, 0.24),
      (VelaSurfaceTheme.chromaticDark, 0.38, 0.27),
    ]) {
      final prefs = AppearancePreferences(surfaceTheme: theme, reduceMotion: true);
      await tester.pumpWidget(
        _host(
          HomeMatrixBackground(
            cinemaHeroEdge: 320,
            cinemaHeroTint: topTint,
            cinemaHeroLeftTint: leftTint,
            ambientTintArgb: recentTint,
            child: const SizedBox.expand(),
          ),
          prefs,
        ),
      );
      await tester.pump();
      double alphaOf(String key) {
        final box = tester.widget<DecoratedBox>(_key(key));
        return ((box.decoration as BoxDecoration).gradient! as RadialGradient)
            .colors
            .first
            .a;
      }

      expect(alphaOf('cinema-hero-light'), closeTo(expectedUpper, 0.002));
      expect(alphaOf('cinema-hero-left-light'), closeTo(expectedUpper, 0.002));
      expect(alphaOf('cinema-recent-light'), closeTo(expectedLower, 0.002));
    }
  });
}
