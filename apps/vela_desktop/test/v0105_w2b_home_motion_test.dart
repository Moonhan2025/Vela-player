import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/cover_tint_sampler.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/media/recent_thumb_cache.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/cinema_curtain_transition.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/home_shelf_cover_coordinator.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        createControlCenterTestController,
        kTestRuntimeConfig;

RecentWatchEntry _makeRecentEntry(int index) => RecentWatchEntry(
  locator: 'C:/videos/W2B_Show_$index - 01.mkv',
  displayTitle: 'W2B Show $index',
  episodeKey: 'w2b-show-$index-ep1',
  lastPosition: const Duration(minutes: 6),
  duration: const Duration(minutes: 24),
  lastOpenedAt: DateTime.utc(2026, 5, 1, 0, index),
  thumbnailKey: 'thumb-$index',
);

class _TestWindowController extends VelaPlayerController {
  _TestWindowController({
    WindowStateSnapshot windowState = const WindowStateSnapshot(),
  }) : _windowState = windowState, // ignore: prefer_initializing_formals
       super(
         runtimeConfig: kTestRuntimeConfig,
         playerBackend: ControlCenterFakePlayerBackend(),
         qualityEngine: ControlCenterFakeQualityEngine(),
         danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
         mediaProvider: ControlCenterFakeMediaProvider(),
         identityResolver: ControlCenterFakeMediaProvider(),
         historyStore: LocalWatchHistoryStore(persistToDisk: false),
       );

  final WindowStateSnapshot _windowState;

  @override
  WindowStateSnapshot get windowState => _windowState;
}

class _CountingThumbCache extends RecentThumbCache {
  int precacheCalls = 0;

  @override
  Future<Map<String, File>> precacheTopEntries(
    BuildContext context,
    Iterable<RecentWatchEntry> entries, {
    Duration? timeout,
  }) async {
    precacheCalls++;
    return const <String, File>{};
  }
}

List<RadialGradient> _extractStageGlows(WidgetTester tester) =>
    tester
        .widgetList<DecoratedBox>(
          find.descendant(
            of: find.byKey(const ValueKey<String>('empty-stage-mask')),
            matching: find.byType(DecoratedBox),
          ),
        )
        .map((box) => box.decoration)
        .whereType<BoxDecoration>()
        .map((decoration) => decoration.gradient)
        .whereType<RadialGradient>()
        .toList();

int _rgbChroma(Color color) {
  final argb = color.toARGB32();
  final r = (argb >> 16) & 0xFF;
  final g = (argb >> 8) & 0xFF;
  final b = argb & 0xFF;
  return math.max(r, math.max(g, b)) - math.min(r, math.min(g, b));
}

Uint8List _solidRgba(int r, int g, int b, {int width = 8, int height = 8}) {
  final out = Uint8List(width * height * 4);
  for (var i = 0; i < out.length; i += 4) {
    out[i] = r;
    out[i + 1] = g;
    out[i + 2] = b;
    out[i + 3] = 255;
  }
  return out;
}

void main() {
  group('W2B Red-Green Dead-End Repros', () {
    testWidgets(
      'Dead-end 1: two-row grid in 1536x864 and 1920x1000 fits completely inside viewport without clipping',
      (tester) async {
        for (final size in const <Size>[Size(1536, 864), Size(1920, 1000)]) {
          await tester.binding.setSurfaceSize(size);
          final controller = _TestWindowController(
            windowState: const WindowStateSnapshot(isMaximized: true),
          );
          for (var i = 1; i <= 10; i++) {
            await controller.historyStore.upsert(_makeRecentEntry(i));
          }

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: EmptyStageHome(
                  controller: controller,
                  backgroundTexture: HomeBackgroundTexture.pure,
                ),
              ),
            ),
          );
          await tester.pump();

          final cards = find.byType(VelaPosterCard);
          expect(cards, findsNWidgets(10));
          final firstTop = tester.getTopLeft(cards.first).dy;
          final lastBottom = tester.getBottomRight(cards.last).dy;
          expect(
            firstTop,
            greaterThanOrEqualTo(20.0),
            reason: 'Top card should not clip at $size',
          );
          expect(
            lastBottom,
            lessThanOrEqualTo(size.height - 20.0),
            reason: 'Bottom row overflows $size (bottom=$lastBottom)',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        }
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'Dead-end 2: dark-blue cover ON has strictly stronger chroma & alpha than neutral OFF (no accent bleed when OFF)',
      (tester) async {
        final controller = _TestWindowController();
        addTearDown(controller.dispose);

        final darkBlueTint = extractMutedAmbientTintFromRgba(
          _solidRgba(20, 16, 52),
          8,
          8,
        );
        expect(darkBlueTint, isNotNull);

        final tintNotifier = ValueNotifier<int?>(darkBlueTint);
        addTearDown(tintNotifier.dispose);

        // OFF state: neutral slate only, zero accent bleed.
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(
                  accent: VelaAccentPalette.sakuraPink,
                  homeAmbientTintEnabled: false,
                ),
              ),
              child: Scaffold(
                body: EmptyStageHome(
                  controller: controller,
                  backgroundTexture: HomeBackgroundTexture.pure,
                  appearancePreferences: const AppearancePreferences(
                    accent: VelaAccentPalette.sakuraPink,
                    homeAmbientTintEnabled: false,
                  ),
                  ambientTintArgb: tintNotifier,
                ),
              ),
            ),
          ),
        );
        final offGlows = _extractStageGlows(tester);
        final mist = VelaVisualTokens.fromPreferences(
          const AppearancePreferences(accent: VelaAccentPalette.sakuraPink),
        ).ambientBlobColors;
        final neutral = AmbientTintColor.resolveHomeGlowPalette(ambientTintArgb: null);
        expect(offGlows.map((glow) => glow.colors.first), [
          for (final argb in mist) Color(argb).withValues(alpha: .84),
          Color(neutral.primaryGlowArgb),
          Color(neutral.secondaryGlowArgb),
        ]);
        final offPrimary = offGlows[3].colors.first;
        expect(
          _rgbChroma(offPrimary),
          lessThanOrEqualTo(0x14),
          reason: 'OFF state must not bleed saturated accent color ($offPrimary)',
        );

        // ON state with dark-blue cover tint.
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(
                  accent: VelaAccentPalette.sakuraPink,
                  homeAmbientTintEnabled: true,
                ),
              ),
              child: Scaffold(
                body: EmptyStageHome(
                  controller: controller,
                  backgroundTexture: HomeBackgroundTexture.pure,
                  appearancePreferences: const AppearancePreferences(
                    accent: VelaAccentPalette.sakuraPink,
                    homeAmbientTintEnabled: true,
                  ),
                  ambientTintArgb: tintNotifier,
                ),
              ),
            ),
          ),
        );
        final onGlows = _extractStageGlows(tester);
        expect(onGlows, hasLength(5));
        expect(onGlows.take(3), offGlows.take(3));
        final onPrimary = onGlows[3].colors.first;
        expect(
          (onPrimary.toARGB32() >> 24) & 0xFF,
          greaterThan((offPrimary.toARGB32() >> 24) & 0xFF),
          reason: 'ON state glow alpha must exceed neutral OFF state',
        );
        expect(
          _rgbChroma(onPrimary),
          greaterThan(_rgbChroma(offPrimary)),
          reason: 'ON state glow chroma must exceed neutral OFF state',
        );
      },
    );

    testWidgets(
      'Dead-end 3: rapid open -> cancel -> re-open in CinemaCurtainTransition settles cleanly without stuck black curtain',
      (tester) async {
        final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
        final playback = ValueNotifier<PlaybackState>(const PlaybackState());
        var mediaVisible = false;
        addTearDown(opening.dispose);
        addTearDown(playback.dispose);

        Future<void> pumpCurtain() => tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: CinemaCurtainTransition(
                mediaVisible: mediaVisible,
                openingMediaNotifier: opening,
                playbackStateListenable: playback,
                homeBuilder: (_) => const SizedBox.expand(child: Text('home')),
                playbackBuilder: (_) => const SizedBox.expand(child: Text('playback')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );
        expect(state.phase, CinemaCurtainPhase.idleHome);

        // First open starts dimming, then aborts at 50ms.
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'EP01',
          phaseLabel: '正在打开',
        );
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);
        await tester.pump(const Duration(milliseconds: 50));

        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(find.text('home'), findsOneWidget);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);

        // Immediate second open succeeds cleanly.
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'EP02',
          phaseLabel: '正在打开',
        );
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);

        mediaVisible = true;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 165));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);

        playback.value = const PlaybackState(status: PlaybackStatus.playing);
        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.liftingCurtain);

        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
        expect(find.text('playback'), findsOneWidget);
        expect(tester.binding.transientCallbackCount, 0);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('HomePosterGridLayout dual-constraint sizing', () {
    test('default 1280x720 4x1 preserves exact v0.10.4 dimensions', () {
      final layout = computeHomePosterGridLayout(
        viewportWidth: 1280,
        viewportHeight: 720,
        isExpanded: false,
        itemCount: 4,
      );
      expect(layout.contentMaxWidth, 1040.0);
      expect(layout.columns, 4);
      expect(layout.rows, 1);
      expect(layout.gap, 14.0);
      expect(layout.posterAspectRatio, 0.72);
      expect(layout.cardWidth, closeTo(249.5, 0.01));
      expect(layout.centered, isFalse);
    });

    test('expanded <= 4 items keeps 4 columns without needless shrinking', () {
      final layout = computeHomePosterGridLayout(
        viewportWidth: 1920,
        viewportHeight: 1080,
        isExpanded: true,
        itemCount: 4,
      );
      expect(layout.contentMaxWidth, 1320.0);
      expect(layout.columns, 4);
      expect(layout.rows, 1);
      expect(layout.cardWidth, closeTo(319.5, 0.01));
      expect(layout.centered, isFalse);
    });

    test('expanded 5 items promotes to 5x1 single row without orphan second row', () {
      final layout = computeHomePosterGridLayout(
        viewportWidth: 1920,
        viewportHeight: 1080,
        isExpanded: true,
        itemCount: 5,
      );
      expect(layout.contentMaxWidth, 1320.0);
      expect(layout.columns, 5);
      expect(layout.rows, 1);
      expect(layout.cardWidth, closeTo(252.8, 0.01));
      expect(layout.gridWidth, closeTo(1320.0, 0.01));
      expect(layout.centered, isFalse);
    });

    test('expanded 5x2 scales smoothly across 1920x1080, 1706x960, 1536x864 and caps at 2560x1440', () {
      expect(RecentThumbCache.homeEntryLimit, 10);

      final fhd10 = computeHomePosterGridLayout(
        viewportWidth: 1920,
        viewportHeight: 1080,
        isExpanded: true,
        itemCount: 10,
      );
      expect(fhd10.columns, 5);
      expect(fhd10.rows, 2);
      expect(fhd10.cardWidth, closeTo(225.36, 0.01));
      expect(fhd10.gridWidth, closeTo(1182.8, 0.01));
      expect(fhd10.centered, isTrue);

      for (final itemCount in const <int>[8, 10]) {
        for (final (w, h) in const <(double, double)>[
          (1920, 1080),
          (1706, 960),
          (1536, 864),
          (1920, 1000),
        ]) {
          final layout = computeHomePosterGridLayout(
            viewportWidth: w,
            viewportHeight: h,
            isExpanded: true,
            itemCount: itemCount,
          );
          expect(layout.contentMaxWidth, 1320.0);
          expect(layout.columns, 5);
          expect(layout.rows, 2);
          expect(layout.posterAspectRatio, 0.72);
          expect(layout.cardWidth, lessThan(252.8));
          expect(layout.centered, isTrue);

          final estimatedTotalHeight =
              64.0 + 228.0 + 2 * (layout.posterHeight + 74.0) + layout.gap;
          expect(
            estimatedTotalHeight,
            lessThanOrEqualTo(h + 0.01),
            reason: 'Total height must fit within ${w}x$h for $itemCount items',
          );
        }
      }

      final large = computeHomePosterGridLayout(
        viewportWidth: 2560,
        viewportHeight: 1440,
        isExpanded: true,
        itemCount: 10,
      );
      expect(large.columns, 5);
      expect(large.rows, 2);
      expect(large.cardWidth, closeTo(252.8, 0.01));
      expect(large.gridWidth, closeTo(1320.0, 0.01));
      expect(large.centered, isFalse);
    });

    testWidgets(
      'EmptyStageHome renders centered two-row grid without bottom clipping at 1920x1080, 1706x960, and 1536x864',
      (tester) async {
        for (final size in const <Size>[
          Size(1920, 1080),
          Size(1706, 960),
          Size(1536, 864),
        ]) {
          await tester.binding.setSurfaceSize(size);
          final controller = _TestWindowController();
          for (var i = 1; i <= 12; i++) {
            await controller.historyStore.upsert(_makeRecentEntry(i));
          }

          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: EmptyStageHome(
                  controller: controller,
                  backgroundTexture: HomeBackgroundTexture.pure,
                ),
              ),
            ),
          );
          await tester.pump();

          final cards = tester.widgetList<VelaPosterCard>(
            find.byType(VelaPosterCard),
          );
          expect(cards, hasLength(10));

          final rects = cards
              .map((card) => tester.getRect(find.byWidget(card)))
              .toList(growable: false);
          final topYs = rects.map((r) => r.top.round()).toSet();
          final leftXs = rects.map((r) => r.left.round()).toSet();
          expect(topYs, hasLength(2));
          final columns = size.width >= 1560 ? 6 : 5;
          expect(leftXs, hasLength(columns));
          expect(rects.last.bottom, lessThanOrEqualTo(size.height - 20.0));

          final rowLeft = rects.first.left;
          final rowRight = rects[columns - 1].right;
          final rightMargin = size.width - rowRight;
          expect(
            (rowLeft - rightMargin).abs(),
            lessThanOrEqualTo(2.0),
            reason: 'Two-row grid must stay horizontally centered at $size',
          );

          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        }
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'EmptyStageHome renders 5x1 for 5 entries and 6+2 for 8 entries at 1920x1080',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        // 5 entries -> 5x1 single row
        final c5 = _TestWindowController();
        for (var i = 1; i <= 5; i++) {
          await c5.historyStore.upsert(_makeRecentEntry(i));
        }
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EmptyStageHome(
                controller: c5,
                backgroundTexture: HomeBackgroundTexture.pure,
              ),
            ),
          ),
        );
        await tester.pump();
        final rects5 = tester
            .widgetList<VelaPosterCard>(find.byType(VelaPosterCard))
            .map((card) => tester.getRect(find.byWidget(card)))
            .toList(growable: false);
        expect(rects5, hasLength(5));
        expect(rects5.map((r) => r.top.round()).toSet(), hasLength(1));
        expect(rects5.map((r) => r.left.round()).toSet(), hasLength(5));
        expect(rects5.last.bottom, lessThanOrEqualTo(1080.0 - 20.0));
        await tester.pumpWidget(const SizedBox.shrink());
        c5.dispose();

        // 8 entries -> 6+2 two rows
        final c8 = _TestWindowController();
        for (var i = 1; i <= 8; i++) {
          await c8.historyStore.upsert(_makeRecentEntry(i));
        }
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EmptyStageHome(
                controller: c8,
                backgroundTexture: HomeBackgroundTexture.pure,
              ),
            ),
          ),
        );
        await tester.pump();
        final rects8 = tester
            .widgetList<VelaPosterCard>(find.byType(VelaPosterCard))
            .map((card) => tester.getRect(find.byWidget(card)))
            .toList(growable: false);
        expect(rects8, hasLength(8));
        final rowTops8 = rects8.map((r) => r.top.round()).toList();
        final uniqueTops8 = rowTops8.toSet().toList()..sort();
        expect(uniqueTops8, hasLength(2));
        expect(rowTops8.where((y) => y == uniqueTops8.first), hasLength(6));
        expect(rowTops8.where((y) => y == uniqueTops8.last), hasLength(2));
        expect(rects8.last.bottom, lessThanOrEqualTo(1080.0 - 20.0));
        await tester.pumpWidget(const SizedBox.shrink());
        c8.dispose();
      },
    );
  });

  group('CinemaCurtainTransition & 1-frame deferral', () {
    testWidgets(
      'CinemaCurtainTransition uses FadeTransition + ScaleTransition without AnimatedBuilder and settles with 0% idle wakeup',
      (tester) async {
        expect(
          CinemaCurtainTransition.defaultDimDuration,
          const Duration(milliseconds: 160),
        );
        expect(
          CinemaCurtainTransition.defaultLiftDuration,
          const Duration(milliseconds: 140),
        );

        final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
        final playback = ValueNotifier<PlaybackState>(const PlaybackState());
        var mediaVisible = false;
        addTearDown(opening.dispose);
        addTearDown(playback.dispose);

        Future<void> pumpCurtain() => tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: CinemaCurtainTransition(
                mediaVisible: mediaVisible,
                openingMediaNotifier: opening,
                playbackStateListenable: playback,
                homeBuilder: (_) => const ColoredBox(
                  color: Color(0xFF0D0D0D),
                  child: Center(child: Text('home')),
                ),
                playbackBuilder: (_) => const Center(child: Text('playback')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'Cinema Test',
          phaseLabel: '正在打开',
        );
        await tester.pump();

        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(CinemaCurtainTransition),
            matching: find.byType(FadeTransition),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(CinemaCurtainTransition),
            matching: find.byType(ScaleTransition),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(CinemaCurtainTransition),
            matching: find.byType(AnimatedBuilder),
          ),
          findsNothing,
        );

        mediaVisible = true;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 165));

        playback.value = const PlaybackState(status: PlaybackStatus.playing);
        opening.value = const MediaOpeningState();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 150));

        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      'HomeShelfCoverCoordinator defers non-critical home thumbnail prep by 1 frame on playback entry',
      (tester) async {
        final controller = createControlCenterTestController();
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.historyStore.upsert(_makeRecentEntry(1));
        await controller.historyStore.upsert(_makeRecentEntry(2));

        final cache = _CountingThumbCache();
        late BuildContext capturedContext;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) {
                capturedContext = context;
                return const SizedBox.shrink();
              },
            ),
          ),
        );

        final coordinator = HomeShelfCoverCoordinator(
          readController: () => controller,
          readCache: () => cache,
          readLibmpvPath: () => null,
          readContext: () => capturedContext,
          isMounted: () => capturedContext.mounted,
        );
        addTearDown(coordinator.dispose);

        await controller.openMediaItem(
          const MediaItem(
            id: 'w2b-show-1-ep1',
            providerId: 'local_file',
            locator: 'C:/videos/W2B_Show_1 - 01.mkv',
            displayTitle: 'W2B Show 1',
            kind: MediaSourceKind.localFile,
          ),
          showToast: false,
        );
        expect(controller.mediaVisible, isTrue);
        expect(
          controller.homeShelf.entries.any((e) => e.thumbnailKey != null),
          isTrue,
        );

        coordinator.syncRecentCover(wasMediaVisible: false);
        expect(
          cache.precacheCalls,
          0,
          reason: 'Non-critical thumbnail precache must not run synchronously at 0ms',
        );

        await tester.pump();
        expect(cache.precacheCalls, 1);
      },
    );
  });

  group('HomeMatrixBackground decoupled static cache & ambient tint', () {
    Future<Color> sampleBottomGlowPixel(WidgetTester tester) async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey<String>('home-matrix-ambient-glow')),
      );
      final pixel = await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final bytes = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          final w = image.width;
          final h = image.height;
          final x = (w * 0.28).round().clamp(0, w - 1);
          final y = (h * 0.94).round().clamp(0, h - 1);
          final idx = (y * w + x) * 4;
          final data = bytes!.buffer.asUint8List(
            bytes.offsetInBytes,
            bytes.lengthInBytes,
          );
          return Color.fromARGB(
            data[idx + 3],
            data[idx],
            data[idx + 1],
            data[idx + 2],
          );
        } finally {
          image.dispose();
        }
      });
      return pixel!;
    }

    testWidgets(
      'matrix ambient glow renders neutral slate when OFF and colored cover hue when ON',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(800, 600));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tint = ValueNotifier<int?>(null);
        addTearDown(tint.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                const AppearancePreferences(
                  accent: VelaAccentPalette.sakuraPink,
                ),
              ),
              child: Scaffold(
                body: SizedBox.expand(
                  child: HomeMatrixBackground(
                    ambientTintArgb: tint,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );

        final offPixel = await sampleBottomGlowPixel(tester);
        expect(_rgbChroma(offPixel), lessThanOrEqualTo(0x10));

        tint.value = 0xFFC54926;
        await tester.pump();
        final onPixel = await sampleBottomGlowPixel(tester);
        expect(_rgbChroma(onPixel), greaterThan(_rgbChroma(offPixel)));
        expect(
          (onPixel.toARGB32() >> 24) & 0xFF,
          greaterThan((offPixel.toARGB32() >> 24) & 0xFF),
        );
      },
    );
    testWidgets(
      'changing ambientTintArgb does not rebuild static character Picture and keeps static glyphs <= 140',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(960, 640));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tint = ValueNotifier<int?>(null);
        addTearDown(tint.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences.defaults,
              ),
              child: Scaffold(
                body: SizedBox.expand(
                  child: HomeMatrixBackground(
                    ambientTintArgb: tint,
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        );

        final state = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );
        expect(state.staticPictureBuildCount, 1);
        expect(state.staticGlyphPainterCount, inInclusiveRange(1, 140));
        expect(state.isAnimating, isFalse);

        // Asynchronously resolve cover tint and toggle colors multiple times.
        tint.value = 0xFFC54926;
        await tester.pump();
        tint.value = 0xFF3A60C8;
        await tester.pump();
        tint.value = null;
        await tester.pump();

        expect(
          state.staticPictureBuildCount,
          1,
          reason: 'Tint changes must never rebuild the static 2,000+ glyph Picture',
        );
        expect(state.staticGlyphPainterCount, lessThanOrEqualTo(140));
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);

        // Trigger concurrent tap ripples; static glyph cache remains bounded <= 140.
        await tester.tapAt(const Offset(180, 160));
        await tester.pump(const Duration(milliseconds: 80));
        await tester.tapAt(const Offset(420, 320));
        await tester.pump(const Duration(milliseconds: 80));
        expect(state.activeRippleCount, 2);
        expect(state.staticPictureBuildCount, 1);
        expect(state.staticGlyphPainterCount, lessThanOrEqualTo(140));

        await tester.pump(const Duration(milliseconds: 750));
        expect(state.isAnimating, isFalse);
        expect(state.activeRippleCount, 0);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );
  });
}
