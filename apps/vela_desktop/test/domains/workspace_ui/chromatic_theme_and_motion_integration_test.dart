import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OpacityLayer, RenderAnimatedOpacity, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show VelaDesktopApp, velaDesktopTheme;
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/index.dart' show VelaNetworkSettingsStore;
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/cinema_curtain_transition.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart' show VelaLeftSlideToast;
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/stream_cover_image.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';
import 'package:vela_desktop/src/ui/workspace/work_source_probe_sheet.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const _light = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.chromaticLight,
  navLayout: WorkspaceNavLayout.topBar,
  homeLayoutMode: HomeLayoutMode.efficiencyGrid,
);
Duration _ms(int value) => Duration(milliseconds: value);
Finder _key(String name) => find.byKey(ValueKey(name));
Finder _inside(Type root, Type child) =>
    find.descendant(of: find.byType(root), matching: find.byType(child));
VelaVisualTokens _theme(WidgetTester tester, Type type) =>
    VelaAppearanceScope.of(tester.element(find.byType(type)));

Widget _host(Widget child, [AppearancePreferences prefs = _light]) =>
    MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(prefs),
        child: Scaffold(body: child),
      ),
    );

Future<void> _size(WidgetTester tester) async {
  await tester.binding.setSurfaceSize(const Size(1280, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
}

Future<({VelaPlayerController player, AppearanceStore store, File file})>
mountChromaticShell(WidgetTester tester) async {
  await _size(tester);
  final platform = tester.binding.platformDispatcher;
  platform.platformBrightnessTestValue = Brightness.light;
  addTearDown(platform.clearPlatformBrightnessTestValue);
  final dir = Directory.systemTemp.createTempSync('vela-integration-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final file = File('${dir.path}/vela_appearance.json');
  final store = AppearanceStore(file: file);
  final shortcuts = ShortcutCoordinator(directory: dir);
  addTearDown(store.dispose);
  addTearDown(shortcuts.dispose);
  final provider = ControlCenterFakeMediaProvider();
  final player = VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: ControlCenterFakePlayerBackend(),
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
    mediaProvider: provider,
    identityResolver: provider,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    settingsStore: AppSettingsStore(persistToDisk: false),
    enableLocalFontProbe: false,
  );
  await tester.runAsync(() async {
    await store.update(_light.copyWith(followSystemBrightness: true));
    await shortcuts.load();
    await player.initialize();
  });
  await tester.pumpWidget(
    VelaDesktopApp(
      controller: player,
      startupArgs: const ['skip'],
      appearanceStore: store,
      shortcutCoordinator: shortcuts,
    ),
  );
  await tester.pump();
  expect(find.byType(VelaShellPage), findsOneWidget);
  return (player: player, store: store, file: file);
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(_ms(3000));
}

Future<void> _escape(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pumpAndSettle();
}

void main() {
  for (final changeDuringPlayback in [false, true]) {
    testWidgets('light navigation paints on return, switch in player=$changeDuringPlayback', (t) async {
      final app = await mountChromaticShell(t);
      Future<void> theme(VelaSurfaceTheme surface) async {
        await t.runAsync(() => app.store.update(_light.copyWith(
          followSystemBrightness: false, surfaceTheme: surface,
          navLayout: changeDuringPlayback ? WorkspaceNavLayout.sidebar : WorkspaceNavLayout.topBar,
        )));
        await t.pump();
        await t.pump(_ms(350));
      }
      void checkHome() {
        final nav = find.byType(WorkspaceNavigationChrome);
        expect(nav, findsOneWidget);
        final fade = find.ancestor(of: nav, matching: find.byType(FadeTransition)).first;
        final render = t.renderObject<RenderAnimatedOpacity>(fade);
        expect(render.opacity.value, 1);
        expect((render.debugLayer as OpacityLayer?)?.alpha, 255,
            reason: 'The navigation must composite fully, even if the last frame was skipped');
        expect(_key(changeDuringPlayback ? 'workspace-sidebar-search' :
            'workspace-top-bar-search-trigger').hitTestable(), findsOneWidget);
      }
      await theme(changeDuringPlayback ? VelaSurfaceTheme.oledBlack : VelaSurfaceTheme.chromaticLight);
      checkHome();
      for (final frames in [[160], [65, 95]]) {
        await t.runAsync(() => app.player.openMediaItem(
          const MediaItem(id: 'demo', providerId: 'fake', kind: MediaSourceKind.localFile,
              displayTitle: 'One', locator: 'one.mkv'), showToast: false));
        await t.pump();
        await t.pump(_ms(115));
        await t.pump(_ms(150));
        expect(find.byType(WorkspaceNavigationChrome), findsNothing);
        if (changeDuringPlayback) await theme(VelaSurfaceTheme.chromaticLight);
        await t.runAsync(() => app.player.closeCurrentMedia());
        await t.pump();
        for (final ms in frames) {
          await t.pump(_ms(ms));
        }
        await t.pump();
        checkHome();
      }
      await _unmount(t);
    });
  }

  testWidgets('scope chips and simple dialogs follow the local darkroom override', (tester) async {
    await _size(tester);
    for (final playing in [false, true, false]) {
      for (final scope in [true, false]) {
        await tester.pumpWidget(MaterialApp(
          theme: velaDesktopTheme(),
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(_light),
            child: VelaDarkroomOverride(
              active: playing,
              child: scope
                  ? const DanmakuScopeDialog(title: 'Season', special: false)
                  : Builder(builder: (context) => workspaceSimpleDialog(
                      context, const SimpleDialog(children: [Icon(Icons.movie_outlined)]),
                    )),
            ),
          ),
        ));
        await tester.pumpAndSettle();
        final child = scope ? find.byType(ChoiceChip) : find.byIcon(Icons.movie_outlined);
        expect(child, findsNWidgets(scope ? 2 : 1));
        final context = tester.element(child.first);
        final theme = Theme.of(context);
        final tokens = VelaAppearanceScope.of(context);
        expect(tokens.isLight, !playing);
        expect(theme.brightness, playing ? Brightness.dark : Brightness.light);
        expect(theme.colorScheme.surfaceContainerLow, tokens.controlFillColor);
        expect(theme.chipTheme.backgroundColor, tokens.controlFillColor);
        expect(theme.chipTheme.selectedColor, tokens.statusBg(tokens.accentColor));
        expect(theme.iconTheme.color, tokens.iconSecondaryColor);
      }
    }
  });

  testWidgets('default network startup recovers and failed cover retries stay bounded', (tester) async {
    final dir = Directory.systemTemp.createTempSync('vela-network-startup-');
    final original = VelaNetworkSettingsStore.instance;
    final network = VelaNetworkSettingsStore.instance =
        VelaNetworkSettingsStore(filePath: '${dir.path}/missing.json');
    var changes = 0, attempts = 0, failures = 0;
    void changed() => changes++;
    network.listenable.addListener(changed);
    addTearDown(() {
      StreamCoverImage.resolveForTesting = null;
      StreamCoverImage.nowForTesting = null;
      VelaNetworkSettingsStore.instance = original;
      network.listenable.removeListener(changed);
      dir.deleteSync(recursive: true);
    });
    StreamCoverImage.nowForTesting = tester.binding.clock.now;
    StreamCoverImage.resolveForTesting = (url, reader) {
      attempts++;
      if (attempts == 1) throw const FileSystemException('read failed');
      return Future.error(const FileSystemException('async read failed'));
    };
    Future<void> show(bool visible) async {
      await tester.pumpWidget(_host(TickerMode(
        enabled: visible,
        child: StreamCoverImage(
          url: 'https://lain.bgm.tv/pic/cover/l/startup.jpg',
          onFailure: () => failures++,
          placeholder: const Text('Fallback title'),
        ),
      )));
      await tester.pump();
    }
    expect(network.loading, isTrue);
    await show(true);
    expect(network.loading, isFalse);
    expect(changes, 0);
    expect((attempts, failures), (1, 1));
    expect(find.text('Fallback title'), findsOneWidget);
    await tester.pump(const Duration(seconds: 14));
    await show(true);
    expect(attempts, 1);
    await show(false);
    await tester.pump(const Duration(seconds: 2));
    await show(false);
    expect(attempts, 1);
    await show(true);
    expect((attempts, failures), (2, 2));
    await tester.pump(const Duration(seconds: 14));
    expect((attempts, failures), (2, 2));
    await tester.pump(const Duration(seconds: 1));
    expect((attempts, failures), (3, 3)); // No parent rebuild needed.
    await show(true);
    expect((attempts, failures), (3, 3));
    await tester.pump(const Duration(minutes: 1));
    expect((attempts, failures), (3, 3));
    expect(tester.binding.transientCallbackCount, 0);
    await show(false);
    await show(true);
    expect((attempts, failures), (4, 4)); // A new visit can recover.
    await show(false);
    await tester.pump(const Duration(seconds: 10));
    await show(true);
    expect(attempts, 4);
    await tester.pump(const Duration(seconds: 5));
    expect((attempts, failures), (5, 5));
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('visible cover recovers without rebuilding and cancels obsolete retries', (tester) async {
    final file = File('recovered-cover.png');
    final image = FileImage(file);
    final cache = PaintingBinding.instance.imageCache;
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const Color(0xff00ff00), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final frame = ImageInfo(image: picture.toImageSync(2, 3));
    picture.dispose();
    cache.putIfAbsent(image, () => OneFrameImageStreamCompleter(Future.value(frame)));
    addTearDown(() {
      cache.evict(image);
      StreamCoverImage.resolveForTesting = null;
      StreamCoverImage.nowForTesting = null;
    });
    final requests = <String>[];
    StreamCoverImage.nowForTesting = tester.binding.clock.now;
    StreamCoverImage.resolveForTesting = (url, _) async {
      requests.add(Uri.parse(url).path);
      return requests.length == 3 ? file : null;
    };
    Future<void> show(String path) async {
      await tester.pumpWidget(_host(StreamCoverImage(
        url: 'https://example.org/$path',
        cacheWidth: null,
      )));
      await tester.pump();
    }
    await show('old');
    await tester.pump(const Duration(seconds: 5));
    await show('new');
    await tester.pump(const Duration(seconds: 14));
    expect(requests, ['/old', '/new']);
    expect(_key('cover-image-error'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(tester.widget<RawImage>(find.byType(RawImage)).image?.height, 3);
    await tester.pump(const Duration(minutes: 1));
    expect(requests, ['/old', '/new', '/new']);
    await show('unmounted');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 16));
    expect(requests.length, 4);
  });

  testWidgets('probe dialog inherits the live workspace palette on every open', (tester) async {
    final app = await mountChromaticShell(tester);
    await tester.tap(_key('workspace-tab-underline-discovery'));
    await tester.pump();
    final workspace = _key('stream-workspace-discovery');
    tester.widget<StreamWorkspace>(workspace).controller!.openSubject(
      const BangumiSubjectCandidate(id: 0, name: 'Local', nameCn: ''),
    );
    await tester.pumpAndSettle();
    for (final theme in VelaSurfaceTheme.values) {
      final light = theme == VelaSurfaceTheme.chromaticDark;
      tester.binding.platformDispatcher.platformBrightnessTestValue =
          theme == VelaSurfaceTheme.chromaticLight ? Brightness.dark : Brightness.light;
      await tester.runAsync(() => app.store.update(_light.copyWith(
        surfaceTheme: theme, followSystemBrightness: true,
      )));
      await tester.pumpAndSettle();
      final button = _key('work-detail-open-source-probe');
      final tokens = VelaAppearanceScope.of(tester.element(button));
      expect(tokens.isLight, light);
      expect(tokens.oledPureBlack, theme == VelaSurfaceTheme.oledBlack);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(_theme(tester, WorkSourceProbeSheet), same(tokens));
      final sheet = tester.widget<Container>(_key('work-source-probe-sheet'));
      expect((sheet.decoration as BoxDecoration).color, tokens.overlaySurfaceColor);
      final header = find.descendant(of: find.byType(WorkSourceProbeSheet), matching: find.text('播放来源'));
      expect(tester.widget<Text>(header).style!.color, tokens.textPrimaryColor);
      final route = tester.widget<TextButton>(_key('probe-route-toggle'));
      expect(route.style!.foregroundColor!.resolve({}), light ? tokens.accentTextColor : tokens.accentColor);
      await _escape(tester);
    }
    await _unmount(tester);
  });

  testWidgets(
    'workspace and open settings switch in one frame without writing preferences',
    (tester) async {
      final app = await mountChromaticShell(tester);
      await tester.tap(_key('workspace-top-bar-settings-button'));
      await tester.pumpAndSettle();
      for (final oled in [false, true]) {
        if (oled) await tester.runAsync(() => app.store.setOledPureBlack(true));
        final saved = app.store.preferences;
        expect(saved.followSystemBrightness, isTrue);
        final bytes = app.file.readAsBytesSync();
        app.file.setLastModifiedSync(DateTime.utc(2001));
        final modified = app.file.lastModifiedSync();
        for (final brightness in [Brightness.light, Brightness.dark, Brightness.light]) {
          tester.binding.platformDispatcher.platformBrightnessTestValue = brightness;
          await tester.pump();
          for (final type in [WorkspaceTopBar, ControlCenterOverlay, ControlCenterSearchBar]) {
            final tokens = _theme(tester, type);
            expect(tokens.isLight, !oled && brightness == Brightness.light);
            expect(tokens.oledPureBlack, oled);
          }
        }
        await tester.pumpAndSettle();
        expect(app.store.preferences, same(saved));
        expect(app.file.readAsBytesSync(), bytes);
        expect(app.file.lastModifiedSync(), modified);
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'playing toast and search lock to darkroom while global overlays follow live theme',
    (tester) async {
      final app = await mountChromaticShell(tester);
      await tester.runAsync(
        () => app.player.openMediaItem(
          const MediaItem(id: 'demo', providerId: 'fake', kind: MediaSourceKind.localFile,
              displayTitle: 'One', locator: 'one.mkv'),
          showToast: false,
        ),
      );
      await tester.pump();
      await tester.pump(_ms(110));
      await tester.pump(_ms(150));
      await tester.tap(_key('osd-settings'));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      app.player.pushToast('Playback notice');
      app.player.openManualDanmakuSearch();
      await tester.pump();
      await tester.pump(_ms(300));
      for (final oled in [false, true, false]) {
        await tester.runAsync(
          () => app.store.update(
            _light.copyWith(
              surfaceTheme: oled
                  ? VelaSurfaceTheme.oledBlack
                  : VelaSurfaceTheme.chromaticLight,
            ),
          ),
        );
        await tester.pump();
        expect(app.player.mediaVisible, isTrue);
        for (final type in [
          ControlCenterOverlay,
          ControlCenterSearchBar,
          CommandPaletteOverlay,
        ]) {
          final tokens = _theme(tester, type);
          expect(tokens.isLight, !oled);
          expect(tokens.oledPureBlack, oled);
        }
        final input = _inside(CommandPaletteOverlay, TextField);
        expect(
          tester.widget<TextField>(input).style!.color,
          _theme(tester, CommandPaletteOverlay).textPrimaryColor,
        );
        for (final type in [VelaLeftSlideToast, DanmakuSearchDialog]) {
          final tokens = _theme(tester, type);
          expect(tokens.isLight, isFalse);
          expect(tokens.oledPureBlack, oled);
        }
        for (final title in ['Playback notice', '搜索并绑定弹幕']) {
          final element = tester.element(find.text(title));
          final local = VelaAppearanceScope.of(element);
          expect(local.isLight, isFalse);
          expect(local.oledPureBlack, oled);
          final card = find.ancestor(of: find.text(title), matching: find.byWidgetPredicate(
            (w) => w is Container && w.decoration is BoxDecoration &&
              (w.decoration! as BoxDecoration).color == local.overlaySurfaceColor,
          )).first;
          final surface = tester.widget<Container>(card).decoration! as BoxDecoration;
          expect(surface.boxShadow, isNull);
          expect(surface.border, local.overlayBorder);
          expect((element.widget as Text).style!.color, local.textPrimaryColor);
        }
      }
      await _unmount(tester);
    },
  );

  testWidgets(
    'four rail groups and Escape ownership through shell focus restoration',
    (tester) async {
      await mountChromaticShell(tester);
      final shellFocus = FocusManager.instance.primaryFocus!;
      await tester.tap(_key('workspace-top-bar-settings-button'));
      await tester.pumpAndSettle();
      const sections = [
        'playback', 'startup', 'appearance', 'video', 'enhancement', 'audio', 'subtitles',
        'danmaku', 'shortcuts', 'library', 'network', 'updatesAndDiagnostics', 'about',
      ];
      expect(ControlCenterSection.values.map((s) => s.name), sections);
      final rows = <Rect>[];
      for (final section in sections) {
        final nav = _key('control-center-nav-$section');
        expect(nav.hitTestable(), findsOneWidget);
        rows.add(tester.getRect(nav));
      }
      final dividers = find.descendant(
        of: find.byType(ControlCenterSearchBar),
        matching: find.byWidgetPredicate(
          (w) => w is Divider && w.thickness == 1,
        ),
      );
      expect(dividers, findsNWidgets(3));
      for (final (n, split) in [3, 8, 11].indexed) {
        expect(
          tester.getCenter(dividers.at(n)).dy,
          inExclusiveRange(rows[split - 1].bottom, rows[split].top),
        );
      }
      await tester.tap(_key('control-center-nav-shortcuts'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('搜索设置'));
      await tester.pumpAndSettle();
      final search = _key('control-center-search');
      await tester.enterText(search, 'dan');
      await tester.pump();
      final field = tester.widget<TextField>(search);
      final slot = find.byKey(ValueKey((ShortcutAction.values.first, false)));
      await tester.ensureVisible(slot);
      await tester.tap(slot);
      await tester.pumpAndSettle();
      expect(find.textContaining('Esc 取消'), findsOneWidget);
      await _escape(tester);
      expect(find.textContaining('Esc 取消'), findsNothing);
      expect(field.controller!.text, 'dan');
      await tester.showKeyboard(search);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'dan',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange(start: 0, end: 3),
        ),
      );
      await tester.pump();
      await _escape(tester);
      expect(field.focusNode!.hasFocus, isTrue);
      expect(field.controller!.text, 'dan');
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '弹',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      await tester.pump();
      await _escape(tester);
      expect(field.controller!.text, isEmpty);
      expect(search, findsNothing);
      expect(
        FocusManager.instance.primaryFocus?.debugLabel,
        'control-center-overlay',
      );
      await _escape(tester);
      expect(find.byType(ControlCenterOverlay), findsNothing);
      expect(FocusManager.instance.primaryFocus, same(shellFocus));
      await _unmount(tester);
    },
  );

  testWidgets(
    'all 18 surfaces and accents paint a floating capsule and efficiency grid',
    (tester) async {
      await _size(tester);
      final action = SeriesPlaybackActionResolver.resolve(
        resolvedSeriesId: 'sample',
        episodes: const [],
        sources: const [],
        selection: SourceSelectionPolicy(
          identity: IdentityResolutionEngine(const []),
        ),
      );
      Widget home({bool empty = false}) => WorkspaceHomeView(
        layoutMode: HomeLayoutMode.efficiencyGrid,
        backgroundTexture: HomeBackgroundTexture.precisionGrid,
        continueItems: const [],
        libraryItems: [
          if (!empty)
            WorkspaceSeriesCardModel(
              canonicalId: 'sample',
              title: 'Series',
              action: action,
              episodeCount: 1,
            ),
        ],
        onPlayContinue: (_) {},
        onOpenContinueDrawer: (_) {},
        onPlaySeries: (_) {},
        onOpenSeriesDrawer: (_) {},
      );
      expect(VelaAccentPalette.values, hasLength(6));
      expect(VelaSurfaceTheme.values, hasLength(3));
      for (final accent in VelaAccentPalette.values) {
        for (final surface in VelaSurfaceTheme.values) {
          final prefs = _light.copyWith(accent: accent, surfaceTheme: surface);
          final tokens = VelaVisualTokens.fromPreferences(prefs);
          await tester.pumpWidget(
            _host(
              Column(
                children: [
                  WorkspaceTopBar(
                    activeTab: WorkspaceTab.home,
                    onTabSelected: (_) {},
                    onOpenSettings: () {},
                    onSearchTap: () {},
                  ),
                  Expanded(child: home()),
                ],
              ),
              prefs,
            ),
          );
          await tester.pumpAndSettle();
          final pill = _inside(WorkspaceTopBar, WorkspacePill);
          final decoration =
              tester.widget<WorkspacePill>(pill).decoration as BoxDecoration;
          expect(
            decoration.border!.top.color,
            Color(accent.primaryArgb).withValues(alpha: .34),
          );
          final capsule = find.ancestor(
            of: pill,
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.decoration ==
                      tokens.glassRimDecoration(BorderRadius.circular(18)),
            ),
          );
          expect(tester.getRect(capsule).top, 4);
          expect(tester.getSize(capsule).height, 34);
          expect(_key('workspace-home-poster-sample'), findsOneWidget);
          final matrix = _key('empty-stage-precision-grid');
          expect(matrix, tokens.oledPureBlack ? findsNothing : findsOneWidget);
          expect(_key('cinema-film-grain'), findsNothing);
          if (tokens.isLight) {
            final state = tester.state<HomeMatrixBackgroundState>(
              find.byType(HomeMatrixBackground),
            );
            expect(state.staticRowPainterCount, greaterThan(0));
            final boundary = tester.renderObject<RenderRepaintBoundary>(matrix);
            final image = boundary.toImageSync();
            final rgba = await tester.runAsync(
              () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
            );
            image.dispose();
            // Light precisionGrid lowers glyph ink to ~0.009 (~alpha 2) with a
            // soft vertical fade so the texture stays barely perceptible.
            final counts = List.filled(256, 0);
            for (var i = 3; i < rgba!.lengthInBytes; i += 4) {
              final alpha = rgba.getUint8(i);
              if (alpha != 0) counts[alpha]++;
            }
            expect(counts.skip(1).take(5).any((n) => n > 0), isTrue);
            expect(counts.skip(7).every((n) => n == 0), isTrue);
          }
          await tester.pumpWidget(_host(home(empty: true), prefs));
          expect(find.byType(WorkspaceStarOrbitEmptyState), findsOneWidget);
          final headline = tester.widget<Text>(find.text('拖入本地视频，即刻开始播放'));
          final caption = tester.widget<Text>(
            find.textContaining('播放时可拖入字幕或弹幕'),
          );
          expect(headline.style!.color, tokens.textPrimaryColor);
          expect(caption.style!.color, tokens.textSecondaryColor);
          expect(headline.style!.color, isNot(caption.style!.color));
        }
      }
    },
  );

  testWidgets(
    'light curtain gates playback and home at 110 and 140 ms and releases on abort',
    (tester) async {
      final opening = ValueNotifier(const MediaOpeningState());
      final visible = ValueNotifier(false);
      final playback = ValueNotifier(const PlaybackState());
      final opacity = ProxyAnimation(kAlwaysCompleteAnimation);
      addTearDown(opening.dispose);
      addTearDown(visible.dispose);
      addTearDown(playback.dispose);
      await tester.pumpWidget(
        _host(
          CinemaCurtainTransition(
            workspaceOpacity: opacity,
            mediaVisible: false,
            mediaVisibleListenable: visible,
            openingMediaNotifier: opening,
            playbackStateListenable: playback,
            homeBuilder: (_) => const Text('home'),
            playbackBuilder: (_) => const Text('playback'),
          ),
        ),
      );
      final state = tester.state<CinemaCurtainTransitionState>(
        find.byType(CinemaCurtainTransition),
      );
      final scrim = _key('cinema-curtain-scrim');
      const curtain = Color(0xff0a0b0f);
      Future<void> begin(int ms) async {
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        await tester.pump(_ms(ms));
      }

      void home() {
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(opacity.value, 1);
        expect(find.text('home'), findsOneWidget);
        expect(find.text('playback'), findsNothing);
        expect(scrim, findsNothing);
        expect(tester.binding.transientCallbackCount, 0);
      }

      await begin(109);
      expect(state.phase, CinemaCurtainPhase.dimmingToBlack);
      expect(find.text('playback'), findsNothing);
      await tester.pump(_ms(1));
      expect(state.phase, CinemaCurtainPhase.curtainHolding);
      expect(tester.widget<ColoredBox>(scrim).color, curtain);
      expect(state.curtainOpacity, 1);
      expect(opacity.value, 0);
      visible.value = true;
      opening.value = const MediaOpeningState();
      await tester.pump();
      expect(find.text('playback'), findsOneWidget);
      expect(state.phase, CinemaCurtainPhase.curtainHolding);
      playback.value = const PlaybackState(status: PlaybackStatus.playing);
      await tester.pump();
      await tester.pump(_ms(140));
      expect(state.phase, CinemaCurtainPhase.idlePlayback);
      visible.value = false;
      await tester.pump();
      expect(state.phase, CinemaCurtainPhase.returningHome);
      expect(
        tester.widget<ColoredBox>(_key('cinema-curtain-return-backdrop')).color,
        curtain,
      );
      expect(find.text('home'), findsOneWidget);
      expect(opacity.value, 0);
      await tester.pump(_ms(139));
      expect(state.phase, CinemaCurtainPhase.returningHome);
      await tester.pump(_ms(1));
      home();

      await begin(45);
      opening.value = const MediaOpeningState();
      await tester.pump();
      home();

      await begin(110);
      visible.value = true;
      await tester.pump();
      expect(find.text('playback'), findsOneWidget);
      playback.value = const PlaybackState(status: PlaybackStatus.error);
      visible.value = false;
      await tester.pump();
      expect(find.text('playback'), findsNothing);
      expect(state.phase, CinemaCurtainPhase.curtainHolding);
      opening.value = const MediaOpeningState();
      await tester.pump();
      home();

      await begin(110);
      await tester.pump(_ms(1499));
      expect(state.phase, CinemaCurtainPhase.curtainHolding);
      await tester.pump(_ms(1));
      home();
      playback.value = const PlaybackState(status: PlaybackStatus.idle);
      await tester.pump();
      home();

      // Even a ready backend cannot skip the opaque frame.
      opening.value = const MediaOpeningState();
      await begin(15);
      visible.value = true;
      playback.value = const PlaybackState(status: PlaybackStatus.paused);
      opening.value = const MediaOpeningState();
      await tester.pump(_ms(94));
      expect(find.text('playback'), findsNothing);
      await tester.pump(_ms(1));
      expect(tester.widget<ColoredBox>(scrim).color, curtain);
      expect(state.curtainOpacity, 1);
      expect(find.text('playback'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(state.phase, CinemaCurtainPhase.idlePlayback);
    },
  );

  testWidgets(
    'source segment spring crosses the strip and can reverse mid-flight',
    (tester) async {
      var selected = WorkspaceSourcesSegment.online;
      await tester.pumpWidget(
        _host(
          Center(
            child: StatefulBuilder(
              builder: (context, setState) => SourcesSegmentStrip(
                segment: selected,
                onSelectSegment: (value) => setState(() => selected = value),
              ),
            ),
          ),
        ),
      );
      final pill = _inside(SourcesSegmentStrip, WorkspacePill);
      final slide = find.descendant(
        of: pill,
        matching: find.byType(AnimatedBuilder),
      );
      double position() =>
          (tester.widget<AnimatedBuilder>(slide.first).listenable
                  as Animation<double>)
              .value;
      final online = _key('workspace-sources-segment-online');
      final local = _key('workspace-sources-segment-local');
      expect(position(), -1);
      await tester.tap(local);
      await tester.pump();
      expect(selected, WorkspaceSourcesSegment.local);
      await tester.pump(_ms(40));
      expect(position(), inExclusiveRange(-1, 1));
      await tester.tap(online);
      await tester.pumpAndSettle();
      expect(position(), -1);
      await tester.tap(local);
      await tester.pumpAndSettle();
      expect(position(), 1);
      expect(tester.binding.transientCallbackCount, 0);
    },
  );
}
