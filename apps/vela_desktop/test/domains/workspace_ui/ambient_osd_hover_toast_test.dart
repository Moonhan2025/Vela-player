import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart'
    show RecentWatchEntry;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/bangumi_rebind_dialog.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/control_center/appearance_settings_pane.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_search_bar.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import '../../control_center_ui_test.dart'
    show
        createControlCenterTestController,
        publishLocalVideo;
import 'chromatic_theme_and_motion_integration_test.dart'
    show mountChromaticShell;

const _demoItem = MediaItem(
  id: 'demo-b5',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Ambient Demo',
  locator: 'demo-b5.mkv',
);

VelaVisualTokens _tokensFor({
  VelaSurfaceTheme theme = VelaSurfaceTheme.chromaticDark,
  VelaAccentPalette accent = VelaAccentPalette.indigoViolet,
  VisualQualityTier qualityTier = VisualQualityTier.cinema,
  bool reduceMotion = false,
}) => VelaVisualTokens.fromPreferences(
  AppearancePreferences(
    surfaceTheme: theme,
    accent: accent,
    qualityTier: qualityTier,
    reduceMotion: reduceMotion,
  ),
);

Widget _themed(
  VelaVisualTokens tokens,
  Widget child, {
  bool disableAnimations = false,
}) => MaterialApp(
  home: MediaQuery(
    data: MediaQueryData(
      size: const Size(1280, 720),
      disableAnimations: disableAnimations,
    ),
    child: VelaAppearanceScope(tokens: tokens, child: Scaffold(body: child)),
  ),
);

class _StateIdentityProbe extends StatefulWidget {
  const _StateIdentityProbe();
  @override
  State<_StateIdentityProbe> createState() => _StateIdentityProbeState();
}

class _StateIdentityProbeState extends State<_StateIdentityProbe> {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void main() {
  group('132-40 cross-page Hero ambient light inheritance', () {
    for (final tier in [VisualQualityTier.balanced, VisualQualityTier.cinema]) {
      for (final theme in [
        VelaSurfaceTheme.chromaticDark,
        VelaSurfaceTheme.chromaticLight,
      ]) {
        testWidgets(
          'inherits 50% Hero edge glow on non-home pages ($tier, $theme)',
          (tester) async {
            final ambient = ChromaticAmbientController();
            addTearDown(ambient.dispose);
            final tokens = _tokensFor(theme: theme, qualityTier: tier);
            final left = const Color(0xFF3A7AFE).toARGB32();
            final right = const Color(0xFFFF5E7E).toARGB32();

            ambient.setHeroEdgeTints(left, right);
            await tester.pumpWidget(
              _themed(
                tokens,
                ChromaticAmbientScope(
                  controller: ambient,
                  child: ChromaticMistBackground(
                    tokens: tokens,
                    allowCoverTint: true,
                  ),
                ),
              ),
            );
            await tester.pump();

            final leftGlow = find.byKey(const ValueKey('inherited-hero-left-light'));
            final rightGlow = find.byKey(const ValueKey('inherited-hero-right-light'));
            expect(leftGlow, findsOneWidget);
            expect(rightGlow, findsOneWidget);

            final leftDeco =
                tester.widget<DecoratedBox>(leftGlow).decoration as BoxDecoration;
            final leftGrad = leftDeco.gradient! as RadialGradient;
            final expectedAlpha = tokens.isLight ? 0.014 : 0.19;
            expect(leftGrad.colors.first.a, closeTo(expectedAlpha, 0.002));

            // Null sample does not overwrite previously sampled Hero tints.
            ambient.setHeroEdgeTints(null, null);
            await tester.pump();
            expect(leftGlow, findsOneWidget);
            expect(rightGlow, findsOneWidget);

            // While Home is mounted, inherited glow hides (Home owns 100% glow).
            ambient.attachHomeSurface();
            await tester.pump();
            await tester.pump();
            expect(leftGlow, findsNothing);
            expect(rightGlow, findsNothing);

            // Detaching Home restores inherited glow without losing sampled colors.
            ambient.detachHomeSurface();
            await tester.pump();
            await tester.pump();
            expect(leftGlow, findsOneWidget);
            expect(rightGlow, findsOneWidget);

            // Work detail overrides with its own poster mist (no inherited Hero glow).
            ambient.setCoverSource(
              sourceId: 'detail:w1',
              fallbackColor: const Color(0xFF22AA88),
            );
            await tester.pump();
            expect(leftGlow, findsNothing);
            expect(rightGlow, findsNothing);

            // Exiting Work detail restores inherited Hero glow.
            ambient.clearCoverSource('detail:w1');
            await tester.pump();
            expect(leftGlow, findsOneWidget);
            expect(rightGlow, findsOneWidget);
          },
        );
      }
    }

    testWidgets('suppresses inherited glow when disabled, OLED, lite, or reduced', (
      tester,
    ) async {
      final ambient = ChromaticAmbientController();
      addTearDown(ambient.dispose);
      ambient.setHeroEdgeTints(0xFF3A7AFE, 0xFFFF5E7E);

      for (final (tokens, allow, disableAnim) in [
        (_tokensFor(), false, false),
        (_tokensFor(theme: VelaSurfaceTheme.oledBlack), true, false),
        (_tokensFor(qualityTier: VisualQualityTier.lite), true, false),
        (_tokensFor(reduceMotion: true), true, false),
        (_tokensFor(), true, true),
      ]) {
        await tester.pumpWidget(
          _themed(
            tokens,
            ChromaticAmbientScope(
              controller: ambient,
              child: ChromaticMistBackground(
                tokens: tokens,
                allowCoverTint: allow,
              ),
            ),
            disableAnimations: disableAnim,
          ),
        );
        await tester.pump();
        expect(find.byKey(const ValueKey('inherited-hero-left-light')), findsNothing);
        expect(find.byKey(const ValueKey('inherited-hero-right-light')), findsNothing);
      }
    });

    testWidgets('renames ambient toggle label to 封面环境光 and stays searchable', (
      tester,
    ) async {
      final prefs = ValueNotifier(AppearancePreferences.defaults);
      addTearDown(prefs.dispose);
      await tester.pumpWidget(
        _themed(
          _tokensFor(),
          AppearanceSettingsPane(
            preferencesListenable: prefs,
            onAccentChanged: (_) {},
            onOledPureBlackChanged: (_) {},
            onBackgroundTextureChanged: (_) {},
            onHomeAmbientTintChanged: (_) {},
          ),
        ),
      );
      expect(find.text('封面环境光'), findsOneWidget);
      expect(find.text('主页封面环境光微渗色'), findsNothing);
      final matches = searchControlCenter('封面环境光');
      expect(
        matches.any(
          (m) =>
              m.section == ControlCenterSection.appearance &&
              m.target == '封面环境光',
        ),
        isTrue,
      );
    });
  });

  group('132-19 subtle translucent grey unplayed heatmap curve', () {
    testWidgets('unplayed heatmap uses translucent grey with no black/white outline', (
      tester,
    ) async {
      final pipeline = VelaDanmakuPipeline();
      final ctrl = createControlCenterTestController(
        danmakuPipeline: pipeline,
      );
      addTearDown(ctrl.dispose);
      addTearDown(pipeline.dispose);
      await tester.runAsync(() => ctrl.openMediaItem(_demoItem, showToast: false));
      publishLocalVideo(ctrl, const PlaybackState(
        status: PlaybackStatus.playing,
        position: Duration(seconds: 10),
        duration: Duration(seconds: 100),
      ));
      await pipeline.applyRemoteComments(
        episodeKey: 'heat-ep',
        comments: [
          for (var i = 0; i < 40; i++)
            DanmakuComment(
              id: 'h$i',
              sourceId: 's',
              timestamp: const Duration(seconds: 70),
              text: 'burst $i',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xFFFFFFFF,
            ),
        ],
        label: '',
        serverUrl: '',
        serverLabel: '',
        sourceId: 's',
      );
      final focus = FocusNode();
      addTearDown(focus.dispose);

      await tester.pumpWidget(
        _themed(
          _tokensFor(),
          Stack(
            children: [
              Positioned.fill(
                child: RepaintBoundary(
                  key: const ValueKey('heatmap-capture'),
                  child: ColoredBox(
                    color: const Color(0xFF808080),
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: PlaybackOsdOverlay(
                        controller: ctrl,
                        visible: true,
                        danmakuFocusNode: focus,
                        onLockAutoHideChanged: (_) {},
                        onUserInteraction: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      final seekbar = find.byKey(const ValueKey('osd-seekbar'));
      final rect = tester.getRect(seekbar);
      final boundary = tester
          .element(find.byKey(const ValueKey('heatmap-capture')))
          .renderObject! as RenderRepaintBoundary;
      final image = await tester.runAsync(() => boundary.toImage());
      final bytes = await tester.runAsync(
        () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      final width = image!.width;
      image.dispose();

      // Sample vertically inside the unplayed burst peak (around 70% of seekbar width).
      final x = (rect.left + rect.width * 0.70).round();
      final yTop = rect.top.round();
      final yBottom = (rect.bottom - 10).round();
      var sawPeakFill = false;
      for (var y = yTop; y < yBottom; y++) {
        final offset = (y * width + x) * 4;
        final r = bytes!.getUint8(offset);
        final g = bytes.getUint8(offset + 1);
        final b = bytes.getUint8(offset + 2);
        // No heavy black ridge stroke (< 100) and no harsh bright white outline (> 210)
        // on top of the neutral mid-grey background (128).
        expect(r, greaterThan(115), reason: 'heavy dark stroke detected at y=$y rgb=($r,$g,$b)');
        expect(r, lessThan(205), reason: 'bright white outline detected at y=$y rgb=($r,$g,$b)');
        if (r > 138 && g > 138 && b > 138) {
          sawPeakFill = true;
        }
      }
      expect(sawPeakFill, isTrue, reason: 'expected translucent grey fill over #808080');
    });
  });

  group('132-20 danmaku hover border inward convergence animation', () {
    Future<({
      ValueNotifier<Duration> position,
      DanmakuCanvasOverlayDebugHandle handle,
      TestGesture mouse,
    })> mountOverlay(WidgetTester tester, {bool reduced = false}) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final pipeline = VelaDanmakuPipeline();
      final position = ValueNotifier<Duration>(
        const Duration(microseconds: 1841667),
      );
      addTearDown(position.dispose);
      addTearDown(pipeline.dispose);
      await pipeline.updateFilter(
        pipeline.filterConfig.copyWith(
          dedupStrength: DanmakuDedupStrength.off,
          burstClusterEnabled: false,
          displayArea: 1,
          maxVisibleLanes: 14,
        ),
      );
      await pipeline.applyRemoteComments(
        episodeKey: 'ep-hover',
        comments: const [
          DanmakuComment(
            id: 'c1',
            sourceId: 's',
            timestamp: Duration.zero,
            text: 'first-comment',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
          DanmakuComment(
            id: 'c2',
            sourceId: 's',
            timestamp: Duration.zero,
            text: 'second-comment',
            mode: DanmakuMode.scrollRtl,
            colorArgb: 0xFFFFFFFF,
          ),
        ],
        label: '',
        serverUrl: '',
        serverLabel: '',
        sourceId: 's',
      );
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: MediaQueryData(
              size: const Size(1280, 720),
              devicePixelRatio: 1,
              disableAnimations: reduced,
            ),
            child: DanmakuCanvasOverlay(
              pipeline: pipeline,
              repaintListenable: position,
              positionProvider: () => position.value,
              visible: true,
              isAltModifierPressed: true,
              opacity: 1,
              displayAreaFraction: 1,
              maxVisibleLanes: 14,
              maxScreenDanmaku: 20,
              scaleWithScreen: false,
              topPadding: 16,
            ),
          ),
        ),
      );
      final handle =
          tester.state(find.byType(DanmakuCanvasOverlay))
              as DanmakuCanvasOverlayDebugHandle;
      final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: const Offset(1, 1));
      await tester.pump();
      return (position: position, handle: handle, mouse: mouse);
    }

    Future<({int leftX, int maxAlpha})> sampleRow(
      WidgetTester tester,
      Finder box,
      int y,
    ) async {
      final boundary = tester
          .element(box)
          .findAncestorRenderObjectOfType<RenderRepaintBoundary>()!;
      final image = await tester.runAsync(() => boundary.toImage());
      final bytes = await tester.runAsync(
        () => image!.toByteData(format: ui.ImageByteFormat.rawRgba),
      );
      final width = image!.width;
      image.dispose();
      var leftX = -1;
      var maxAlpha = 0;
      for (var x = 0; x < width; x++) {
        final a = bytes!.getUint8((y * width + x) * 4 + 3);
        if (a > maxAlpha) maxAlpha = a;
        if (leftX < 0 && a > 12) leftX = x;
      }
      return (leftX: leftX, maxAlpha: maxAlpha);
    }

    testWidgets('converges inward from +3 px over 140 ms, keeps steady on same item, fades out 90 ms', (
      tester,
    ) async {
      final env = await mountOverlay(tester);
      const pt = Offset(1100, 30);
      final hit = env.handle.debugHitTest(pt)!;
      final restingLeft = hit.paintedLeft - 1.5;

      await env.mouse.moveTo(pt);
      await tester.pump();
      final box = find.byKey(const ValueKey('danmaku-inline-hover-box'));
      expect(box, findsOneWidget);

      // t = 0: starts faded out (opacity ~0).
      final start = await sampleRow(tester, box, 30);
      expect(start.maxAlpha, lessThanOrEqualTo(12));

      // Mid-enter (20 ms): visible and still outside the resting left edge.
      await tester.pump(const Duration(milliseconds: 20));
      final mid = await sampleRow(tester, box, 30);
      expect(mid.leftX, greaterThan(0));
      expect(mid.leftX.toDouble(), lessThan(restingLeft));

      // Settled (140 ms): converged to resting left edge.
      await tester.pump(const Duration(milliseconds: 140));
      final settled = await sampleRow(tester, box, 30);
      expect((settled.leftX - restingLeft).abs(), lessThanOrEqualTo(1.5));

      // Moving pointer within the same comment does NOT restart animation.
      await env.mouse.moveTo(const Offset(1110, 30));
      await tester.pump();
      final sameItem = await sampleRow(tester, box, 30);
      expect(sameItem.maxAlpha, equals(settled.maxAlpha));
      expect(sameItem.leftX, equals(settled.leftX));

      // Leaving starts a 90 ms fade-out (still present at 40 ms, gone after 100 ms).
      await env.mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      expect(box, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 60));
      expect(box, findsNothing);
    });

    testWidgets('reduce motion snaps enter and exit immediately', (tester) async {
      final env = await mountOverlay(tester, reduced: true);
      const pt = Offset(1100, 30);
      final hit = env.handle.debugHitTest(pt)!;
      final restingLeft = hit.paintedLeft - 1.5;

      await env.mouse.moveTo(pt);
      await tester.pump();
      final box = find.byKey(const ValueKey('danmaku-inline-hover-box'));
      final settled = await sampleRow(tester, box, 30);
      expect((settled.leftX - restingLeft).abs(), lessThanOrEqualTo(1.0));

      await env.mouse.moveTo(const Offset(2, 2));
      await tester.pump();
      expect(box, findsNothing);
    });
  });

  group('132-21 no old-toast replay on appearance changes', () {
    testWidgets('VelaDarkroomOverride never unmounts child State', (tester) async {
      for (final (active, theme) in [
        (false, VelaSurfaceTheme.chromaticLight),
        (true, VelaSurfaceTheme.chromaticLight),
        (true, VelaSurfaceTheme.chromaticDark),
        (true, VelaSurfaceTheme.oledBlack),
        (false, VelaSurfaceTheme.chromaticDark),
        (false, VelaSurfaceTheme.chromaticLight),
      ]) {
        await tester.pumpWidget(
          VelaAppearanceScope(
            tokens: _tokensFor(theme: theme),
            child: const VelaDarkroomOverride(
              active: false,
              child: _StateIdentityProbe(),
            ),
          ),
        );
        final first = tester.state(find.byType(_StateIdentityProbe));
        await tester.pumpWidget(
          VelaAppearanceScope(
            tokens: _tokensFor(theme: theme),
            child: VelaDarkroomOverride(
              active: active,
              child: const _StateIdentityProbe(),
            ),
          ),
        );
        expect(identical(tester.state(find.byType(_StateIdentityProbe)), first), isTrue);
      }
    });

    testWidgets(
      'expired toast never replays across theme, accent, brightness, font, or mediaVisible changes',
      (tester) async {
        var nextId = 1;
        final toastNotifier = ValueNotifier<VelaToastMessage?>(null);
        addTearDown(toastNotifier.dispose);

        Future<void> pumpShell({
          required VelaSurfaceTheme theme,
          required VelaAccentPalette accent,
          required Brightness systemBrightness,
          required bool mediaVisible,
          required String fontTag,
        }) async {
          final tokens = VelaVisualTokens.fromPreferences(
            AppearancePreferences(
              surfaceTheme: theme,
              accent: accent,
              followSystemBrightness: true,
            ),
            systemIsDark: systemBrightness == Brightness.dark,
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(fontFamily: fontTag),
              home: VelaAppearanceScope(
                tokens: tokens,
                child: Scaffold(
                  body: Stack(
                    children: [
                      ValueListenableBuilder<VelaToastMessage?>(
                        valueListenable: toastNotifier,
                        builder: (_, toast, _) => VelaDarkroomOverride(
                          active: mediaVisible,
                          child: VelaLeftSlideToast(
                            toast: toast,
                            positionInShell: true,
                            onExpired: (m) {
                              if (toastNotifier.value?.id == m.id) {
                                toastNotifier.value = null;
                              }
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        await pumpShell(
          theme: VelaSurfaceTheme.chromaticDark,
          accent: VelaAccentPalette.indigoViolet,
          systemBrightness: Brightness.dark,
          mediaVisible: true,
          fontTag: 'Segoe UI',
        );
        toastNotifier.value = VelaToastMessage(
          id: nextId++,
          title: '超分 已启用',
          kind: VelaToastKind.success,
          duration: const Duration(milliseconds: 200),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('超分 已启用'), findsOneWidget);

        // Wait for toast expiry + exit animation.
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(toastNotifier.value, isNull);
        expect(find.text('超分 已启用'), findsNothing);

        // Toggle dark/light/OLED, accent, system brightness, font, mediaVisible.
        for (final combo in [
          (VelaSurfaceTheme.chromaticLight, VelaAccentPalette.emeraldMint, Brightness.light, true, 'Microsoft YaHei UI'),
          (VelaSurfaceTheme.oledBlack, VelaAccentPalette.coralOrange, Brightness.dark, true, 'Consolas'),
          (VelaSurfaceTheme.chromaticDark, VelaAccentPalette.amberGold, Brightness.dark, false, 'Segoe UI'),
          (VelaSurfaceTheme.chromaticLight, VelaAccentPalette.indigoViolet, Brightness.light, false, 'Microsoft YaHei UI'),
        ]) {
          await pumpShell(
            theme: combo.$1,
            accent: combo.$2,
            systemBrightness: combo.$3,
            mediaVisible: combo.$4,
            fontTag: combo.$5,
          );
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.text('超分 已启用'), findsNothing);
        }

        // A genuinely new toast still displays normally.
        toastNotifier.value = VelaToastMessage(
          id: nextId++,
          title: '补帧 已启用',
          kind: VelaToastKind.success,
          duration: const Duration(milliseconds: 200),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('补帧 已启用'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
      },
    );
  });

  group('132-29 transparent floating OSD bars & no top danmaku cutoff', () {
    testWidgets('shell disables topFadeHeight and uses transparent/airy OSD gradients', (
      tester,
    ) async {
      final app = await mountChromaticShell(tester);
      await tester.runAsync(() => app.player.openMediaItem(_demoItem, showToast: false));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      final danmaku = tester.widget<DanmakuCanvasOverlay>(
        find.byType(DanmakuCanvasOverlay),
      );
      expect(danmaku.topFadeHeight, 0.0);

      final titleScrim = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey('custom-title-bar-scrim')),
      );
      final titleGrad = (titleScrim.decoration as BoxDecoration).gradient! as LinearGradient;
      expect(titleGrad.colors.every((c) => c.a == 0.0), isTrue);

      final heading = tester.widget<Text>(
        find.descendant(
          of: find.byType(CustomTitleBar),
          matching: find.text('Ambient Demo'),
        ),
      );
      expect(heading.style?.shadows, isNotEmpty);

      final osd = find.byType(PlaybackOsdOverlay);
      final bottomGrad = tester
          .widgetList<Container>(
            find.descendant(of: osd, matching: find.byType(Container)),
          )
          .map((e) => e.decoration)
          .whereType<BoxDecoration>()
          .map((e) => e.gradient)
          .whereType<LinearGradient>()
          .first;
      expect(bottomGrad.colors.last.a, lessThanOrEqualTo(0x4A / 255 + 0.002));
      expect(bottomGrad.colors.first.a, 0.0);

      final clock = tester.widget<Text>(
        find.descendant(
          of: osd,
          matching: find.textContaining(RegExp(r'\d+:\d+ / ')),
        ),
      );
      expect(clock.style?.shadows, isNotEmpty);
    });
  });

  group('132-05-05 remove 关闭 (Esc) tooltip on dialogs', () {
    testWidgets('BangumiRebindDialog & MediaStatsOverlay remove tooltip and keep semanticLabel', (
      tester,
    ) async {
      final ctrl = createControlCenterTestController();
      addTearDown(ctrl.dispose);
      final fps = ValueNotifier(60.0);
      addTearDown(fps.dispose);

      await tester.pumpWidget(
        _themed(
          _tokensFor(),
          BangumiRebindDialog(
            controller: ctrl,
            entry: RecentWatchEntry(
              locator: 'f.mkv',
              displayTitle: 'Demo',
              episodeKey: 'ep:demo',
              lastPosition: Duration.zero,
              duration: const Duration(minutes: 24),
              lastOpenedAt: DateTime(2026),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byTooltip('关闭 (Esc)'), findsNothing);
      final rebindCloseIcon = tester.widget<Icon>(
        find.descendant(
          of: find.byType(BangumiRebindDialog),
          matching: find.byIcon(Icons.close_rounded),
        ),
      );
      expect(rebindCloseIcon.semanticLabel, '关闭');

      await tester.pumpWidget(
        _themed(
          _tokensFor(),
          MediaStatsOverlay(
            controller: ctrl,
            mode: MediaStatsOverlayMode.pinned,
            uiFpsListenable: fps,
            onClose: () {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byTooltip('关闭 (Esc)'), findsNothing);
      final statsCloseIcon = tester.widget<Icon>(
        find.descendant(
          of: find.byKey(const ValueKey('media-stats-close')),
          matching: find.byIcon(Icons.close_rounded),
        ),
      );
      expect(statsCloseIcon.semanticLabel, '关闭');
    });
  });
}
