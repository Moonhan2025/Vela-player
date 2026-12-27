import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show VelaDesktopApp;
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/cinema_curtain_transition.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/vela_brand_mark.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart' show VelaLeftSlideToast;
import 'package:vela_desktop/src/ui/workspace/workspace_models.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_sidebar.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_top_bar.dart';

import '../../control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const _light = AppearancePreferences(
  surfaceTheme: VelaSurfaceTheme.chromaticLight,
  accent: VelaAccentPalette.indigoViolet,
  qualityTier: VisualQualityTier.cinema,
);
VelaVisualTokens _tokens(AppearancePreferences prefs) => VelaVisualTokens.fromPreferences(prefs);

Duration _ms(int value) => Duration(milliseconds: value);

class _PendingCover extends FileImage {
  _PendingCover(this.onResolve) : super(File('pending.png'));

  final VoidCallback onResolve;

  @override
  Future<FileImage> obtainKey(ImageConfiguration configuration) {
    onResolve();
    // Hold the request at resolution so the test counts attempts without I/O.
    return Completer<FileImage>().future;
  }
}

Widget _surface(Widget child, {AppearancePreferences prefs = _light}) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: _tokens(prefs),
    child: Scaffold(body: child),
  ),
);

void main() {
  testWidgets('light brand keeps a white stream over a blue sail', (tester) async {
    for (final size in [76.0, 28.0]) {
      await tester.pumpWidget(
        _surface(
          Center(
            child: VelaBrandMark(
              size: size,
              floating: size == 28,
              showAmbientGlow: size == 76,
            ),
          ),
        ),
      );
      final mark = find.descendant(
        of: find.byType(VelaBrandMark),
        matching: find.byType(CustomPaint),
      );
      final painter = tester.widget<CustomPaint>(mark).painter!;
      final recorder = ui.PictureRecorder();
      painter.paint(Canvas(recorder)..scale(2), Size.square(size));
      final picture = recorder.endRecording();
      final width = (size * 2).round();
      final pixels = await tester.runAsync(() async {
        final image = await picture.toImage(width, width);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        image.dispose();
        return bytes!;
      });
      picture.dispose();
      int offset(double y) => ((width * y).floor() * width + width ~/ 2) * 4;
      final stream = offset(.49);
      final sail = offset(.55);
      expect(pixels!.getUint8(stream), greaterThan(220));
      expect(pixels.getUint8(sail + 2), greaterThan(pixels.getUint8(sail) + 30));
      expect(pixels.getUint8(stream), greaterThan(pixels.getUint8(sail) + 30));
    }
  });

  test('cinema mist projects all hues and neutral seeds into the safe gamut', () {
    final seeds = [
      0xff000000,
      0xffffffff,
      0xff808080,
      0x00000000,
      for (var h = 0; h < 360; h++) OklchColor(.65, .16, h.toDouble()).toArgb(),
    ];
    for (final light in [true, false]) {
      for (final seed in seeds) {
        for (var i = 0; i < 4; i++) {
          final colors = projectCinemaMistColors(
            seedArgb: seed,
            isLight: light,
            accentArgb: VelaAccentPalette.values[seed % 6].primaryArgb,
            tabIndex: i,
          );
          expect(colors, hasLength(3));
          for (final argb in colors) {
            final color = OklchColor.fromArgb(argb);
            expect(color.alpha, 255);
            if (light) {
              expect(color.l, inInclusiveRange(.950, .975));
              expect(color.c, inInclusiveRange(.011, .022));
            } else {
              expect(color.l, lessThan(.4));
              expect(color.c, lessThan(.12));
            }
          }
        }
      }
    }
  });

  test('all themes have readable badges, opaque masks and a one-pixel rim', () {
    for (final theme in VelaSurfaceTheme.values) {
      for (final accent in VelaAccentPalette.values) {
        final t = _tokens(_light.copyWith(surfaceTheme: theme, accent: accent));
        expect(t.stageMaskColor.a, 1);
        expect(t.ambientColors.length, t.oledPureBlack ? 0 : 3);
        expect(t.glassRimDecoration(VelaVisualTokensFlutterX.cardRadius).border!.top.width, 1);
        if (t.isLight) {
          expect(t.overlaySurfaceColor.a, lessThan(1));
          expect(t.overlaySurfaceColor.computeLuminance(), greaterThan(.8));
          expect(t.canvasColor, const Color(0xfff7f8fa));
          expect(t.sidebarSurfaceColor, const Color(0xfffcfcfd));
          expect(t.surfaceColor, const Color(0xffffffff));
          expect(t.overlaySurfaceColor, t.surfaceColor.withValues(alpha: .96));
          expect(t.cardSurfaceColor, const Color(0xffffffff));
          expect(t.insetSurfaceColor, const Color(0xfff2f3f6));
          expect(t.navigationHighlight, isNull);
        } else {
          expect(
            t.sidebarSurfaceColor,
            t.oledPureBlack ? const Color(0xff000000) : const Color(0xff151821),
          );
        }
        for (final seed in [Colors.black, Colors.white, ...Colors.primaries, t.accentColor]) {
          final badge = t.statusColors(seed);
          if (t.isLight) {
            final popover = Color.alphaBlend(t.overlaySurfaceColor, Colors.black);
            expect(
              wcagContrastRatio(badge.fg.toARGB32(), popover.toARGB32()),
              greaterThanOrEqualTo(4.5),
            );
          }
          expect(badge.bg.a, 1);
          expect(badge.fg.a, 1);
          expect(
            wcagContrastRatio(badge.fg.toARGB32(), badge.bg.toARGB32()),
            greaterThanOrEqualTo(4.5),
          );
        }
      }
    }
  });

  testWidgets('live brightness respects explicit OLED and motion precedence', (tester) async {
    late VelaVisualTokens current;
    for (final system in Brightness.values) {
      for (final theme in VelaSurfaceTheme.values) {
        for (final follow in [true, false]) {
          final prefs = _light.copyWith(surfaceTheme: theme, followSystemBrightness: follow);
          final before = prefs.toJson();
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(platformBrightness: system),
              child: Builder(
                builder: (context) {
                  current = resolveLiveVelaVisualTokens(
                    context,
                    prefs,
                    runtimePreferences: const AppRuntimePreferences(lowMemoryMode: true),
                  );
                  expect(
                    resolveLiveVelaVisualTokens(
                      context,
                      prefs,
                      runtimePreferences: const AppRuntimePreferences(lowMemoryMode: true),
                      effectiveReduceMotion: false,
                    ).reduceMotion,
                    isFalse,
                  );
                  return const SizedBox();
                },
              ),
            ),
          );
          expect(
            current.isLight,
            !prefs.oledPureBlack &&
                (follow ? system == Brightness.light : theme == VelaSurfaceTheme.chromaticLight),
          );
          expect(current.oledPureBlack, prefs.oledPureBlack);
          expect(current.reduceMotion, isTrue);
          expect(prefs.toJson(), before);
        }
      }
    }
  });

  testWidgets('darkroom is local, reversible and preserves accents and policy', (tester) async {
    for (final theme in VelaSurfaceTheme.values) {
      final original = _tokens(_light.copyWith(surfaceTheme: theme, reduceMotion: true));
      for (final active in [false, true, false]) {
        late VelaVisualTokens inside;
        await tester.pumpWidget(
          VelaAppearanceScope(
            tokens: original,
            child: VelaDarkroomOverride(
              active: active,
              child: Builder(
                builder: (context) {
                  inside = VelaAppearanceScope.of(context);
                  return const SizedBox();
                },
              ),
            ),
          ),
        );
        if (active && original.isLight) {
          expect(inside.isLight, isFalse);
          expect(inside.oledPureBlack, isFalse);
          expect(inside.accentArgb, original.accentArgb);
          expect(inside.accentSoftArgb, original.accentSoftArgb);
          expect(inside.reduceMotion, isTrue);
          expect(inside.qualityTier, original.qualityTier);
          expect(inside.stageMaskColor, _tokens(AppearancePreferences.defaults).stageMaskColor);
        } else {
          expect(inside, same(original));
        }
      }
    }
  });

  testWidgets('only cinema retargets with a clock, hiding it stops immediately', (tester) async {
    final controller = ChromaticAmbientController();
    addTearDown(controller.dispose);
    Future<void> mount(AppearancePreferences prefs, {bool visible = false}) => tester.pumpWidget(
      ChromaticAmbientScope(
        controller: controller,
        child: ChromaticMistBackground(
          tokens: _tokens(prefs),
          controller: controller,
          mediaVisible: visible,
        ),
      ),
    );
    int tickers() => tester.binding.transientCallbackCount;
    for (final prefs in [
      AppearancePreferences.defaults,
      _light.copyWith(reduceMotion: true),
      _light.copyWith(qualityTier: VisualQualityTier.lite),
    ]) {
      await mount(prefs);
      controller.setActiveTab((controller.activeTabIndex + 1) % 4);
      await tester.pump();
      expect(tickers(), 0);
    }
    await mount(_light);
    await tester.pumpAndSettle();
    // Light mist skips grain speckles completely; dark mist retains subtle grain.
    expect(find.byType(CustomPaint), findsNothing);
    controller.setActiveTab(1);
    await tester.pump();
    await tester.pump(_ms(80));
    expect(tickers(), 1);
    controller.setCoverSource(sourceId: 'a', fallbackColor: Colors.green);
    controller.setCoverSource(sourceId: 'b', fallbackColor: Colors.red);
    controller.clearCoverSource('a');
    expect(controller.coverSourceId, 'b');
    expect(controller.seedArgb, Colors.red.toARGB32());
    await tester.pump();
    await tester.pump(_ms(450));
    expect(tickers(), 0);
    controller.setLegacyAmbientTint(Colors.blue.toARGB32());
    controller.clearCoverSource('b');
    expect(controller.seedArgb, Colors.blue.toARGB32());
    await tester.pump();
    await tester.pump(_ms(40));
    expect(tickers(), 1);
    await mount(_light, visible: true);
    expect(find.byType(CustomPaint), findsNothing);
    expect(find.byType(SizedBox), findsOneWidget);
    expect(tickers(), 0);
    await mount(_light.copyWith(oledPureBlack: true));
    expect(find.byType(CustomPaint), findsNothing);
    expect(find.byType(SizedBox), findsOneWidget);
    expect(tickers(), 0);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('balanced detail unifies the three pools without a clock or home sampling', (
    tester,
  ) async {
    final source = ChromaticAmbientController();
    addTearDown(source.dispose);
    var resolutions = 0;
    final cover = _PendingCover(() => resolutions++);
    const violet = Color(0xff9348c2);
    const balanced = AppearancePreferences(qualityTier: VisualQualityTier.balanced);
    Future<void> mount(AppearancePreferences prefs, {bool allow = true}) => tester.pumpWidget(
      ChromaticAmbientScope(
        controller: source,
        child: ChromaticMistBackground(tokens: _tokens(prefs), allowCoverTint: allow),
      ),
    );
    List<int> colors() => [
      for (final box in tester.widgetList<DecoratedBox>(find.byType(DecoratedBox)))
        if ((box.decoration as BoxDecoration).gradient case RadialGradient gradient)
          gradient.colors.first.withAlpha(255).toARGB32(),
    ];
    for (final theme in [VelaSurfaceTheme.chromaticLight, VelaSurfaceTheme.chromaticDark]) {
      final prefs = balanced.copyWith(surfaceTheme: theme);
      await mount(prefs);
      final base = _tokens(prefs).ambientBlobColors;
      source.setCoverSource(sourceId: 'home', imageProvider: cover, fallbackColor: violet);
      await tester.pump(_ms(300));
      expect(colors(), base);
      expect(resolutions, 0);
      source.setCoverSource(sourceId: 'detail:work', imageProvider: cover, fallbackColor: violet);
      await tester.pump();
      await tester.pump(_ms(300));
      expect(resolutions, 1);
      resolutions = 0;
      expect(colors(), hasLength(3));
      final hue = OklchColor.fromArgb(violet.toARGB32()).h;
      for (final argb in colors()) {
        final color = OklchColor.fromArgb(argb);
        expect(((color.h - hue + 180) % 360 - 180).abs(), lessThan(22));
        if (theme == VelaSurfaceTheme.chromaticLight) {
          expect(color.l, inInclusiveRange(.950, .975));
          expect(color.c, inInclusiveRange(.011, .022));
        }
      }
      source.setCoverSource(sourceId: 'detail:next', fallbackColor: Colors.orange);
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 0);
      await mount(prefs, allow: false);
      expect(colors(), base);
      await mount(prefs);
      source.clearCoverSource('detail:next');
      await tester.pump();
      expect(colors(), base);
    }
    for (final prefs in [
      balanced.copyWith(qualityTier: VisualQualityTier.lite),
      balanced.copyWith(reduceMotion: true),
      balanced.copyWith(oledPureBlack: true),
    ]) {
      await mount(prefs);
      source.setCoverSource(
        sourceId: 'detail:${prefs.hashCode}',
        imageProvider: cover,
      );
      await tester.pump();
      await tester.pump(_ms(300));
      expect(colors(), isEmpty);
      expect(resolutions, 0);
      expect(source.cacheSize, 0);
      expect(tester.binding.transientCallbackCount, 0);
    }
  });

  testWidgets('cinema extracts real cover pixels off-thread and reuses the result', (tester) async {
    final controller = ChromaticAmbientController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      ChromaticMistBackground(tokens: _tokens(_light), controller: controller),
    );
    const red = Color(0xffdd3344);
    final cancelled = FileImage(File('cancelled-before-decode.png'));
    final resized = ResizeImage(cancelled, width: 48, height: 48, policy: ResizeImagePolicy.fit);
    final key = await resized.obtainKey(ImageConfiguration.empty);
    controller.setCoverSource(sourceId: 'cancel', imageProvider: cancelled);
    await tester.pump(_ms(239));
    expect(imageCache.containsKey(key), isFalse);
    controller.clearCoverSource('cancel');
    await tester.pump(_ms(1));
    expect(imageCache.containsKey(key), isFalse);
    expect(controller.cacheSize, 0);
    final result = await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder)
        ..drawColor(red, ui.BlendMode.src)
        ..drawRect(const Rect.fromLTWH(0, 0, 8, 32), Paint()..color = Colors.blue);
      final picture = recorder.endRecording();
      final image = await picture.toImage(48, 32);
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      image.dispose();
      picture.dispose();
      final provider = MemoryImage(bytes.buffer.asUint8List());
      Future<int?> sample(String id) async {
        final ready = Completer<int?>();
        void listen() {
          if (controller.seedArgb != Colors.black.toARGB32() && !ready.isCompleted) {
            ready.complete(controller.seedArgb);
          }
        }

        controller.addListener(listen);
        try {
          controller.setCoverSource(
            sourceId: id,
            imageProvider: provider,
            fallbackColor: Colors.black,
          );
          return await ready.future.timeout(const Duration(seconds: 5));
        } finally {
          controller.removeListener(listen);
        }
      }

      try {
        // A late decode must never replace a newer cover or consume an LRU slot.
        controller.setCoverSource(sourceId: 'stale', imageProvider: provider);
        final primary = await sample('cover');
        expect(controller.cacheSize, 1);
        for (var i = 1; i < 64; i++) {
          expect(await sample('cover-$i'), primary);
        }
        controller.setCoverSource(sourceId: 'cover');
        expect(controller.seedArgb, primary);
        expect(await sample('cover-64'), primary);
        controller.setCoverSource(sourceId: 'cover-1', fallbackColor: Colors.black);
        expect(controller.seedArgb, Colors.black.toARGB32());
        return primary;
      } finally {
        await ResizeImage(provider, width: 48, height: 48, policy: ResizeImagePolicy.fit).evict();
      }
    });
    expect(result, isNotNull);
    final color = Color(result!);
    expect(color.r, greaterThan(.7));
    expect(color.g, lessThan(.35));
    expect(color.b, lessThan(.4));
    expect(controller.cacheSize, 64);
    controller.clearCoverSource('cover-1');
    controller.setCoverSource(sourceId: 'cover', fallbackColor: Colors.black);
    expect(controller.seedArgb, result);
    await tester.pumpAndSettle();
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('light curtain holds an opaque frame at 110 ms and returns in 140 ms', (
    tester,
  ) async {
    final opening = ValueNotifier(const MediaOpeningState());
    final visible = ValueNotifier(false);
    final playback = ValueNotifier(const PlaybackState());
    final opacity = ProxyAnimation(kAlwaysCompleteAnimation);
    addTearDown(opening.dispose);
    addTearDown(visible.dispose);
    addTearDown(playback.dispose);
    await tester.pumpWidget(
      _surface(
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
    final state = tester.state<CinemaCurtainTransitionState>(find.byType(CinemaCurtainTransition));
    opening.value = const MediaOpeningState(isOpening: true);
    await tester.pump();
    await tester.pump(_ms(60));
    expect(state.homeScale, inExclusiveRange(.97, 1));
    expect(state.curtainOpacity, inExclusiveRange(0, 1));
    expect(opacity.value, 1 - state.curtainOpacity);
    await tester.pump(_ms(50));
    expect(state.curtainOpacity, 1);
    expect(state.phase, CinemaCurtainPhase.curtainHolding);
    expect(opacity.value, 0);
    expect(
      tester.widget<ColoredBox>(find.byKey(const ValueKey('cinema-curtain-scrim'))).color,
      const Color(0xff0a0b0f),
    );
    visible.value = true;
    opening.value = const MediaOpeningState();
    await tester.pump();
    expect(state.phase, CinemaCurtainPhase.curtainHolding);
    playback.value = const PlaybackState(status: PlaybackStatus.playing);
    await tester.pump();
    await tester.pump(_ms(141));
    expect(state.phase, CinemaCurtainPhase.idlePlayback);
    visible.value = false;
    await tester.pump();
    expect(state.phase, CinemaCurtainPhase.returningHome);
    expect(state.homeOpacity, 0);
    await tester.pump(_ms(70));
    expect(state.homeOpacity, inExclusiveRange(0, 1));
    expect(opacity.value, state.homeOpacity);
    await tester.pump(_ms(70));
    expect(state.phase, CinemaCurtainPhase.idleHome);
    expect(state.homeOpacity, 1);
    expect(tester.binding.transientCallbackCount, 0);
    opening.value = const MediaOpeningState(isOpening: true);
    await tester.pump();
    await tester.pump(_ms(35));
    opening.value = const MediaOpeningState();
    await tester.pump();
    expect(state.phase, CinemaCurtainPhase.idleHome);
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('stalled opening without a video host cannot strand an opaque curtain', (
    tester,
  ) async {
    final opening = ValueNotifier(const MediaOpeningState(isOpening: true));
    final playback = ValueNotifier(const PlaybackState());
    addTearDown(opening.dispose);
    addTearDown(playback.dispose);
    await tester.pumpWidget(
      _surface(
        CinemaCurtainTransition(
          mediaVisible: false,
          openingMediaNotifier: opening,
          playbackStateListenable: playback,
          homeBuilder: (_) => const Text('home'),
          playbackBuilder: (_) => const Text('playback'),
        ),
      ),
    );
    await tester.pump(CinemaCurtainTransition.defaultMaxHoldTimeout);
    await tester.pump(_ms(141));
    expect(find.text('home'), findsOneWidget);
    expect(find.text('playback'), findsNothing);
    expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);
    playback.value = const PlaybackState(status: PlaybackStatus.idle);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('both layouts reserve the 32px caption controls without overlaps', (tester) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final pressed = <String>[];
    for (final width in [720.0, 1280.0, 1920.0]) {
      await tester.binding.setSurfaceSize(Size(width, 720));
      for (final sidebar in [true, false]) {
        void minimize() => pressed.add('minimize');
        void maximize() => pressed.add('maximize');
        void close() => pressed.add('close');
        final chrome = sidebar
            ? WorkspaceWindowChromeStrip(
                onMinimizeWindow: minimize,
                onToggleMaximize: maximize,
                onCloseWindow: close,
              )
            : WorkspaceTopBar(
                activeTab: WorkspaceTab.home,
                onTabSelected: (_) {},
                onOpenSettings: () {},
                onSearchTap: () {},
                onMinimizeWindow: minimize,
                onToggleMaximize: maximize,
                onCloseWindow: close,
              );
        await tester.pumpWidget(_surface(Align(alignment: Alignment.topLeft, child: chrome)));
        expect(tester.takeException(), isNull);
        expect(
          sidebar ? WorkspaceWindowChromeStrip.barHeight : WorkspaceTopBar.barHeight,
          inInclusiveRange(40, 44),
        );
        final buttons = ['minimize', 'maximize', 'close'];
        pressed.clear();
        for (final name in buttons) {
          final finder = find.byKey(ValueKey('workspace-window-$name'));
          final rect = tester.getRect(finder);
          expect(rect.top, 0);
          expect(rect.height, 32);
          expect(rect.right, lessThanOrEqualTo(width));
          final icon = tester.widget<Icon>(
            find.descendant(of: finder, matching: find.byType(Icon)),
          );
          expect(icon.color, _tokens(_light).textPrimaryColor);
          if (!sidebar) {
            for (final action in [
              find.byKey(const ValueKey('workspace-top-bar-search-trigger')),
              find.byKey(const ValueKey('workspace-top-bar-settings-button')),
              ...WorkspaceTab.values.map((tab) => find.text(tab.label)),
            ]) {
              expect(rect.overlaps(tester.getRect(action)), isFalse);
            }
          }
          await tester.tap(finder);
          await tester.pump();
        }
        expect(pressed, buttons);
      }
    }
  });

  testWidgets(
    'production shell and playback chrome follow brightness without persisting it',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final platform = tester.binding.platformDispatcher;
      platform.platformBrightnessTestValue = Brightness.light;
      addTearDown(platform.clearPlatformBrightnessTestValue);
      final dir = Directory.systemTemp.createTempSync('vela-shell-theme-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/vela_appearance.json');
      final appearance = AppearanceStore(file: file);
      final shortcuts = ShortcutCoordinator(directory: dir);
      addTearDown(appearance.dispose);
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
        await appearance.update(
          _light.copyWith(
            surfaceTheme: VelaSurfaceTheme.chromaticDark,
            followSystemBrightness: true,
          ),
        );
        await shortcuts.load();
        await player.initialize();
      });
      final before = file.readAsBytesSync();
      await tester.pumpWidget(
        VelaDesktopApp(
          controller: player,
          startupArgs: const ['skip'],
          appearanceStore: appearance,
          shortcutCoordinator: shortcuts,
        ),
      );
      await tester.pump();
      Element element(Type type) => tester.element(find.byType(type));
      VelaVisualTokens themeOf(Type type) =>
          element(type).getInheritedWidgetOfExactType<VelaAppearanceScope>()!.tokens;
      expect(themeOf(CinemaCurtainTransition).isLight, isTrue);
      platform.platformBrightnessTestValue = Brightness.dark;
      await tester.pump();
      expect(themeOf(CinemaCurtainTransition).isLight, isFalse);
      platform.platformBrightnessTestValue = Brightness.light;
      await tester.pump();
      expect(themeOf(VelaLeftSlideToast).isLight, isTrue);
      expect(file.readAsBytesSync(), before);
      final context = element(CinemaCurtainTransition);
      expect(context.getInheritedWidgetOfExactType<ChromaticAmbientScope>(), isNotNull);
      final flight = context.getInheritedWidgetOfExactType<VelaPosterFlightScope>()!.notifier!;
      final generation = flight.captureSource(workKey: 'demo', sourceContext: context);
      expect(generation, greaterThan(0));
      await tester.runAsync(
        () => player.openMediaItem(
          const MediaItem(
            id: 'demo',
            providerId: 'fake',
            kind: MediaSourceKind.localFile,
            displayTitle: 'One',
            locator: 'one.mkv',
          ),
          showToast: false,
        ),
      );
      expect(player.mediaVisible, isTrue);
      expect(flight.generationId, greaterThan(generation));
      await tester.pump();
      await tester.pump(_ms(120));
      await tester.pump(_ms(150));
      expect(themeOf(VelaLeftSlideToast).isLight, isFalse);
      expect(themeOf(CinemaCurtainTransition).isLight, isTrue);
      final close = find.descendant(
        of: find.byType(CustomTitleBar),
        matching: find.byIcon(Icons.close),
      );
      expect(tester.widget<Icon>(close).color, _tokens(_light).playbackForeground);
      final caption = tester.getRect(
        find.ancestor(of: close, matching: find.byType(AnimatedContainer)),
      );
      expect(caption.top, 0);
      expect(caption.height, 32);
      player.openManualDanmakuSearch();
      await tester.pump();
      await tester.pump(_ms(240));
      expect(themeOf(DanmakuSearchDialog).isLight, isFalse);
      expect(themeOf(DanmakuSearchDialog).accentArgb, _light.accent.primaryArgb);
      Navigator.of(element(DanmakuSearchDialog)).pop();
      await tester.pump();
      await tester.pump(_ms(240));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(themeOf(CommandPaletteOverlay).isLight, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('osd-settings')));
      await tester.pump();
      expect(themeOf(ControlCenterOverlay).isLight, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets('light sidebar uses borderless selected pill with accent ramp', (tester) async {
    final lightTokens = _tokens(_light);
    await tester.pumpWidget(
      _surface(
        WorkspaceSidebar(
          activeTab: WorkspaceTab.home,
          onTabSelected: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    final sidebar = tester.widget<Container>(
      find.descendant(
        of: find.byKey(const ValueKey<String>('workspace-sidebar')),
        matching: find.byType(Container),
      ).first,
    );
    expect(sidebar.foregroundDecoration, isNull);
    final pill = find.descendant(
      of: find.byKey(const ValueKey<String>('workspace-sidebar')),
      matching: find.byWidgetPredicate(
        (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).color == lightTokens.accentSelectedBgColor,
      ),
    );
    expect(pill, findsOneWidget);
    final dec = tester.widget<DecoratedBox>(pill).decoration as BoxDecoration;
    expect(dec.border, isNull);
  });
}
