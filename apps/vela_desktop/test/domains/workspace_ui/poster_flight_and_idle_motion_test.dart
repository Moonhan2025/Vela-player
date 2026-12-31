import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaDataDir;
import 'package:vela_desktop/src/media/bangumi/index.dart' show StreamCoverCache;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/cards.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_binding.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery_view.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail/episode_still_batch.dart';
import 'package:vela_desktop/src/ui/workspace/work_detail_view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

import 'chromatic_theme_and_motion_integration_test.dart' show mountChromaticShell;

const _cinema = AppearancePreferences(
  qualityTier: VisualQualityTier.cinema, surfaceTheme: VelaSurfaceTheme.chromaticLight,
);
const _demo = MediaItem(
  id: 'demo', providerId: 'fake', kind: MediaSourceKind.localFile, displayTitle: 'Demo', locator: 'demo.mkv',
);
const _show = BangumiSubjectCandidate(id: 17, name: 'Show', nameCn: '');
const _unbound = BangumiSubjectCandidate(id: 0, name: 'Another / 中文', nameCn: '');
const _done = SeriesPlaybackAction.online(state: SeriesPlaybackState.completed);
Duration _ms(int value) => Duration(milliseconds: value);
Finder _key(String name) => find.byKey(ValueKey(name));
Finder get _target => find.byType(VelaPosterFlightTarget);
Finder get _overlay => find.byWidgetPredicate(
  (w) => w is Transform && w.child is RepaintBoundary && (w.child as RepaintBoundary).child is ClipRRect,
);
double _opacity(WidgetTester t, Finder root) =>
    t.widget<Opacity>(find.descendant(of: root, matching: find.byType(Opacity)).first).opacity;

Widget _host(Widget child, [AppearancePreferences prefs = _cinema]) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: VelaVisualTokens.fromPreferences(prefs),
    child: Scaffold(body: child),
  ),
);

Future<void> _quiet(WidgetTester t) async {
  expect(t.binding.transientCallbackCount, 0);
  await t.pump(const Duration(seconds: 5));
  expect(t.binding.transientCallbackCount, 0);
  expect(t.binding.hasScheduledFrame, isFalse);
}

Widget _source(String path, ValueChanged<BangumiSubjectCandidate> open) {
  final item = WorkspaceSeriesCardModel(
    canonicalId: 'local',
    title: 'Shelf',
    episodeCount: 3,
    action: _done,
    discoverySubject: _unbound,
    isOnlineOnly: true,
  );
  if (path == 'library' || path == 'list') {
    return WorkspaceLibraryView(
      items: [item],
      hasNetworkSources: false,
      activeFilter: WorkspaceSourceFilter.all,
      onFilterChanged: (_) {},
      sort: WorkspaceLibrarySort.title,
      onSortChanged: (_) {},
      viewMode: path == 'list' ? WorkspaceLibraryViewMode.list : WorkspaceLibraryViewMode.grid,
      onViewModeChanged: (_) {},
      onPlaySeries: (_) => fail('Completed work must open detail'),
      onOpenDrawer: (s) => open(s.discoverySubject!),
    );
  }
  if (path == 'discovery') {
    return StreamDiscoveryView(
      hasConfiguredSources: true,
      onOpenSubject: open,
      onManageSources: () {},
      loadCurrentSeason: (_) async =>
          StreamDiscoveryPageResult(status: StreamDiscoveryPageStatus.complete, items: const [_show]),
    );
  }
  if (path == 'related') {
    return WorkDetailView(
      model: WorkDetailViewModel(
        workId: 'bangumi:17',
        title: 'Show',
        relatedGroups: const {
          'Series': [_unbound],
        },
      ),
      onOpenRelatedSubject: open,
    );
  }
  return WorkspaceHomeView(
    layoutMode: path == 'hero' || path == 'play' ? HomeLayoutMode.cinemaFocus : HomeLayoutMode.efficiencyGrid,
    heroItems: const [
      WorkspaceHeroItem(
        seriesCanonicalId: 'local',
        title: 'Hero',
        statusText: 'Updated',
        primaryButtonLabel: 'Open',
        discoverySubject: _show,
        isOnlineOnly: true,
      ),
    ],
    continueItems: [
      if (path == 'continue')
        const WorkspaceContinueCardModel(
          seriesCanonicalId: 'recent',
          title: 'Recent',
          action: SeriesPlaybackAction.online(state: SeriesPlaybackState.watching),
          discoverySubject: _show,
          isOnlineOnly: true,
        ),
    ],
    libraryItems: [item],
    onOpenHeroDrawer: (s) => open(s.discoverySubject!),
    onPlayHero: (s) => open(s.discoverySubject!),
    onOpenContinueDrawer: (s) => open(s.discoverySubject!),
    onPlayContinue: (_) => fail('Unexpected quick play'),
    onOpenSeriesDrawer: (s) => open(s.discoverySubject!),
    onPlaySeries: (_) => fail('Unexpected replay'),
  );
}

Widget _flightScene(VelaPosterFlightController flight, String path, AppearancePreferences prefs,
    {bool loading = false}) {
  WorkDetailViewModel? destination;
  return _host(VelaPosterFlightScope(
    controller: flight,
    child: StatefulBuilder(builder: (_, rebuild) {
      final detail = destination;
      if (detail != null) {
        return WorkspaceEntrance(identity: detail.workId, child: WorkDetailView(model: detail));
      }
      return _source(path, (subject) => rebuild(() {
        final model = buildStreamWorkLoadingModel(subject: subject);
        destination = loading ? model : WorkDetailViewModel(workId: model.workId, title: model.title);
      }));
    }),
  ), prefs);
}

void main() {
  testWidgets('central and edge poster flights share a bounded pace over 320ms', (t) async {
    await t.binding.setSurfaceSize(const Size(1440, 960));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final source = GlobalKey();
    for (final step in [8, 16]) {
      for (final start in [const Offset(600, 300), const Offset(1200, 90),
        const Offset(100, 670), const Offset(1200, 670)]) {
        await t.pumpWidget(_host(VelaPosterFlightScope(
          controller: flight,
          child: Stack(children: [
            Positioned(
              left: start.dx, top: start.dy,
              child: SizedBox(key: source, width: 192, height: 288),
            ),
            const Positioned(
              left: 80, top: 64,
              child: VelaPosterFlightTarget(
                workKey: 'edge', duration: Duration(milliseconds: 320),
                child: SizedBox(width: 160, height: 240),
              ),
            ),
          ]),
        )));
        final origin = t.getCenter(find.byKey(source));
        final destination = t.getCenter(_target);
        final distance = (destination - origin).distance;
        flight.captureSource(workKey: 'edge', sourceContext: source.currentContext!);
        await t.pump();
        await t.pump();
        final poster = find.descendant(of: _overlay, matching: find.byType(ClipRRect));
        expect(t.getCenter(poster), origin);
        var previous = 0.0;
        var peak = 0.0;
        for (var ms = step; ms < 320; ms += step) {
          await t.pump(_ms(step));
          final fraction = (t.getCenter(poster) - origin).distance / distance;
          expect(fraction, inInclusiveRange(previous, 1.0));
          if (ms == 160) expect(fraction, closeTo(.5, .001));
          if (fraction - previous > peak) peak = fraction - previous;
          previous = fraction;
        }
        expect(peak, lessThanOrEqualTo(1.5 * step / 320), reason: '$start at $step ms');
        expect(previous, greaterThan(.99));
        await t.pump(_ms(step));
        expect(flight.isTransitioning, isFalse);
        expect(_overlay, findsNothing);
        expect(_opacity(t, _target), 1);
      }
    }
    await _quiet(t);
  });

  for (final path in ['hero', 'play', 'continue', 'wall', 'discovery', 'library', 'list', 'related']) {
    testWidgets('$path matches the production detail identity and releases its overlay', (t) async {
      await t.binding.setSurfaceSize(const Size(1920, 1080));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      await t.pumpWidget(_flightScene(flight, path, _cinema));
      await t.pumpAndSettle();
      if (path == 'related') {
        await t.tap(find.text('关联系列'));
        await t.pumpAndSettle();
      }
      final origin = switch (path) {
        'hero' => _key('workspace-hero-title'),
        'play' => _key('workspace-hero-primary-cta'),
        'continue' => _key('workspace-continue-card-recent'),
        'wall' => _key('workspace-home-poster-local'),
        'library' => _key('workspace-library-poster-local'),
        'list' => _key('workspace-library-row-local'),
        'discovery' => _key('stream-discovery-subject-currentSeason-17'),
        _ => find.text(_unbound.name),
      };
      if (path == 'library') {
        final grid = t.widget<GridView>(find.byType(GridView));
        expect((grid.gridDelegate as SliverGridDelegateWithFixedCrossAxisCount).crossAxisCount, 6);
        final cover = find.descendant(of: origin, matching: find.byType(AspectRatio));
        final bounds = t.getRect(origin);
        expect(t.getSize(cover).aspectRatio, closeTo(2 / 3, .0001));
        expect(t.getSize(cover).width, closeTo(bounds.width, .001));
        expect(t.getBottomLeft(find.text('Shelf')).dy, lessThan(bounds.bottom));
      }
      await t.ensureVisible(origin);
      await t.pumpAndSettle();
      await t.tap(origin);
      await t.pump();
      final id = ['wall', 'library', 'list', 'related'].contains(path)
          ? 'stream:${Uri.encodeComponent(_unbound.name)}'
          : 'bangumi:17';
      expect(t.widget<VelaPosterFlightTarget>(_target).workKey, id);
      expect(flight.hiddenTargetWorkKey, id);
      expect(_opacity(t, _target), 0);
      expect(flight.isFlying, isTrue);
      await t.pump();
      expect(_overlay, findsOneWidget);
      expect(Overlay.of(t.element(_overlay), rootOverlay: true), t.state<OverlayState>(find.byType(Overlay)));
      await t.pumpAndSettle();
      expect(_overlay, findsNothing);
      expect(flight.hasActiveOverlay, isFalse);
      expect(flight.hiddenTargetWorkKey, isNull);
      expect(_opacity(t, _target), 1);
      await _quiet(t);
    });
  }

  for (final mode in ['keyboard', 'lite', 'reduced']) {
    testWidgets('$mode opens the same work without an overlay', (t) async {
      final flight = VelaPosterFlightController();
      addTearDown(flight.dispose);
      final prefs = _cinema.copyWith(
        reduceMotion: mode == 'reduced',
        qualityTier: mode == 'lite' ? VisualQualityTier.lite : VisualQualityTier.cinema,
      );
      await t.pumpWidget(_flightScene(flight, 'wall', prefs, loading: true));
      await t.pumpAndSettle();
      if (mode == 'keyboard') {
        Focus.of(t.element(find.text('Shelf'))).requestFocus();
        await t.pump();
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
      } else {
        await t.tap(find.text('Shelf'));
      }
      await t.pump();
      expect(flight.hasActiveOverlay, isFalse);
      expect(_opacity(t, _target), 1);
      final fade = find.descendant(of: find.byType(WorkspaceEntrance), matching: find.byType(FadeTransition));
      double alpha() => t.widget<FadeTransition>(fade.first).opacity.value;
      expect(alpha(), mode == 'reduced' ? 1 : 0);
      await t.pump(_ms(90));
      expect(alpha(), mode == 'reduced' ? equals(1) : inExclusiveRange(0, 1));
      await t.pump(_ms(130));
      expect(alpha(), 1);
      expect(_overlay, findsNothing);
      await t.pumpWidget(const SizedBox());
      await _quiet(t);
    });
  }

  testWidgets('replacement, resize, Escape, back and disposal release the target', (t) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    var backs = 0;
    await t.pumpWidget(_host(VelaPosterFlightScope(
      controller: flight,
      child: WorkDetailView(
        model: WorkDetailViewModel(workId: 'bangumi:17', title: 'Detail'),
        onBack: () => backs++,
      ),
    )));
    await t.pumpAndSettle();
    Future<void> start() async {
      flight.captureSource(workKey: 'bangumi:17', sourceContext: t.element(find.text('Detail')));
      await t.pump();
      await t.pump();
      expect(_overlay, findsOneWidget);
      expect(_opacity(t, _target), 0);
    }

    for (final action in ['resize', 'escape', 'back', 'dispose']) {
      await start();
      await start();
      switch (action) {
        case 'resize':
          t.view.physicalSize = const Size(1100, 780);
          addTearDown(t.view.resetPhysicalSize);
        case 'escape':
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'back':
          await t.tap(_key('stream-workspace-back-work'));
          expect(backs, 1);
        case 'dispose':
          await t.pumpWidget(const SizedBox());
      }
      await t.pump();
      expect(_overlay, findsNothing);
      expect(flight.isFlying, isFalse);
      expect(flight.hiddenTargetWorkKey, isNull);
      if (action != 'dispose') expect(_opacity(t, _target), 1);
      await t.pumpAndSettle();
    }
    await _quiet(t);
  });
  testWidgets('the live shell cancels a matched overlay on playback admission', (t) async {
    final app = await mountChromaticShell(t);
    final origin = t.element(find.byType(WorkspaceTopBar));
    final flight = VelaPosterFlightScope.of(origin);
    final entry = OverlayEntry(
      builder: (_) => VelaPosterFlightScope(
        controller: flight,
        child: const Positioned(
          left: 200, top: 120, width: 120, height: 180,
          child: VelaPosterFlightTarget(workKey: 'movie', child: SizedBox.expand()),
        ),
      ),
    );
    Overlay.of(origin).insert(entry);
    flight.captureSource(workKey: 'movie', sourceContext: origin);
    await t.pump();
    expect(flight.hasActiveOverlay, isTrue);
    await t.runAsync(() => app.player.openMediaItem(_demo, showToast: false));
    await t.pump();
    expect(app.player.mediaVisible, isTrue);
    expect(flight.hasActiveOverlay, isFalse);
    expect(_opacity(t, _target), 1);
    entry.remove();
    entry.dispose();
    await t.pumpWidget(const SizedBox());
    await t.pump(_ms(3000));
  });

  testWidgets('Cinema, chart and twelve first-screen slots stop on playback and stay settled', (t) async {
    final ambient = ChromaticAmbientController();
    addTearDown(ambient.dispose);
    final bucket = PageStorageBucket();
    final tokens = VelaVisualTokens.fromPreferences(_cinema);
    Future<void> scene({bool playing = false, int revision = 0}) => t.pumpWidget(
      _host(
        PageStorage(
          bucket: bucket,
          child: Stack(
            children: [
              ChromaticMistBackground(tokens: tokens, controller: ambient, mediaVisible: playing),
              TickerMode(
                enabled: !playing,
                child: Column(
                  children: [
                    for (var i = 0; i < 14; i++)
                      VelaFirstScreenStagger(
                        key: ValueKey((i, revision)),
                        index: i,
                        itemKey: 'item-$i',
                        child: const SizedBox.square(dimension: 8),
                      ),
                    const VelaStaggeredBarReveal(index: 4, child: SizedBox.square(dimension: 12)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    double card(int i) => _opacity(t, find.byType(VelaFirstScreenStagger).at(i));
    double scale() => t
        .widget<Transform>(
          find.descendant(of: find.byType(VelaStaggeredBarReveal), matching: find.byType(Transform)),
        )
        .transform
        .entry(1, 1);
    await scene();
    expect(List.generate(14, card), [...List.filled(12, 0), 1, 1]);
    expect(scale(), 0);
    ambient.setActiveTab(1);
    await t.pump(_ms(48));
    await t.pump(_ms(85));
    expect(scale(), inExclusiveRange(0, 1));
    expect(card(11), 0);
    expect(t.binding.transientCallbackCount, greaterThan(1));
    await scene(playing: true);
    expect(scale(), 1);
    expect(List.generate(14, card), everyElement(1));
    await _quiet(t);
    await scene(revision: 1);
    expect(List.generate(14, card), everyElement(1));
    ambient.setActiveTab(2);
    await t.pump();
    expect(t.binding.transientCallbackCount, 1);
    await t.pump(_ms(450));
    await _quiet(t);
  });

  testWidgets('shell settings cancel the wheel spring on playback and resume on exit', (t) async {
    final app = await mountChromaticShell(t);
    final wheel = find.descendant(of: find.byType(ControlCenterOverlay), matching: find.byType(VelaSmoothWheelScroll));
    ScrollController scroll() => t.widget<VelaSmoothWheelScroll>(wheel).controller;
    Ticker ticker() => t.state(wheel).toDiagnosticsNode().getProperties()
        .singleWhere((p) => p.name == 'ticker').value as Ticker;
    void send() => t.binding.handlePointerEvent(PointerScrollEvent(
      position: t.getCenter(wheel), kind: PointerDeviceKind.mouse, scrollDelta: const Offset(0, 60),
    ));
    Future<void> transition() async {
      await t.pump();
      await t.pump(_ms(350));
      await t.pump();
    }
    Future<void> open(String key) async {
      await t.tap(_key(key));
      await transition();
      await t.tap(_key('control-center-nav-shortcuts'));
      await transition();
      expect(scroll().position.extentAfter, greaterThan(120));
    }
    await open('workspace-top-bar-settings-button');
    send();
    await t.pump();
    await t.pump(_ms(35));
    final spring = ticker();
    expect(spring.isActive, isTrue);
    expect(scroll().offset, inExclusiveRange(0, 60));
    await t.runAsync(() => app.player.openMediaItem(_demo, showToast: false));
    await t.pump();
    expect(app.player.mediaVisible, isTrue);
    expect(spring.isActive, isFalse);
    expect(ticker(), same(spring));
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await transition();
    await open('osd-settings');
    final before = scroll().offset;
    send();
    expect(ticker().isActive, isFalse);
    expect(scroll().offset, before + 60);
    await t.pump(_ms(35));
    expect(ticker().isActive, isFalse);
    await t.runAsync(app.player.closeCurrentMedia);
    await t.pumpAndSettle();
    expect(app.player.mediaVisible, isFalse);
    send();
    expect(ticker().isActive, isTrue);
    await t.pumpAndSettle();
    expect(scroll().offset, before + 120);
    await t.pumpWidget(const SizedBox());
    await t.pump(_ms(3000));
  });

  testWidgets('discrete wheel eases, trackpad takes over with unmodified deltas', (t) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final deltas = <Offset>[];
    Future<void> scene(bool playing) => t.pumpWidget(
      _host(
        TickerMode(
          enabled: !playing,
          child: VelaSmoothWheelScroll(
            controller: scroll,
            child: Listener(
              onPointerPanZoomUpdate: (e) => deltas.add(e.panDelta),
              child: ListView(controller: scroll, children: const [SizedBox(height: 3000)]),
            ),
          ),
        ),
      ),
    );
    const point = Offset(150, 150);
    void wheel() => t.binding.handlePointerEvent(
      const PointerScrollEvent(position: point, kind: PointerDeviceKind.mouse, scrollDelta: Offset(0, 120)),
    );
    await scene(false);
    wheel();
    expect(scroll.offset, 0);
    await t.pump();
    await t.pump(_ms(35));
    expect(scroll.offset, inExclusiveRange(0, 120));
    await t.pumpAndSettle();
    expect(scroll.offset, 120);
    final pad = await t.createGesture(kind: PointerDeviceKind.trackpad);
    await pad.panZoomStart(point);
    await pad.panZoomUpdate(point, pan: const Offset(0, -30));
    final start = scroll.offset;
    await pad.panZoomUpdate(point, pan: const Offset(0, -47));
    expect(deltas, const [Offset(0, -30), Offset(0, -17)]);
    expect(scroll.offset - start, 17);
    await pad.panZoomEnd();
    await t.pumpAndSettle();
    await _quiet(t);
    wheel();
    await t.pump();
    await scene(true);
    await _quiet(t);
  });

  testWidgets('remote chapter batch stays quiet while waiting, hidden and after settling', (t) async {
    await t.binding.setSurfaceSize(const Size(1440, 1100));
    addTearDown(() => t.binding.setSurfaceSize(null));
    const url = 'https://lain.bgm.tv/still.jpg';
    final root = Directory.systemTemp.createTempSync('vela-still-');
    final dir = VelaDataDir.resolve({'LOCALAPPDATA': root.path});
    final old = StreamCoverCache.instance;
    final cache = StreamCoverCache.instance = StreamCoverCache(dataDir: dir);
    addTearDown(() {
      StreamCoverCache.instance = old;
      cache.close();
      root.deleteSync(recursive: true);
    });
    final folder = Directory(dir.child('stream_covers'))..createSync(recursive: true);
    final file = File.fromUri(folder.uri.resolve('${deriveThumbnailCacheKey(url)}.jpg'));
    final image = await t.runAsync(() async {
      final still = await createTestImage(width: 16, height: 9);
      final png = (await still.toByteData(format: ImageByteFormat.png))!;
      await file.writeAsBytes(png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes));
      return still;
    });
    expect((await t.runAsync(() => cache.resolve(url)))?.path, file.path);
    final width = ((1440 - 56 - 4 * 10) / 5 * t.view.devicePixelRatio).ceil();
    final provider = ResizeImage(FileImage(file), width: width);
    final key = await provider.obtainKey(ImageConfiguration.empty);
    final decoded = Completer<ImageInfo>();
    imageCache.putIfAbsent(key, () => OneFrameImageStreamCompleter(decoded.future));
    addTearDown(() => imageCache.evict(key));
    final model = WorkDetailViewModel(
      workId: 'demo',
      title: 'Still',
      seasons: [
        WorkSeasonViewData(
          seasonKey: 's',
          label: 'Season',
          chapters: [
            WorkChapterViewData(chapterKey: 'first', title: 'Episode', episodeNumber: 1, stillUrl: url),
          ],
        ),
      ],
    );
    Future<void> scene({bool hidden = false, bool playing = false}) => t.pumpWidget(
      _host(
        Offstage(
          offstage: hidden,
          child: TickerMode(
            enabled: !playing,
            child: WorkDetailView(model: model),
          ),
        ),
      ),
    );
    final chapter = _key('work-detail-chapter-still-first');
    final shimmer = find.descendant(of: chapter, matching: find.byType(VelaSkeletonShimmer));
    await scene();
    expect(t.widget<EpisodeStillBatch>(find.byType(EpisodeStillBatch)).pixelWidth, width);
    expect(shimmer, findsNothing);
    await t.pump(_ms(500));
    expect(t.binding.transientCallbackCount, 0);
    await scene(hidden: true);
    await t.pump();
    expect(t.binding.transientCallbackCount, 0);
    await scene();
    await t.pump();
    expect(t.binding.transientCallbackCount, 0);
    await scene(playing: true);
    await _quiet(t);
    await scene();
    await t.pump();
    decoded.complete(ImageInfo(image: image!));
    await t.pump();
    await t.pump();
    expect(shimmer, findsNothing);
    expect(find.descendant(of: chapter, matching: find.byType(VelaImageFadeIn)), findsNothing);
    final fade = find.descendant(of: chapter, matching: find.byType(FadeTransition));
    await t.pump(_ms(80));
    expect(t.widget<FadeTransition>(fade).opacity.value, inExclusiveRange(0, 1));
    await t.pump(_ms(80));
    expect(t.widget<FadeTransition>(fade).opacity.value, 1);
    await t.pump(_ms(1));
    await _quiet(t);
    var failures = 0;
    await t.pumpWidget(_host(StreamCoverImage(url: 'invalid', onFailure: () => failures++)));
    await t.pump();
    expect(failures, 1);
    expect(_key('cover-image-error'), findsOneWidget);
    expect(find.byType(VelaSkeletonShimmer), findsNothing);
    await _quiet(t);
  });

  testWidgets('shared settings controls keep readable foreground in each surface and state', (t) async {
    for (final surface in VelaSurfaceTheme.values) {
      final prefs = _cinema.copyWith(surfaceTheme: surface);
      final tokens = VelaVisualTokens.fromPreferences(prefs);
      await t.pumpWidget(_host(Center(child: SizedBox(
        width: 240,
        child: ControlCenterDropdown<int>(
          value: 1, onChanged: (_) {}, selectedLabel: 'Current',
          items: const [
            ControlCenterOption(1, 'Selected'),
            ControlCenterOption(2, 'Default'),
            ControlCenterOption(3, 'Disabled', enabled: false),
          ],
        ),
      )), prefs));
      final style = t.widget<OutlinedButton>(find.byType(OutlinedButton)).style!;
      for (final states in [
        <WidgetState>{},
        {WidgetState.hovered},
        {WidgetState.disabled},
      ]) {
        final ink = style.foregroundColor!.resolve(states)!;
        final base = style.backgroundColor!.resolve(states)!;
        final bg = Color.alphaBlend(style.overlayColor!.resolve(states)!, base);
        expect(wcagContrastRatio(ink.toARGB32(), bg.toARGB32()), greaterThanOrEqualTo(4.5));
      }
      await t.tap(find.text('Current'));
      await t.pumpAndSettle();
      for (final (label, color) in [
        ('Selected', tokens.focusRingColor),
        ('Default', tokens.textPrimaryColor),
        ('Disabled', tokens.textMutedColor),
      ]) {
        expect(t.widget<Text>(find.text(label)).style!.color, color);
        expect(
          wcagContrastRatio(color.toARGB32(), tokens.surfaceColor.toARGB32()),
          greaterThanOrEqualTo(4.5),
        );
      }
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
    }
  });

  testWidgets('VelaPosterFlightScope.readOf does not rebuild widgets on flight notifications', (t) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final sourceKey = GlobalKey();
    var readerBuilds = 0;
    VelaPosterFlightController? readController;
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Stack(
            children: [
              Positioned(
                left: 16,
                top: 24,
                child: Builder(
                  builder: (context) {
                    readerBuilds++;
                    readController = VelaPosterFlightScope.readOf(context);
                    return SizedBox(key: sourceKey, width: 80, height: 120);
                  },
                ),
              ),
              const Positioned(
                left: 240,
                top: 120,
                child: VelaPosterFlightTarget(
                  workKey: 'read-only-work',
                  child: SizedBox(width: 120, height: 180),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(readController, same(flight));
    expect(readerBuilds, 1);
    flight.captureSource(
      workKey: 'read-only-work',
      sourceContext: sourceKey.currentContext!,
    );
    await t.pump();
    await t.pump();
    expect(flight.isFlying, isTrue);
    await t.pumpAndSettle();
    expect(flight.isFlying, isFalse);
    expect(readerBuilds, 1);
    await _quiet(t);
  });

  testWidgets('transitioningListenable and whenSettled cover finish, cancel, Escape, metrics and dispose', (t) async {
    final flight = VelaPosterFlightController();
    var disposed = false;
    addTearDown(() {
      if (!disposed) flight.dispose();
    });
    final transitions = <bool>[];
    void record() => transitions.add(flight.isTransitioning);
    flight.transitioningListenable.addListener(record);

    // Idle whenSettled runs immediately.
    var immediateCalls = 0;
    expect(flight.isTransitioning, isFalse);
    flight.whenSettled(() => immediateCalls++);
    expect(immediateCalls, 1);

    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: WorkDetailView(
            model: WorkDetailViewModel(workId: 'bangumi:17', title: 'Detail'),
            onBack: () {},
          ),
        ),
      ),
    );
    await t.pumpAndSettle();

    Future<void> startFlight() async {
      flight.captureSource(
        workKey: 'bangumi:17',
        sourceContext: t.element(find.text('Detail')),
      );
      expect(flight.isTransitioning, isTrue);
      await t.pump();
      await t.pump();
      expect(flight.isFlying, isTrue);
    }

    for (final mode in ['land', 'cancel', 'escape', 'metrics']) {
      transitions.clear();
      var settled = 0;
      await startFlight();
      flight.whenSettled(() => settled++);
      expect(settled, 0, reason: mode);
      switch (mode) {
        case 'land':
          await t.pump(_ms(320));
        case 'cancel':
          flight.cancelActiveFlight();
        case 'escape':
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'metrics':
          flight.didChangeMetrics();
      }
      expect(flight.isTransitioning, isFalse, reason: mode);
      expect(transitions, [true, false], reason: mode);
      expect(settled, 1, reason: mode);
      await t.pumpAndSettle();
      expect(settled, 1, reason: mode);
    }

    // Disposing while transitioning resets transitioning to false and clears queued callbacks.
    transitions.clear();
    var staleSettled = 0;
    await startFlight();
    flight.whenSettled(() => staleSettled++);
    flight.dispose();
    disposed = true;
    expect(flight.isTransitioning, isFalse);
    expect(transitions, [true, false]);
    expect(staleSettled, 0);
    await t.pumpWidget(const SizedBox());
    await _quiet(t);
  });

  testWidgets('zero blank-frame source overlay appears immediately on capture and lands within 320ms', (t) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final sourceKey = GlobalKey();
    var showDetail = false;
    late StateSetter rebuild;
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: StatefulBuilder(
            builder: (_, setState) {
              rebuild = setState;
              if (showDetail) {
                return const WorkspaceEntrance(
                  identity: 'bangumi:17',
                  child: Stack(
                    children: [
                      Positioned(
                        left: 320,
                        top: 140,
                        child: VelaPosterFlightTarget(
                          workKey: 'bangumi:17',
                          child: SizedBox(width: 140, height: 210),
                        ),
                      ),
                    ],
                  ),
                );
              }
              return Stack(
                children: [
                  Positioned(
                    left: 24,
                    top: 32,
                    child: SizedBox(key: sourceKey, width: 96, height: 144),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final sourceRect = t.getRect(find.byKey(sourceKey));
    final frozenClip = find.byWidgetPredicate(
      (w) => w is RepaintBoundary && w.child is ClipRRect && (w.child as ClipRRect).child is ColoredBox,
    );

    // Capture source BEFORE destination mounts: frozen overlay is inserted synchronously.
    final gen = flight.captureSource(
      workKey: 'bangumi:17',
      sourceContext: sourceKey.currentContext!,
    );
    expect(gen, greaterThan(0));
    expect(flight.hasActiveOverlay, isTrue);
    expect(flight.isFlying, isFalse);
    expect(flight.isTransitioning, isTrue);

    // Pump with only frozen overlay (no target yet): poster is painted at exact source rect.
    await t.pump();
    expect(frozenClip, findsOneWidget);
    expect(t.getRect(frozenClip), sourceRect);

    // Mount destination: Frame 1 promotes frozen overlay into the 280ms animated flight.
    rebuild(() => showDetail = true);
    await t.pump();
    expect(flight.hiddenTargetWorkKey, 'bangumi:17');
    expect(_opacity(t, _target), 0);
    expect(flight.isFlying, isTrue);
    await t.pump();
    expect(_overlay, findsOneWidget);

    // Must land crisply within 320ms with zero idle tickers remaining.
    await t.pump(_ms(320));
    expect(flight.hasActiveOverlay, isFalse);
    expect(flight.isFlying, isFalse);
    expect(flight.isTransitioning, isFalse);
    expect(flight.hiddenTargetWorkKey, isNull);
    await t.pump();
    expect(_opacity(t, _target), 1);
    await _quiet(t);
  });

  testWidgets('WorkspaceEntrance skips scale during poster flight and preserves 0.985 scale without flight', (t) async {
    final flight = VelaPosterFlightController();
    addTearDown(flight.dispose);
    final sourceKey = GlobalKey();
    var identity = 'initial';
    late StateSetter rebuild;
    await t.pumpWidget(
      _host(
        VelaPosterFlightScope(
          controller: flight,
          child: Stack(
            children: [
              Positioned(
                left: 16,
                top: 16,
                child: SizedBox(key: sourceKey, width: 80, height: 120),
              ),
              Positioned.fill(
                child: StatefulBuilder(
                  builder: (_, setState) {
                    rebuild = setState;
                    return WorkspaceEntrance(
                      identity: identity,
                      child: const SizedBox.expand(),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await t.pumpAndSettle();

    ScaleTransition scaleWidget() =>
        t.widget<ScaleTransition>(_key('workspace-entrance-scale'));
    FadeTransition fadeWidget() => t.widget<FadeTransition>(
      find.descendant(of: find.byType(WorkspaceEntrance), matching: find.byType(FadeTransition)).first,
    );

    // Active flight -> scale locked at 1.0, pure fade over ~260ms.
    flight.captureSource(
      workKey: 'work-a',
      sourceContext: sourceKey.currentContext!,
    );
    rebuild(() => identity = 'work-a');
    await t.pump();
    expect(scaleWidget().scale.value, 1.0);
    expect(fadeWidget().opacity.value, 0.0);
    await t.pump(_ms(90));
    expect(scaleWidget().scale.value, 1.0);
    expect(fadeWidget().opacity.value, inExclusiveRange(0, 1));
    flight.cancelActiveFlight();
    await t.pumpAndSettle();
    expect(fadeWidget().opacity.value, 1.0);

    // No active flight -> subtle 0.985 -> 1.0 scale + fade over 220ms.
    expect(flight.isTransitioning, isFalse);
    rebuild(() => identity = 'work-b');
    await t.pump();
    expect(scaleWidget().scale.value, closeTo(0.985, 0.0001));
    await t.pump(_ms(90));
    expect(scaleWidget().scale.value, inExclusiveRange(0.985, 1.0));
    await t.pump(_ms(130));
    expect(scaleWidget().scale.value, 1.0);
    expect(fadeWidget().opacity.value, 1.0);
    await _quiet(t);
  });

  testWidgets('SubjectCard, CalendarHorizontalCard, VelaPosterCard and WorkDetail share canonical poster cacheWidth', (t) async {
    final tokens = VelaVisualTokens.fromPreferences(_cinema);
    final localPoster = File('canonical-poster-fixture.jpg');
    const remoteUrl = 'https://lain.bgm.tv/canonical.jpg';
    const subject = BangumiSubjectCandidate(
      id: 99,
      name: 'Canonical',
      nameCn: '统一缓存键',
      coverUrl: remoteUrl,
    );
    addTearDown(t.view.resetDevicePixelRatio);
    for (final (dpr, expectedWidth) in [(1.0, 480), (1.5, 480), (2.0, 640)]) {
      expect(canonicalPosterCacheWidth(dpr), expectedWidth);
      t.view.devicePixelRatio = dpr;
      await t.pumpWidget(
        _host(
          SingleChildScrollView(
            child: Column(
              children: [
                SizedBox(
                  key: const ValueKey('test-subject-card'),
                  width: 180,
                  child: SubjectCard(
                    section: StreamDiscoverySection.currentSeason,
                    subject: subject,
                    tokens: tokens,
                    isFavorite: false,
                    onOpen: () {},
                    onToggleFavorite: null,
                  ),
                ),
                SizedBox(
                  key: const ValueKey('test-calendar-card'),
                  width: 320,
                  child: CalendarHorizontalCard(
                    subject: subject,
                    tokens: tokens,
                    isFavorite: false,
                    onOpen: () {},
                  ),
                ),
                SizedBox(
                  key: const ValueKey('test-poster-card-remote'),
                  width: 160,
                  child: VelaPosterCard(
                    title: 'Remote Card',
                    remoteCoverUrl: remoteUrl,
                    onTap: () {},
                  ),
                ),
                SizedBox(
                  key: const ValueKey('test-poster-card-local'),
                  width: 160,
                  child: VelaPosterCard(
                    title: 'Local Card',
                    posterFile: localPoster,
                    onTap: () {},
                  ),
                ),
                SizedBox(
                  key: const ValueKey('test-detail-local'),
                  width: 960,
                  height: 400,
                  child: WorkDetailView(
                    model: WorkDetailViewModel(
                      workId: 'local:99',
                      title: 'Local Detail',
                      posterFile: localPoster,
                    ),
                  ),
                ),
                SizedBox(
                  key: const ValueKey('test-detail-remote'),
                  width: 960,
                  height: 400,
                  child: WorkDetailView(
                    model: WorkDetailViewModel(
                      workId: 'bangumi:99',
                      title: 'Remote Detail',
                      posterUrl: remoteUrl,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await t.pump();

      int? coverWidthOf(String hostKey) => t
          .widget<StreamCoverImage>(
            find.descendant(of: _key(hostKey), matching: find.byType(StreamCoverImage)),
          )
          .cacheWidth;

      expect(coverWidthOf('test-subject-card'), expectedWidth, reason: 'dpr=$dpr');
      expect(coverWidthOf('test-calendar-card'), expectedWidth, reason: 'dpr=$dpr');
      expect(coverWidthOf('test-poster-card-remote'), expectedWidth, reason: 'dpr=$dpr');
      expect(coverWidthOf('test-detail-remote'), expectedWidth, reason: 'dpr=$dpr');

      final cardLocalImage = t.widget<Image>(
        find.descendant(of: _key('test-poster-card-local'), matching: find.byType(Image)).first,
      );
      final detailLocalImage = t.widget<Image>(
        find.descendant(
          of: find.descendant(of: _key('test-detail-local'), matching: find.byType(VelaPosterFlightTarget)),
          matching: find.byType(Image),
        ).first,
      );
      final expectedProvider = ResizeImage(FileImage(localPoster), width: expectedWidth);
      expect(cardLocalImage.image, expectedProvider, reason: 'dpr=$dpr');
      expect(detailLocalImage.image, expectedProvider, reason: 'dpr=$dpr');
      expect(cardLocalImage.image, detailLocalImage.image, reason: 'dpr=$dpr');
    }
    await t.pumpWidget(const SizedBox());
    await t.pump(_ms(100));
  });
}
