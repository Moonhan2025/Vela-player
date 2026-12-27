import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/local_library/hero_backdrop_builder.dart';
import 'package:vela_desktop/src/media/local_library/library_cover_resolver.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/appearance_settings_pane.dart';
import 'package:vela_desktop/src/ui/shell/shell_command_palette_helper.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

import 'control_center_ui_test.dart' show createControlCenterTestController;

Future<void> _writeSolidPng(File file, int width, int height, ui.Color color) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await file.writeAsBytes(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  } finally {
    image.dispose();
    picture.dispose();
  }
}

SeriesPlaybackAction _resolveAction({
  required String seriesId,
  required List<LibraryEpisodeRecord> episodes,
  required List<SourceItemRef> sources,
  bool isMovie = false,
}) {
  return SeriesPlaybackActionResolver.resolve(
    resolvedSeriesId: seriesId,
    episodes: episodes,
    sources: sources,
    selection: SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
    ),
    isMovie: isMovie,
  );
}

List<WorkspaceContinueCardModel> _sampleContinueItems({int positionMs = 710000}) {
  final now = DateTime.utc(2026, 12, 14);
  final watchingAction = _resolveAction(
    seriesId: 's-watching',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-watching',
        episodeKey: 'ep-4',
        episodeNumber: 4,
        title: '第四话',
        lastPositionMs: positionMs,
        durationMs: 1000000,
        watchedMs: 60000,
        lastWatchedAt: now,
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-w',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 's-watching',
        episodeKey: 'ep-4',
      ),
    ],
  );
  final upNextAction = _resolveAction(
    seriesId: 's-upnext',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-upnext',
        episodeKey: 'ep-8',
        episodeNumber: 8,
        title: '第八话',
        lastPositionMs: 950000,
        durationMs: 1000000,
        watchedMs: 950000,
        completed: true,
        lastWatchedAt: now,
        updatedAt: now,
      ),
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-upnext',
        episodeKey: 'ep-9',
        episodeNumber: 9,
        title: '第九话',
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-u9',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 's-upnext',
        episodeKey: 'ep-9',
      ),
    ],
  );
  final movieAction = _resolveAction(
    seriesId: 's-movie',
    isMovie: true,
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-movie',
        episodeKey: 'feature',
        title: '剧场版',
        lastPositionMs: 300000,
        durationMs: 1800000,
        watchedMs: 120000,
        lastWatchedAt: now,
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-m',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 's-movie',
        episodeKey: 'feature',
      ),
    ],
  );
  final completedAction = _resolveAction(
    seriesId: 's-done',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-done',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '第一话',
        lastPositionMs: 1000000,
        durationMs: 1000000,
        watchedMs: 1000000,
        completed: true,
        lastWatchedAt: now,
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'local-1',
        providerItemId: 'item-d1',
        kind: MediaSourceKind.localFile,
        seriesCanonicalId: 's-done',
        episodeKey: 'ep-1',
      ),
    ],
  );

  return [
    WorkspaceContinueCardModel(
      seriesCanonicalId: 's-watching',
      title: '正在追的番剧',
      action: watchingAction,
      originalResolutionLabel: '1080p',
      enhancementStatusLabel: '超分',
      gradientPlaceholder: CoverGradientSpec.fromTitle('正在追的番剧'),
    ),
    WorkspaceContinueCardModel(
      seriesCanonicalId: 's-upnext',
      title: '冰之城墙',
      action: upNextAction,
      originalResolutionLabel: '1080p',
      gradientPlaceholder: CoverGradientSpec.fromTitle('冰之城墙'),
    ),
    WorkspaceContinueCardModel(
      seriesCanonicalId: 's-movie',
      title: '剧场版动画',
      action: movieAction,
      originalResolutionLabel: '4K',
      enhancementStatusLabel: '超分',
      gradientPlaceholder: CoverGradientSpec.fromTitle('剧场版动画'),
    ),
    WorkspaceContinueCardModel(
      seriesCanonicalId: 's-done',
      title: '已全部看完的作品',
      action: completedAction,
      gradientPlaceholder: CoverGradientSpec.fromTitle('已全部看完的作品'),
    ),
  ];
}

List<WorkspaceSeriesCardModel> _sampleLibraryItems() {
  final now = DateTime.utc(2026, 12, 14);
  final continueModels = _sampleContinueItems();
  final unwatchedAction = _resolveAction(
    seriesId: 's-unwatched',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-unwatched',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '第一话',
        updatedAt: now,
      ),
    ],
    sources: [
      SourceItemRef(
        endpointId: 'emby-1',
        providerItemId: 'emby-u1',
        kind: MediaSourceKind.privateCloud,
        seriesCanonicalId: 's-unwatched',
        episodeKey: 'ep-1',
      ),
    ],
  );
  final unavailableAction = _resolveAction(
    seriesId: 's-unavail',
    episodes: [
      LibraryEpisodeRecord(
        seriesCanonicalId: 's-unavail',
        episodeKey: 'ep-1',
        episodeNumber: 1,
        title: '第一话',
        updatedAt: now,
      ),
    ],
    sources: const <SourceItemRef>[],
  );

  return [
    WorkspaceSeriesCardModel(
      canonicalId: 's-watching',
      title: '正在追的番剧',
      originalTitle: 'Original Title',
      alternateTitles: const ['別名'],
      episodeCount: 24,
      action: continueModels[0].action,
      protocols: const {MediaSourceProtocol.localDirectory},
      gradientPlaceholder: CoverGradientSpec.fromTitle('正在追的番剧'),
      lastWatchedAt: now,
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-upnext',
      title: '冰之城墙',
      episodeCount: 25,
      action: continueModels[1].action,
      protocols: const {MediaSourceProtocol.localDirectory},
      gradientPlaceholder: CoverGradientSpec.fromTitle('冰之城墙'),
      lastWatchedAt: now.subtract(const Duration(hours: 1)),
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-done',
      matchStatus: WorkspaceMatchStatus.manual,
      hasCover: true,
      title: '已完结神作',
      episodeCount: 12,
      action: continueModels[3].action,
      protocols: const {MediaSourceProtocol.localDirectory},
      gradientPlaceholder: CoverGradientSpec.fromTitle('已完结神作'),
      lastWatchedAt: now.subtract(const Duration(hours: 2)),
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-unwatched',
      addedAt: now,
      title: '未开播新番',
      episodeCount: 13,
      action: unwatchedAction,
      protocols: const {MediaSourceProtocol.emby},
      gradientPlaceholder: CoverGradientSpec.fromTitle('未开播新番'),
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-movie',
      title: '剧场版动画',
      episodeCount: 1,
      isMovie: true,
      movieYearOrDuration: '2024 · 120 分钟',
      action: continueModels[2].action,
      protocols: const {MediaSourceProtocol.localDirectory},
      gradientPlaceholder: CoverGradientSpec.fromTitle('剧场版动画'),
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-unavail',
      title: '离线缺源番剧',
      episodeCount: 10,
      action: unavailableAction,
      protocols: const {MediaSourceProtocol.webdav},
      gradientPlaceholder: CoverGradientSpec.fromTitle('离线缺源番剧'),
    ),
    WorkspaceSeriesCardModel(
      canonicalId: 's-extra-7',
      isPureSpecialOnly: true,
      matchStatus: WorkspaceMatchStatus.matched,
      title: '第七部新番',
      episodeCount: 24,
      action: continueModels[0].action,
      protocols: const {MediaSourceProtocol.localDirectory},
      gradientPlaceholder: CoverGradientSpec.fromTitle('第七部新番'),
    ),
  ];
}

void main() {
  test('6 palettes meet WCAG >= 4.5:1 onAccentColor and token constants match spec', () {
    expect(VelaTypographyTokens.heroDisplay, 24.0);
    expect(VelaVisualTokens.radiusBadge, 8.0);
    expect(VelaVisualTokens.radiusControl, 10.0);
    expect(VelaVisualTokens.radiusCard, 14.0);
    expect(
      VelaVisualTokensFlutterX.badgeRadius,
      const BorderRadius.all(Radius.circular(8.0)),
    );

    for (final palette in VelaAccentPalette.values) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(accent: palette),
      );
      final ratio = wcagContrastRatio(
        palette.primaryArgb,
        tokens.onAccentColor.toARGB32(),
      );
      expect(
        ratio,
        greaterThanOrEqualTo(4.5),
        reason: 'Palette ${palette.storageKey} contrast ratio $ratio < 4.5',
      );
      if (palette == VelaAccentPalette.sakuraPink) {
        expect(palette.primaryArgb, 0xFFFB7299);
        expect(tokens.onAccentColor, const Color(0xFF000000));
      }
    }
  });

  testWidgets('WorkspaceTopBar enforces 42px height, tabs, drag/doubleTap, hidden import and minimal hide mode', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    WorkspaceTab selectedTab = WorkspaceTab.home;
    var searches = 0;
    var imports = 0;
    var settings = 0;
    var drags = 0;
    var maximizes = 0;
    var minimalHide = false;

    Future<void> pumpBar() => tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: Column(
              children: [
                WorkspaceTopBar(
                  activeTab: selectedTab,
                  minimalHideTopBar: minimalHide,
                  onTabSelected: (t) => selectedTab = t,
                  onSearchTap: () => searches++,
                  onImportTap: () => imports++,
                  onOpenSettings: () => settings++,
                  onBeginWindowDrag: () => drags++,
                  onToggleMaximize: () => maximizes++,
                ),
              ],
            ),
          ),
        ),
      ),
    );

    await pumpBar();
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('workspace-top-bar-surface'))).height,
      42.0,
    );
    expect(find.byKey(const ValueKey<String>('workspace-tab-underline-home')), findsOneWidget);
    // Cold-grey outlined "+ 导入" must not be a solid FilledButton.
    expect(find.byType(FilledButton), findsNothing);

    await tester.tap(find.text('番剧库'));
    expect(selectedTab, WorkspaceTab.library);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(selectedTab, WorkspaceTab.home);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(selectedTab, WorkspaceTab.discovery);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selectedTab, WorkspaceTab.library);

    await tester.tap(find.byKey(const ValueKey<String>('workspace-top-bar-search-trigger')));
    expect(searches, 1);

    // v1.2.0 U1 hides the "+ 导入" button in navigation chrome while retaining onImportTap.
    expect(
      find.byKey(const ValueKey<String>('workspace-top-bar-import-button')),
      findsNothing,
    );
    expect(imports, 0);

    await tester.tap(find.byKey(const ValueKey<String>('workspace-top-bar-settings-button')));
    expect(settings, 1);

    final dragFinder = find.byKey(const ValueKey<String>('workspace-top-bar-drag-area'));
    final dragLeft = tester.getTopLeft(dragFinder) + const Offset(10, 24);
    await tester.dragFrom(dragLeft, const Offset(30, 0));
    expect(drags, 1);

    await tester.tapAt(dragLeft);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tapAt(dragLeft);
    await tester.pumpAndSettle();
    expect(maximizes, 1);

    // Minimal hide mode collapses bar until hovered, with zero idle tickers.
    minimalHide = true;
    await pumpBar();
    expect(
      find.byKey(const ValueKey<String>('workspace-top-bar-surface')),
      findsNothing,
    );
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('workspace-top-bar-minimal-sensor'))).height,
      8.0,
    );
    expect(tester.binding.transientCallbackCount, 0);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(const Offset(100, 4));
    await tester.pump();
    expect(
      find.byKey(const ValueKey<String>('workspace-top-bar-surface')),
      findsOneWidget,
    );
  });

  testWidgets('Home shelves align sparse and full portrait rows, with hover badges', (
    tester,
  ) async {
    final continueItems = _sampleContinueItems();
    final libraryItems = _sampleLibraryItems();
    final playedContinue = <String>[];
    final drawerContinue = <String>[];

    Future<void> pumpAt(Size size, {double scale = 1}) async {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
            child: Scaffold(
              body: WorkspaceHomeView(
                layoutMode: HomeLayoutMode.efficiencyGrid,
                continueItems: continueItems,
                libraryItems: libraryItems,
                onPlayContinue: (c) => playedContinue.add(c.seriesCanonicalId),
                onOpenContinueDrawer: (c) => drawerContinue.add(c.seriesCanonicalId),
                onPlaySeries: (_) {},
                onOpenSeriesDrawer: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    addTearDown(() => tester.binding.setSurfaceSize(null));

    final recent = find.byWidgetPredicate((w) =>
        w is VelaPosterCard && w.key is ValueKey<String> &&
        (w.key as ValueKey<String>).value.startsWith('workspace-home-poster-'));
    Rect cover(Finder card) => tester.getRect(
        find.descendant(of: card, matching: find.byType(AspectRatio)));
    void checkGrid(int count) {
      final continuing = find.byType(WorkspaceContinueCard);
      expect(continuing, findsNWidgets(count));
      for (var i = 0; i < count; i++) {
        final rect = cover(continuing.at(i));
        expect(rect.width, lessThan(rect.height));
        expect(rect.size, cover(recent.at(i)).size);
        expect(rect.left, cover(recent.at(i)).left);
        expect(rect.top, cover(continuing.first).top);
      }
    }

    await pumpAt(const Size(1280, 720));
    expect(tester.takeException(), isNull);
    checkGrid(3);
    // Completed series must NEVER appear in Continue Watching.
    expect(
      find.byKey(const ValueKey<String>('workspace-continue-card-s-done')),
      findsNothing,
    );

    // Verify watching has progress bar, upNext has ZERO progress bar.
    final watchingCard = find.byKey(
      const ValueKey<String>('workspace-continue-card-s-watching'),
    );
    final upNextCard = find.byKey(
      const ValueKey<String>('workspace-continue-card-s-upnext'),
    );
    expect(
      find.descendant(
        of: watchingCard,
        matching: find.byType(LinearProgressIndicator),
      ),
      findsOneWidget,
    );
    expect(find.descendant(of: watchingCard, matching: find.text('第 4 集 · 71%')), findsOneWidget);
    expect(find.text('1080p'), findsNothing);
    expect(find.text('超分'), findsNothing);
    expect(tester.getRect(find.descendant(of: watchingCard,
        matching: find.byType(LinearProgressIndicator))).bottom,
        cover(watchingCard).bottom);
    expect(
      find.descendant(
        of: upNextCard,
        matching: find.byType(LinearProgressIndicator),
      ),
      findsNothing,
    );
    expect(find.descendant(of: upNextCard, matching: find.text('待看第 9 集')), findsOneWidget);

    // Left click opens detail; hovering reveals quick-play ▶ button + hover badges.
    await tester.tap(watchingCard);
    expect(drawerContinue, ['s-watching']);
    expect(playedContinue, isEmpty);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(watchingCard));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: watchingCard,
        matching: find.byIcon(Icons.play_arrow_rounded),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: watchingCard,
        matching: find.byIcon(Icons.more_horiz_rounded),
      ),
      findsNothing,
    );
    expect(find.descendant(of: watchingCard, matching: find.text('1080p')), findsOneWidget);
    expect(find.descendant(of: watchingCard, matching: find.text('超分')), findsOneWidget);
    await mouse.moveTo(tester.getCenter(upNextCard));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: upNextCard,
        matching: find.byIcon(Icons.more_horiz_rounded),
      ),
      findsNothing,
    );
    await tester.tap(upNextCard);
    expect(drawerContinue, ['s-watching', 's-upnext']);
    expect(playedContinue, isEmpty);
    await tester.longPress(watchingCard);
    expect(playedContinue, ['s-watching']);
    expect(drawerContinue, ['s-watching', 's-upnext']);

    // Library cards in Home also enforce zero progress bars.
    expect(
      find.descendant(
        of: recent,
        matching: find.byType(LinearProgressIndicator),
      ),
      findsNothing,
    );

    for (var i = 0; i < 5; i++) {
      continueItems.add(WorkspaceContinueCardModel(
        seriesCanonicalId: 'long-$i',
        title: 'Long series title ' * 10,
        action: continueItems.first.action,
      ));
    }
    for (var i = 0; i < 3; i++) {
      libraryItems.add(WorkspaceSeriesCardModel(
        canonicalId: 'recent-extra-$i',
        title: '最近添加扩展作品 $i',
        episodeCount: 12,
        action: libraryItems.first.action,
        gradientPlaceholder: CoverGradientSpec.fromTitle('最近添加扩展作品 $i'),
      ));
    }
    await pumpAt(const Size(1280, 720));
    checkGrid(5);
    await pumpAt(const Size(1920, 1080));
    expect(tester.takeException(), isNull);
    checkGrid(6);
    expect(workspaceHomeContinueColumns(1920), 6);
    expect(workspaceHomeLibraryColumns(1920), 6);
    expect(recent, findsNWidgets(7));
    expect(cover(recent.at(6)).left, cover(recent.first).left);
    expect(cover(recent.at(6)).top, greaterThan(cover(recent.first).bottom));
    expect(tester.binding.transientCallbackCount, 0);

    continueItems
      ..clear()
      ..add(_sampleContinueItems(positionMs: 0).first);
    await pumpAt(const Size(680, 720), scale: 2);
    checkGrid(1);
    expect(find.text('第 4 集 · 0%'), findsOneWidget);
    expect(tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator)).value, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cinema Focus Hero has zero BackdropFilter, zero tech param row, switcher never plays, and supports 32px backdrop', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final dir = Directory.systemTemp.createTempSync('vela_hero_w5_');
    addTearDown(() {
      PaintingBinding.instance.imageCache.clear();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows mmap handles from ImmutableBuffer.fromFilePath release on GC.
      }
    });
    final posterFile = File(p.join(dir.path, 'poster.png'));
    final backdropBuilder = HeroBackdropBuilder();
    addTearDown(backdropBuilder.clear);
    await tester.runAsync(() async {
      await _writeSolidPng(posterFile, 64, 96, const ui.Color(0xFFFB7299));
      final prebuilt = await backdropBuilder.buildFromFile(posterFile);
      expect(prebuilt, isNotNull);
    });

    final continueItems = _sampleContinueItems();
    final watching = continueItems.first;
    continueItems[0] = WorkspaceContinueCardModel(seriesCanonicalId: watching.seriesCanonicalId,
        title: watching.title, action: watching.action, posterFile: posterFile,
        thumbnailFile: File(p.join(dir.path, 'never-show-frame.jpg')));
    final heroItems = [
      WorkspaceHeroItem(
        seriesCanonicalId: 'h1',
        title: '第一部焦点作品',
        statusText: '第 4 集 · 已看 71%',
        primaryButtonLabel: '继续播放',
        action: continueItems[0].action,
        highResPosterFile: posterFile,
        switcherThumbFile: posterFile,
        gradientPlaceholder: CoverGradientSpec.fromTitle('第一部焦点作品'),
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 'h2',
        title: '第二部切换作品',
        statusText: '待看第 9 集',
        primaryButtonLabel: '开始播放',
        action: continueItems[1].action,
        gradientPlaceholder: CoverGradientSpec.fromTitle('第二部切换作品'),
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 'h3',
        title: '第三部作品',
        statusText: '共 12 集',
        primaryButtonLabel: '继续播放',
        action: continueItems[2].action,
      ),
      WorkspaceHeroItem(
        seriesCanonicalId: 'h4',
        title: '第四部作品',
        statusText: '共 24 集',
        primaryButtonLabel: '继续播放',
        action: continueItems[0].action,
      ),
    ];

    var selectedIndex = 0;
    final playedHero = <String>[];
    final drawerHero = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(fontFamily: 'VelaPrimary', fontFamilyFallback: const ['VelaCjk']),
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceHomeView(
                layoutMode: HomeLayoutMode.cinemaFocus,
                continueItems: continueItems,
                libraryItems: _sampleLibraryItems(),
                heroItems: heroItems,
                selectedHeroIndex: selectedIndex,
                onSelectHeroIndex: (i) => setState(() => selectedIndex = i),
                onPlayHero: (item) => playedHero.add(item.seriesCanonicalId),
                onOpenHeroDrawer: (item) => drawerHero.add(item.seriesCanonicalId),
                onPlayContinue: (_) {},
                onOpenContinueDrawer: (_) {},
                onPlaySeries: (_) {},
                onOpenSeriesDrawer: (_) {},
                heroBackdropBuilder: backdropBuilder,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final heroPoster = tester.widget<Image>(find.byKey(const ValueKey('workspace-hero-poster')));
    expect(heroPoster.fit, BoxFit.contain);
    final previews = tester.widgetList<Image>(find.descendant(
        of: find.byType(WorkspaceContinueCard).first, matching: find.byType(Image)));
    expect(previews.single.fit, BoxFit.cover);
    expect(previews.map((image) {
      final provider = image.image;
      return (provider is ResizeImage
              ? provider.imageProvider as FileImage
              : provider as FileImage)
          .file
          .path;
    }), everyElement(posterFile.path));
    for (var i = 0; i < 20; i++) {
      if (find
          .byKey(const ValueKey<String>('workspace-hero-32px-backdrop'))
          .evaluate()
          .isNotEmpty) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }

    expect(find.byType(BackdropFilter), findsNothing);
    // 32px stretched RawImage rendered when landscape art is missing.
    expect(
      find.byKey(const ValueKey<String>('workspace-hero-32px-backdrop')),
      findsOneWidget,
    );

    final heroTitleWidget = tester.widget<Text>(
      find.byKey(const ValueKey<String>('workspace-hero-title')),
    );
    expect(heroTitleWidget.data, '第一部焦点作品');
    expect(heroTitleWidget.style?.fontSize, 24.0);

    // No technical parameter line in Hero.
    expect(find.textContaining('简中字幕'), findsNothing);
    expect(find.textContaining('弹幕 40%'), findsNothing);
    expect(find.textContaining('超分开启'), findsNothing);

    // Clicking switcher card ONLY switches Hero focus, NEVER triggers playback.
    final firstChip = find.byKey(const ValueKey('workspace-hero-switcher-0'));
    // Tab past the play and details buttons, then the first and second chips.
    for (var i = 0; i < 4; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(selectedIndex, 1);
    expect(playedHero, isEmpty);
    await tester.pumpAndSettle();
    await tester.tap(firstChip);
    await tester.pumpAndSettle();
    final chip = find.byKey(const ValueKey('workspace-hero-switcher-1'));
    expect(find.descendant(of: chip, matching: find.byType(Tooltip)), findsNothing);
    await tester.tap(chip);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byKey(const ValueKey('hero-title-in')), findsOneWidget);
    await tester.pumpAndSettle();
    expect(selectedIndex, 1);
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey<String>('workspace-hero-title')))
          .data,
      '第二部切换作品',
    );
    expect(playedHero, isEmpty);

    for (final key in ['workspace-hero-primary-cta', 'workspace-hero-drawer-button']) {
      final label = find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(Text));
      final style = DefaultTextStyle.of(tester.element(label)).style;
      expect(style.fontFamily, 'VelaPrimary');
      expect(style.fontFamilyFallback, contains('VelaCjk'));
    }

    // Clicking primary CTA triggers playback for newly focused Hero item.
    await tester.tap(find.byKey(const ValueKey<String>('workspace-hero-primary-cta')));
    expect(playedHero, ['h2']);
  });

  testWidgets('Library wall hides progress/episode, hides network tabs in local-only mode, and enforces 6-state click rules', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final items = _sampleLibraryItems();
    var practical = WorkspaceLibraryFilter.all;
    var order = WorkspaceLibrarySort.title;
    var warning = true;
    var resets = 0;
    final seen = <String>{};
    var hasNetwork = false;
    var filter = WorkspaceSourceFilter.all;
    final played = <String>[];
    final drawers = <String>[];
    final retried = <String>[];

    Future<void> pumpLibrary() => tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WorkspaceLibraryView(
                items: WorkspaceLibraryItems(items,
                  showWarning: warning,
                  markVisible: seen.addAll,
                  filter: practical,
                  onFilter: (value) => setState(() => practical = value),
                  dismiss: () => setState(() => warning = false),
                  reset: () async { resets++; },
                ),
                hasNetworkSources: hasNetwork,
                activeFilter: filter,
                onFilterChanged: (f) => setState(() => filter = f),
                sort: order,
                onSortChanged: (value) => setState(() => order = value),
                viewMode: WorkspaceLibraryViewMode.grid,
                onViewModeChanged: (_) {},
                onPlaySeries: (item) => played.add(item.canonicalId),
                onOpenDrawer: (item) => drawers.add(item.canonicalId),
                onRetryUnavailable: (item) => retried.add(item.canonicalId),
              ),
            ),
          ),
        ),
      ),
    );

    await pumpLibrary();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('多部番剧匹配到了同一作品'), findsOneWidget);
    await tester.tap(find.text('重置自动匹配'));
    await tester.pumpAndSettle();
    expect(resets, 0);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(resets, 0);
    await tester.tap(find.text('重置自动匹配'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重新匹配'));
    await tester.pumpAndSettle();
    expect(resets, 1);
    await tester.tap(find.byTooltip('关闭提示'));
    await tester.pumpAndSettle();
    expect(find.textContaining('多部番剧匹配到了同一作品'), findsNothing);
    expect(seen, contains('s-watching'));
    for (final query in ['original title', '別名', '正在追']) {
      await tester.enterText(find.byType(TextField), query);
      await tester.pumpAndSettle();
      expect(find.byType(VelaPosterCard), findsOneWidget);
      expect(find.text('1 / 7'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>(
        'workspace-library-poster-s-watching',
      )), findsOneWidget);
    }
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(find.text('7 部'), findsOneWidget);
    expect(find.text('本地'), findsNothing);
    hasNetwork = true;
    await pumpLibrary();
    await tester.tap(find.text('本地'));
    await tester.pumpAndSettle();
    for (final (next, count) in [
      (WorkspaceLibraryFilter.hideSpecialOnly, 4),
      (WorkspaceLibraryFilter.unmatchedOnly, 3),
      (WorkspaceLibraryFilter.noCoverOnly, 4),
      (WorkspaceLibraryFilter.all, 5),
    ]) {
      await tester.tap(find.text(practical.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(next.label).last);
      await tester.pumpAndSettle();
      expect(find.text('$count / 7'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '別名');
      await tester.pumpAndSettle();
      expect(find.text('1 / 7'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '');
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('全部'));
    await tester.pumpAndSettle();
    hasNetwork = false;
    await pumpLibrary();
    expect(find.text('全部'), findsNothing);
    expect(find.text('本地'), findsNothing);
    expect(find.text('WebDAV'), findsNothing);
    expect(find.text('Emby'), findsNothing);
    expect(find.text('Jellyfin'), findsNothing);

    // Library posters strictly have zero progress bars and zero current episode text.
    expect(
      find.descendant(
        of: find.byType(VelaPosterCard),
        matching: find.byType(LinearProgressIndicator),
      ),
      findsNothing,
    );
    expect(find.text('共 24 集'), findsWidgets);
    expect(find.text('电影 · 2024 · 120 分钟'), findsOneWidget);
    expect(find.textContaining('第 4 集'), findsNothing);

    // Completed series left-click opens drawer, NEVER plays.
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-library-poster-s-done')),
    );
    await tester.pumpAndSettle();
    expect(drawers, ['s-done']);
    expect(played, isEmpty);

    // Watching / upNext / movie / unwatched left-click triggers playback.
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-library-poster-s-watching')),
    );
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-library-poster-s-upnext')),
    );
    expect(played, ['s-watching', 's-upnext']);

    // Unavailable shows clear reason + retry dialog, never calls onPlaySeries.
    await tester.ensureVisible(
      find.byKey(const ValueKey<String>('workspace-library-poster-s-unavail')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('workspace-library-poster-s-unavail')),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('无法开始播放'), findsOneWidget);
    expect(played, ['s-watching', 's-upnext']);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(retried, ['s-unavail']);

    // Enabling network sources surfaces WebDAV / Emby / Jellyfin filters.
    hasNetwork = true;
    await pumpLibrary();
    expect(find.text('WebDAV'), findsOneWidget);
    expect(find.text('Emby'), findsOneWidget);
    expect(find.text('Jellyfin'), findsOneWidget);
    for (final (next, first) in [
      (WorkspaceLibrarySort.lastWatched, 's-watching'),
      (WorkspaceLibrarySort.recentlyAdded, 's-unwatched'),
      (WorkspaceLibrarySort.title, 's-upnext'),
    ]) {
      await tester.tap(find.text(order.label));
      await tester.pumpAndSettle();
      await tester.tap(find.text(next.label).last);
      await tester.pumpAndSettle();
      expect(tester.widget<VelaPosterCard>(find.byType(VelaPosterCard).first).key,
          ValueKey('workspace-library-poster-$first'));
    }
    await tester.tap(find.text('WebDAV'));
    await tester.pumpAndSettle();
    expect(find.text('1 / 7'), findsOneWidget);
    await tester.tap(find.text('全部'));
    await tester.pumpAndSettle();
    for (final width in [420.0, 680.0, 960.0]) {
      await tester.binding.setSurfaceSize(Size(width, 540));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('AppearanceSettingsPane and CommandPalette extensions preserve backward compatibility and dispatch new options', (
    tester,
  ) async {
    final prefs = ValueNotifier(AppearancePreferences.defaults);
    addTearDown(prefs.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: AppearanceSettingsPane(
            preferencesListenable: prefs,
            onAccentChanged: (v) => prefs.value = prefs.value.copyWith(accent: v),
            onOledPureBlackChanged: (v) =>
                prefs.value = prefs.value.copyWith(oledPureBlack: v),
            onBackgroundTextureChanged: (v) =>
                prefs.value = prefs.value.copyWith(backgroundTexture: v),
            onHomeLayoutModeChanged: (v) =>
                prefs.value = prefs.value.copyWith(homeLayoutMode: v),
            onDefaultStartTabChanged: (v) =>
                prefs.value = prefs.value.copyWith(defaultStartTab: v),
            onMinimalHideTopBarChanged: (v) =>
                prefs.value = prefs.value.copyWith(minimalHideTopBar: v),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('影院焦点'));
    expect(prefs.value.homeLayoutMode, HomeLayoutMode.cinemaFocus);
    await tester.tap(find.text('番剧库'));
    expect(prefs.value.defaultStartTab, WorkspaceStartTab.library);

    await tester.ensureVisible(find.text('极简模式隐藏顶栏'));
    await tester.tap(find.text('极简模式隐藏顶栏'));
    expect(prefs.value.minimalHideTopBar, isTrue);

    // Command palette helper + overlay extension.
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final entries = buildShellCommandPaletteEntries(
      controller,
      seriesItems: const [
        WorkspaceCommandPaletteSeries(
          canonicalId: 's-1',
          title: '葬送的芙莉莲',
          subtitle: '共 28 集',
          badge: '本地',
        ),
      ],
      sourceItems: const [
        WorkspaceCommandPaletteSource(
          endpointId: 'src-1',
          displayName: '家庭 Emby',
          subtitle: '在线 · 32 部',
        ),
      ],
    );

    final openedSeries = <String>[];
    final openedSources = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommandPaletteOverlay(
            entries: entries,
            onSelected: (entry) => handleShellCommandPaletteSelected(
              controller: controller,
              entry: entry,
              onOpenControlCenter: (_) {},
              onOpenSeries: openedSeries.add,
              onOpenSource: openedSources.add,
            ),
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '芙莉莲');
    await tester.pump();
    await tester.tap(find.text('番剧 · 葬送的芙莉莲'));
    expect(openedSeries, ['s-1']);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CommandPaletteOverlay(
            entries: const [],
            extraEntries: entries,
            onSelected: (entry) => handleShellCommandPaletteSelected(
              controller: controller,
              entry: entry,
              onOpenControlCenter: (_) {},
              onOpenSeries: openedSeries.add,
              onOpenSource: openedSources.add,
            ),
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), '家庭 Emby');
    await tester.pump();
    await tester.tap(find.text('片源 · 家庭 Emby'));
    expect(openedSources, ['src-1']);
  });

  testWidgets('VelaPosterCard extensions render gradientPlaceholder, badges, and hover more button without firing onTap', (
    tester,
  ) async {
    var tapped = 0;
    var morePressed = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 220,
                child: VelaPosterCard(
                  title: '渐变占位番剧',
                  subtitle: '共 12 集',
                  badgeText: '本地',
                  topRightBadge: '1080p',
                  gradientPlaceholder: CoverGradientSpec.fromTitle('渐变占位番剧'),
                  onTap: () => tapped++,
                  onMorePressed: () => morePressed++,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    expect(
      find.byKey(const ValueKey<String>('recent-cover-placeholder')),
      findsOneWidget,
    );
    expect(find.text('本地'), findsOneWidget);
    expect(find.text('1080p'), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz_rounded), findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.byType(VelaPosterCard)));
    await tester.pump();

    await tester.tap(find.byIcon(Icons.more_horiz_rounded));
    expect(morePressed, 1);
    expect(tapped, 0);
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(tapped, 1);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
    expect(tester.getSemantics(find.byIcon(Icons.more_horiz_rounded)),
        isSemantics(isButton: true, label: '更多操作', hasTapAction: true));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(morePressed, 2);
    expect(tapped, 1);
  });
}
