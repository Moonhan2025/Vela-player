import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/cinema_curtain_transition.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/playback_loading_overlay.dart';
import 'package:vela_desktop/src/ui/vela_loading_indicator.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        kTestRuntimeConfig;

const MediaItem _sampleEpisode = MediaItem(
  id: 'w2a-ep-1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Cinema Test Show - 01.mkv',
  locator: 'C:/videos/Cinema Test Show - 01.mkv',
);

const MediaItem _nextEpisode = MediaItem(
  id: 'w2a-ep-2',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'Cinema Test Show - 02.mkv',
  locator: 'C:/videos/Cinema Test Show - 02.mkv',
);

class _ControllableBackend extends ControlCenterFakePlayerBackend {
  Completer<void>? openGate;
  bool throwOnOpen = false;
  bool stayIdleOnOpen = false;

  final _customStateController = StreamController<PlaybackState>.broadcast();
  PlaybackState _customState = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _customState;

  @override
  Stream<PlaybackState> get stateStream => _customStateController.stream;

  void emitState(PlaybackState state) {
    _customState = state;
    _customStateController.add(state);
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    final gate = openGate;
    if (gate != null) {
      await gate.future;
    }
    if (throwOnOpen) {
      throw StateError('Simulated open failure');
    }
    if (stayIdleOnOpen) {
      _customState = PlaybackState(
        status: PlaybackStatus.idle,
        currentUri: request.uri,
      );
      _customStateController.add(_customState);
      return;
    }
    _customState = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
    );
    _customStateController.add(_customState);
  }

  @override
  Future<void> dispose() async {
    await _customStateController.close();
    await super.dispose();
  }
}

VelaPlayerController _makeController(_ControllableBackend backend) =>
    VelaPlayerController(
      runtimeConfig: kTestRuntimeConfig,
      playerBackend: backend,
      qualityEngine: ControlCenterFakeQualityEngine(),
      danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
      mediaProvider: ControlCenterFakeMediaProvider(),
      identityResolver: ControlCenterFakeMediaProvider(),
      historyStore: LocalWatchHistoryStore(persistToDisk: false),
    );

void main() {
  group('HomeMatrixBackground dense obsidian cipher weave', () {
    testWidgets(
      'uses 1 whole-row TextPainter per row, soft-cloud dstIn mask, zero rebuild on tint change, and clean ripple/dispose',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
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
        final expectedRows = (720.0 / 14.8).ceil(); // 49 rows
        expect(state.staticPictureBuildCount, 1);
        expect(state.staticRowPainterCount, expectedRows);
        expect(state.staticGlyphPainterCount, expectedRows);
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);

        // Verify the baked picture actually renders soft monochrome cipher pixels
        // with restrained resting alpha (never opaque white and never blank).
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey<String>('empty-stage-precision-grid')),
        );
        final stats = await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            );
            final data = bytes!.buffer.asUint8List(
              bytes.offsetInBytes,
              bytes.lengthInBytes,
            );
            var nonZeroPixels = 0;
            var maxAlpha = 0;
            for (var i = 3; i < data.length; i += 4) {
              final a = data[i];
              if (a > 0) {
                nonZeroPixels++;
                if (a > maxAlpha) maxAlpha = a;
              }
            }
            return (nonZeroPixels: nonZeroPixels, maxAlpha: maxAlpha);
          } finally {
            image.dispose();
          }
        });
        expect(stats!.nonZeroPixels, greaterThan(1000));
        // Soft cloud peaks stay restrained (~0.09-0.15 => alpha <= 45/255).
        expect(stats.maxAlpha, inInclusiveRange(4, 48));

        // Ambient cover tint changes must never rebuild the static ui.Picture.
        tint.value = 0xFFC54926;
        await tester.pump();
        tint.value = 0xFF3A60C8;
        await tester.pump();
        tint.value = null;
        await tester.pump();
        expect(state.staticPictureBuildCount, 1);
        expect(state.isAnimating, isFalse);

        // 3 concurrent tap ripples work and clean up on dispose without leaks.
        await tester.tapAt(const Offset(180, 160));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(const Offset(420, 280));
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(const Offset(760, 420));
        await tester.pump();
        expect(state.activeRippleCount, 3);
        expect(state.isAnimating, isTrue);

        // Disposing mid-ripple must cleanly tear down ticker and picture cache.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );
  });

  testWidgets('loader stops and resumes on motion changes without rebuilding the page', (tester) async {
    Future<void> mount(bool reduce) => tester.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences(
          reduceMotion: reduce, oledPureBlack: true,
        )),
        child: const Center(child: VelaLoadingIndicator(size: 36)),
      ),
    ));
    await mount(false);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 1);
    expect(tester.getSize(find.byType(VelaLoadingIndicator)), const Size.square(36));
    await mount(true);
    expect(tester.binding.transientCallbackCount, 0);
    await mount(false);
    expect(tester.binding.transientCallbackCount, 1);
    await tester.pumpWidget(const SizedBox());
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('suppressed playback loader has no active ticker', (tester) async {
    final opening = ValueNotifier(const MediaOpeningState(isOpening: true));
    addTearDown(opening.dispose);
    await tester.pumpWidget(MaterialApp(home: PlaybackLoadingOverlay(
      openingMediaNotifier: opening, suppressed: true,
    )));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.binding.transientCallbackCount, 0);
  });

  testWidgets('a replacement open owns a fresh reveal and timeout during hold', (tester) async {
    final opening = ValueNotifier(const MediaOpeningState(isOpening: true, displayTitle: 'A'));
    final playback = ValueNotifier(const PlaybackState());
    addTearDown(opening.dispose);
    addTearDown(playback.dispose);
    await tester.pumpWidget(MaterialApp(home: CinemaCurtainTransition(
      mediaVisible: true, openingMediaNotifier: opening,
      playbackStateListenable: playback, homeBuilder: (_) => const SizedBox(),
      playbackBuilder: (_) => const SizedBox(),
    )));
    final state = tester.state<CinemaCurtainTransitionState>(find.byType(CinemaCurtainTransition));
    await tester.pump(const Duration(milliseconds: 1490));
    opening.value = const MediaOpeningState(isOpening: true, displayTitle: 'B');
    playback.value = const PlaybackState(status: PlaybackStatus.playing);
    await tester.pump(const Duration(milliseconds: 11));
    expect(state.phase, CinemaCurtainPhase.curtainHolding);
    expect(state.isLoadingIndicatorVisible, isFalse);
    await tester.pump(const Duration(milliseconds: 439));
    expect(find.text('B'), findsOneWidget);
    expect(find.text('A'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(tester.binding.transientCallbackCount, 0);
  });

  group('CinemaCurtainTransition state machine & edge cases', () {
    testWidgets(
      'fast open: 160ms dim (scale 1.0->0.97) -> curtainHolding -> 140ms lift -> idlePlayback with zero indicator flash',
      (tester) async {
        final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
        final playback = ValueNotifier<PlaybackState>(const PlaybackState());
        var mediaVisible = false;
        final suppressedEvents = <bool>[];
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
                onSuppressLoadingOverlayChanged: suppressedEvents.add,
                homeBuilder: (_) => const ColoredBox(
                  key: ValueKey('home-marker'),
                  color: Color(0xFF0D0D0D),
                ),
                playbackBuilder: (_) => const SizedBox.expand(
                  key: ValueKey('playback-marker'),
                ),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(state.isAnimating, isFalse);

        // Start opening at t=0.
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'Fast Open',
          phaseLabel: '正在打开',
        );
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);
        expect(suppressedEvents.last, isTrue);
        expect(find.byKey(const ValueKey('home-marker')), findsOneWidget);
        expect(find.byKey(const ValueKey('cinema-curtain-home-backdrop')), findsOneWidget);
        expect(find.byKey(const ValueKey('playback-marker')), findsNothing);

        // Mid-dimming (~80ms): home scales down smoothly between 1.0 and 0.97.
        await tester.pump(const Duration(milliseconds: 80));
        expect(state.homeScale, inInclusiveRange(0.97, 0.999));
        expect(state.curtainOpacity, greaterThan(0.0));
        expect(state.curtainOpacity, lessThan(1.0));

        // Finish 160ms dimming -> curtainHolding.
        await tester.pump(const Duration(milliseconds: 85));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(state.curtainOpacity, 1.0);
        expect(state.isLoadingIndicatorVisible, isFalse);

        // Playback mounts behind opaque curtain and signals ready at ~220ms (<450ms).
        mediaVisible = true;
        await pumpCurtain();
        expect(find.byKey(const ValueKey('playback-marker')), findsOneWidget);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsOneWidget);

        playback.value = const PlaybackState(status: PlaybackStatus.playing);
        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.liftingCurtain);
        expect(state.isLoadingIndicatorVisible, isFalse);
        expect(find.byKey(const ValueKey('cinema-curtain-loading-indicator')), findsNothing);

        // Finish 140ms curtain lift -> idlePlayback with zero overdraw & 0% wakeup.
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
        expect(state.isAnimating, isFalse);
        expect(suppressedEvents.last, isFalse);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);
        expect(find.byKey(const ValueKey('home-marker')), findsNothing);
        expect(find.byKey(const ValueKey('playback-marker')), findsOneWidget);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      'slow open (>450ms) reveals restrained loading indicator on curtain and cleanly dismisses on first frame',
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
                homeBuilder: (_) => const SizedBox.expand(),
                playbackBuilder: (_) => const SizedBox.expand(),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );

        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'Slow Disk Show.mkv',
          phaseLabel: '正在打开',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 165));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(state.isLoadingIndicatorVisible, isFalse);
        expect(find.byKey(const ValueKey('cinema-curtain-loading-indicator')), findsNothing);

        // Advance past 450ms -> minimal loading indicator fades in.
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 180));
        expect(state.isLoadingIndicatorVisible, isTrue);
        expect(find.byKey(const ValueKey('cinema-curtain-loading-indicator')), findsOneWidget);
        expect(find.text('Slow Disk Show.mkv'), findsOneWidget);

        // First frame arrives via position > 0 -> lifts cleanly.
        mediaVisible = true;
        await pumpCurtain();
        playback.value = const PlaybackState(
          status: PlaybackStatus.buffering,
          position: Duration(milliseconds: 16),
        );
        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.liftingCurtain);

        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
        expect(find.byKey(const ValueKey('cinema-curtain-loading-indicator')), findsNothing);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      '1500ms fallback timeout lifts curtain when mediaVisible is true even if status stays idle; never lifts while !mediaVisible',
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
                homeBuilder: (_) => const SizedBox.expand(key: ValueKey('home')),
                playbackBuilder: (_) => const SizedBox.expand(key: ValueKey('play')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );

        // Case 1: mediaVisible is still false at 1500ms -> MUST NOT lift (ADR-001 guard).
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'Slow Pre-Reveal',
          phaseLabel: '正在打开',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 165));
        await tester.pump(const Duration(milliseconds: 1550));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsOneWidget);

        // Now mediaVisible becomes true and opening ends (even with status still idle) -> lifts!
        mediaVisible = true;
        await pumpCurtain();
        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.liftingCurtain);
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);

        // Return home, then test Case 2: mediaVisible is true while status stays idle for 1500ms.
        mediaVisible = false;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idleHome);

        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        mediaVisible = true;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 165));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);

        // Just before 1500ms fallback, curtain must still hold.
        await tester.pump(const Duration(milliseconds: 1490));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);

        // Passing 1500ms fallback triggers curtain lift even with idle status.
        await tester.pump(const Duration(milliseconds: 20));
        expect(state.phase, CinemaCurtainPhase.liftingCurtain);
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );

    testWidgets(
      'open failure / cancellation mid-dimming and mid-holding aborts cleanly to idleHome and allows re-open',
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
                homeBuilder: (_) => const SizedBox.expand(key: ValueKey('home')),
                playbackBuilder: (_) => const SizedBox.expand(key: ValueKey('play')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );

        // Fail mid-dimming (~80ms).
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);

        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);

        // Fail mid-holding (>500ms, after loading indicator appeared).
        opening.value = const MediaOpeningState(
          isOpening: true,
          displayTitle: 'Failing Stream',
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 165));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 180));
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(state.isLoadingIndicatorVisible, isTrue);

        opening.value = const MediaOpeningState();
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(state.isLoadingIndicatorVisible, isFalse);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);
        expect(tester.binding.transientCallbackCount, 0);

        // Re-open works normally.
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        mediaVisible = true;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 165));
        playback.value = const PlaybackState(status: PlaybackStatus.playing);
        opening.value = const MediaOpeningState();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
      },
    );

    testWidgets(
      'returningHome renders opaque stageMaskColor / OLED black backdrop (no desktop bleed-through) and handles re-open mid-return',
      (tester) async {
        final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
        final playback = ValueNotifier<PlaybackState>(
          const PlaybackState(status: PlaybackStatus.playing),
        );
        var mediaVisible = true;
        var oled = false;
        addTearDown(opening.dispose);
        addTearDown(playback.dispose);

        Future<void> pumpCurtain() => tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences(oledPureBlack: oled),
              ),
              child: CinemaCurtainTransition(
                mediaVisible: mediaVisible,
                openingMediaNotifier: opening,
                playbackStateListenable: playback,
                homeBuilder: (_) => const SizedBox.expand(key: ValueKey('home')),
                playbackBuilder: (_) => const SizedBox.expand(key: ValueKey('play')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );
        expect(state.phase, CinemaCurtainPhase.idlePlayback);

        // Return home (standard dark #0D0D0D backdrop).
        mediaVisible = false;
        await pumpCurtain();
        expect(state.phase, CinemaCurtainPhase.returningHome);
        final backdrop = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('cinema-curtain-return-backdrop')),
        );
        expect(backdrop.color.a, 1.0);
        expect(backdrop.color, const Color(0xFF0D0D0D));

        await tester.pump(const Duration(milliseconds: 70));
        expect(state.homeScale, inInclusiveRange(0.985, 1.0));
        expect(state.homeOpacity, greaterThan(0.0));
        expect(state.homeOpacity, lessThan(1.0));

        await tester.pump(const Duration(milliseconds: 80));
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(tester.binding.transientCallbackCount, 0);

        // Return home under OLED pure black -> opaque #000000 backdrop, and interrupt mid-return with new open.
        oled = true;
        mediaVisible = true;
        await pumpCurtain();
        await tester.pump(const Duration(milliseconds: 165));
        await tester.pump(const Duration(milliseconds: 145));
        expect(state.phase, CinemaCurtainPhase.idlePlayback);

        mediaVisible = false;
        await pumpCurtain();
        expect(state.phase, CinemaCurtainPhase.returningHome);
        final oledBackdrop = tester.widget<ColoredBox>(
          find.byKey(const ValueKey('cinema-curtain-return-backdrop')),
        );
        expect(oledBackdrop.color, const Color(0xFF000000));

        // Interrupt mid-return at 50ms with new open.
        await tester.pump(const Duration(milliseconds: 50));
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'reduceMotion cuts instantaneously (0ms, zero tickers) including mid-transition toggle',
      (tester) async {
        final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
        final playback = ValueNotifier<PlaybackState>(const PlaybackState());
        var mediaVisible = false;
        var reduceMotion = true;
        addTearDown(opening.dispose);
        addTearDown(playback.dispose);

        Future<void> pumpCurtain() => tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences(reduceMotion: reduceMotion),
              ),
              child: CinemaCurtainTransition(
                mediaVisible: mediaVisible,
                openingMediaNotifier: opening,
                playbackStateListenable: playback,
                homeBuilder: (_) => const SizedBox.expand(key: ValueKey('home')),
                playbackBuilder: (_) => const SizedBox.expand(key: ValueKey('play')),
              ),
            ),
          ),
        );

        await pumpCurtain();
        final state = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );

        // Under reduceMotion: opening cuts straight to curtainHolding, then straight to idlePlayback.
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);

        mediaVisible = true;
        playback.value = const PlaybackState(status: PlaybackStatus.playing);
        opening.value = const MediaOpeningState();
        await pumpCurtain();
        expect(state.phase, CinemaCurtainPhase.idlePlayback);
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);

        // Return home cuts straight to idleHome.
        mediaVisible = false;
        await pumpCurtain();
        expect(state.phase, CinemaCurtainPhase.idleHome);
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);

        // Toggling reduceMotion ON mid-dimming snaps immediately without leak.
        reduceMotion = false;
        await pumpCurtain();
        opening.value = const MediaOpeningState(isOpening: true);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 60));
        expect(state.phase, CinemaCurtainPhase.dimmingToBlack);

        reduceMotion = true;
        await pumpCurtain();
        expect(state.phase, CinemaCurtainPhase.curtainHolding);
        expect(state.isAnimating, isFalse);
        expect(tester.binding.transientCallbackCount, 0);
      },
    );
  });

  group('VelaShellPage CinemaCurtainTransition integration', () {
    testWidgets(
      'poster click & openMediaItem drive CinemaCurtainTransition, suppress duplicate PlaybackLoadingOverlay during curtain, and keep in-playback switch spinner active',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final dir = Directory.systemTemp.createTempSync('vela_w2a_shell_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final videoFile = File(p.join(dir.path, 'Cinema Test Show - 01.mkv'))
          ..writeAsBytesSync(const <int>[0]);

        final backend = _ControllableBackend()..openGate = Completer<void>();
        final controller = _makeController(backend);
        addTearDown(controller.dispose);

        await tester.runAsync(() async {
          await controller.setSkipStartupSplash(true);
          await controller.initialize();
          await controller.historyStore.upsert(
            RecentWatchEntry(
              locator: videoFile.path,
              displayTitle: _sampleEpisode.displayTitle,
              episodeKey: 'w2a-ep-1',
              lastPosition: Duration.zero,
              duration: const Duration(minutes: 24),
              lastOpenedAt: DateTime.utc(2026, 7, 1),
            ),
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            home: VelaShellPage(
              controller: controller,
              imeGuard: const NoopImeGuard(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        final curtainState = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );
        expect(curtainState.phase, CinemaCurtainPhase.idleHome);

        // Click poster card on home -> 0ms parallel open + dimmingToBlack.
        await tester.tap(find.byType(VelaPosterCard).first);
        await tester.pump();
        expect(curtainState.phase, CinemaCurtainPhase.dimmingToBlack);
        expect(
          find.byKey(const ValueKey('playback-loading-suppressed-opacity')),
          findsOneWidget,
        );
        final suppressedOpacity = tester.widget<Opacity>(
          find.byKey(const ValueKey('playback-loading-suppressed-opacity')),
        );
        expect(suppressedOpacity.opacity, 0.0);

        // Advance past 160ms dim -> curtainHolding, then >450ms -> curtain indicator.
        await tester.pump(const Duration(milliseconds: 165));
        expect(curtainState.phase, CinemaCurtainPhase.curtainHolding);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 180));
        expect(find.byKey(const ValueKey('cinema-curtain-loading-indicator')), findsOneWidget);

        final indicators = find.byType(VelaLoadingIndicator);
        expect(indicators.evaluate().where((e) => TickerMode.valuesOf(e).enabled), hasLength(1));
        // Complete backend open -> lifts curtain to idlePlayback.
        backend.openGate!.complete();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        expect(curtainState.phase, CinemaCurtainPhase.liftingCurtain);

        await tester.pump(const Duration(milliseconds: 150));
        expect(curtainState.phase, CinemaCurtainPhase.idlePlayback);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);

        // In-playback episode switch must NOT run curtain and MUST show PlaybackLoadingOverlay unsuppressed.
        backend.openGate = Completer<void>();
        final switchFuture = controller.openMediaItem(_nextEpisode, showToast: false);
        await tester.pump();
        expect(curtainState.phase, CinemaCurtainPhase.idlePlayback);
        expect(
          find.byKey(const ValueKey('playback-loading-suppressed-opacity')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byType(PlaybackLoadingOverlay),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byType(PlaybackLoadingOverlay),
            matching: find.text(_nextEpisode.displayTitle),
          ),
          findsNothing,
        );
        backend.openGate!.complete();
        await switchFuture;
        await tester.pump();

        // Close playback -> returningHome -> idleHome.
        await controller.closeCurrentMedia();
        await tester.pump();
        expect(curtainState.phase, CinemaCurtainPhase.returningHome);
        expect(find.byKey(const ValueKey('cinema-curtain-return-backdrop')), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 150));
        expect(curtainState.phase, CinemaCurtainPhase.idleHome);

        // Unmount shell and drain any background Bangumi rate-limit timer.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'startupArgs open entry and Windows-style post-reveal open failure settle cleanly without stuck black curtain',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final dir = Directory.systemTemp.createTempSync('vela_w2a_args_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final videoFile = File(p.join(dir.path, 'Startup Show - 01.mkv'))
          ..writeAsBytesSync(const <int>[0]);

        final backend = _ControllableBackend()..openGate = Completer<void>();
        final controller = _makeController(backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: VelaShellPage(
              controller: controller,
              startupArgs: <String>[videoFile.path],
              imeGuard: const NoopImeGuard(),
            ),
          ),
        );
        await tester.pump();

        final curtainState = tester.state<CinemaCurtainTransitionState>(
          find.byType(CinemaCurtainTransition),
        );
        expect(
          curtainState.phase,
          anyOf(
            CinemaCurtainPhase.dimmingToBlack,
            CinemaCurtainPhase.curtainHolding,
          ),
        );

        backend.openGate!.complete();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(curtainState.phase, CinemaCurtainPhase.idlePlayback);

        // Simulate open failure after mediaVisible had briefly turned true.
        await controller.closeCurrentMedia();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));
        expect(curtainState.phase, CinemaCurtainPhase.idleHome);

        backend.throwOnOpen = true;
        await controller.openMediaItem(_sampleEpisode, showToast: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(curtainState.phase, CinemaCurtainPhase.idleHome);
        expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );
  });
}
