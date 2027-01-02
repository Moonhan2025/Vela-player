import 'dart:ui' show PointerDeviceKind;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/update/installer_update_state.dart';
import 'package:vela_desktop/src/update/vela_self_update_controller.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/cinema_curtain_transition.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_end_overlay.dart';
import 'package:vela_desktop/src/ui/vela_overlay_transition.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeDanmakuPipeline,
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        createControlCenterTestController,
        kTestRuntimeConfig,
        testEnhancementStatus;

void main() {
  group('Control center W2B refinements', () {
    testWidgets('AboutVelaPane removes footnotes and aligns equal-height cards >=600px', (tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AboutVelaPane(
              onShowChangelog: () {},
              onOpenDiagnostics: () {},
              onOpenLink: (_) {},
            ),
          ),
        ),
      );

      expect(find.textContaining('AGPL-3.0'), findsNothing);
      expect(find.textContaining('感谢 mpv'), findsNothing);
      expect(find.byType(IntrinsicHeight), findsOneWidget);

      final cards = find.descendant(
        of: find.byType(AboutVelaPane),
        matching: find.byType(ControlCenterCard),
      );
      expect(cards, findsNWidgets(2));
      final firstRect = tester.getRect(cards.first);
      final secondRect = tester.getRect(cards.last);
      expect(firstRect.top, secondRect.top);
      expect(firstRect.height, closeTo(secondRect.height, 0.5));
    });

    testWidgets('DiagnosticsPane removes top hint and aligns sidecar as KeyValue without parens', (tester) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      final status = ValueNotifier(testEnhancementStatus());
      addTearDown(status.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DiagnosticsPane(
              controller: controller,
              enhancementStatus: status,
              snapshotLoader: () async =>
                  const StartupEnvironmentSnapshot(status: StartupStatus.ready),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('复制系统、显卡'), findsNothing);
      final sidecarKv = find.byKey(const ValueKey('diagnostics-sidecar-state'));
      expect(sidecarKv, findsOneWidget);
      expect(tester.widget(sidecarKv), isA<ControlCenterKeyValue>());
      expect(find.text('未配置'), findsOneWidget);
      expect(find.textContaining('（idle）'), findsNothing);

      final libmpvLabel = find.text('libmpv SHA-256');
      final sidecarLabel = find.text('弹幕服务');
      expect(
        tester.getTopLeft(libmpvLabel).dx,
        tester.getTopLeft(sidecarLabel).dx,
      );
    });

    testWidgets('GeneralUpdatePane uses ControlCenterSwitchRow and formatDownloadProgress without total', (tester) async {
      final update = _FakeUpdateController();
      addTearDown(update.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GeneralUpdatePane(controller: update),
          ),
        ),
      );
      await tester.pump();

      final toggleRow = find.ancestor(
        of: find.byKey(const ValueKey('general-prerelease-channel')),
        matching: find.byType(ControlCenterSwitchRow),
      );
      expect(toggleRow, findsOneWidget);
      expect(
        tester.widget<ControlCenterSwitchRow>(toggleRow).card,
        isFalse,
      );

      update.progress.value = const UpdateProgressSnapshot(
        phase: UpdatePhase.downloading,
        receivedBytes: 1536 * 1024,
        totalBytes: null,
        bytesPerSecond: 512 * 1024,
      );
      await tester.pump();

      final expectedText = formatDownloadProgress(
        receivedBytes: 1536 * 1024,
        totalBytes: null,
        bytesPerSecond: 512 * 1024,
      );
      expect(find.text(expectedText), findsOneWidget);
      expect(find.textContaining('字节'), findsNothing);
    });

    testWidgets('AppearanceSettingsPane eliminates _switchCard, keeps stable height enabled/disabled, omits Reduce Motion', (tester) async {
      final prefs = ValueNotifier(
        const AppearancePreferences(oledPureBlack: false),
      );
      addTearDown(prefs.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AppearanceSettingsPane(
              preferencesListenable: prefs,
              onAccentChanged: (_) {},
              onOledPureBlackChanged: (v) =>
                  prefs.value = prefs.value.copyWith(oledPureBlack: v),
              onBackgroundTextureChanged: (_) {},
              onHomeAmbientTintChanged: (v) =>
                  prefs.value = prefs.value.copyWith(homeAmbientTintEnabled: v),
            ),
          ),
        ),
      );

      expect(find.text('减弱动画（Reduce Motion）'), findsNothing);
      final switchRows = find.byType(ControlCenterSwitchRow);
      expect(switchRows, findsNWidgets(2));
      for (final card in tester.widgetList<ControlCenterCard>(
        find.descendant(of: switchRows, matching: find.byType(ControlCenterCard)),
      )) {
        expect(card.clipBehavior, Clip.antiAlias);
        expect(card.padding, EdgeInsets.zero);
      }

      final ambientRow = find.ancestor(
        of: find.text('封面环境光'),
        matching: find.byType(ControlCenterSwitchRow),
      );
      expect(find.text('纯黑主题下不可用。'), findsNothing);
      final enabledHeight = tester.getSize(ambientRow).height;

      prefs.value = prefs.value.copyWith(oledPureBlack: true);
      await tester.pump();
      expect(find.text('纯黑主题下不可用。'), findsOneWidget);
      final disabledHeight = tester.getSize(ambientRow).height;
      expect(disabledHeight, greaterThanOrEqualTo(enabledHeight));

      prefs.value = prefs.value.copyWith(oledPureBlack: false);
      await tester.pump();
      expect(find.text('纯黑主题下不可用。'), findsNothing);
      expect(
        (tester.getSize(ambientRow).height - enabledHeight).abs(),
        lessThanOrEqualTo(1.0),
      );
    });

    testWidgets('ControlCenterOverlay nests Reduce Motion under Low Memory Mode and syncs scope', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final settings = AppSettingsStore(persistToDisk: false);
      final controller = createControlCenterTestController(
        settingsStore: settings,
        danmakuPipeline: VelaDanmakuPipeline(runtimeSettings: settings),
      );
      final appearance = AppearanceStore();
      addTearDown(controller.dispose);
      addTearDown(settings.dispose);
      addTearDown(appearance.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: controller.enhancementStatus,
              appearanceStore: appearance,
              onClose: () {},
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('control-center-nav-startup')));
      await tester.pumpAndSettle();
      final lowMemSwitch = find.byKey(const ValueKey('playback-low-memory-mode'));
      final subReduceMotion =
          find.byKey(const ValueKey('playback-low-memory-reduce-motion'));
      expect(lowMemSwitch, findsOneWidget);
      expect(subReduceMotion, findsNothing);

      final startupPaneFinder =
          find.byKey(const ValueKey('control-center-startup-pane'));
      expect(
        VelaAppearanceScope.of(tester.element(startupPaneFinder)).reduceMotion,
        isFalse,
      );

      await tester.ensureVisible(lowMemSwitch);
      await tester.tap(lowMemSwitch);
      await tester.pumpAndSettle();

      expect(controller.runtimePreferencesListenable.value.lowMemoryMode, isTrue);
      expect(
        controller.runtimePreferencesListenable.value.lowMemoryReduceMotion,
        isTrue,
      );
      expect(subReduceMotion, findsOneWidget);
      expect(
        VelaAppearanceScope.of(tester.element(startupPaneFinder)).reduceMotion,
        isTrue,
      );

      await tester.ensureVisible(subReduceMotion);
      await tester.tap(subReduceMotion);
      await tester.pumpAndSettle();

      expect(controller.runtimePreferencesListenable.value.lowMemoryMode, isTrue);
      expect(
        controller.runtimePreferencesListenable.value.lowMemoryReduceMotion,
        isFalse,
      );
      expect(
        VelaAppearanceScope.of(tester.element(startupPaneFinder)).reduceMotion,
        isFalse,
      );
    });
  });

  group('VelaOverlayTransition & overlay animations (0% idle wakeup)', () {
    testWidgets('enter/exit complete with 0% idle wakeup and collapse when hidden', (tester) async {
      final visible = ValueNotifier<bool>(false);
      addTearDown(visible.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
            child: ValueListenableBuilder<bool>(
              valueListenable: visible,
              builder: (context, show, _) => VelaOverlayTransition(
                visible: show,
                child: const Text('transition-body'),
              ),
            ),
          ),
        ),
      );

      final state = tester.state<VelaOverlayTransitionState>(
        find.byType(VelaOverlayTransition),
      );
      expect(state.isAnimating, isFalse);
      expect(find.text('transition-body'), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);

      visible.value = true;
      await tester.pump();
      expect(state.isAnimating, isTrue);
      expect(find.text('transition-body'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 180));
      expect(state.isAnimating, isFalse);
      expect(tester.binding.transientCallbackCount, 0);

      visible.value = false;
      await tester.pump();
      expect(state.isAnimating, isTrue);
      // Exiting overlay must ignore pointer hits immediately.
      final ignore = tester.widget<IgnorePointer>(
        find.ancestor(
          of: find.text('transition-body'),
          matching: find.byType(IgnorePointer),
        ).first,
      );
      expect(ignore.ignoring, isTrue);

      await tester.pump(const Duration(milliseconds: 140));
      expect(state.isAnimating, isFalse);
      expect(find.text('transition-body'), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('MediaStatsOverlay animates hidden <-> temporary/pinned and stops idle tickers', (tester) async {
      final controller = createControlCenterTestController();
      final uiFps = ValueNotifier<double>(120.0);
      final mode = ValueNotifier<MediaStatsOverlayMode>(MediaStatsOverlayMode.hidden);
      addTearDown(controller.dispose);
      addTearDown(uiFps.dispose);
      addTearDown(mode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<MediaStatsOverlayMode>(
              valueListenable: mode,
              builder: (context, m, _) => MediaStatsOverlay(
                controller: controller,
                mode: m,
                uiFpsListenable: uiFps,
                onClose: () => mode.value = MediaStatsOverlayMode.hidden,
              ),
            ),
          ),
        ),
      );

      expect(find.byKey(const ValueKey('media-stats-overlay')), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);

      mode.value = MediaStatsOverlayMode.pinned;
      await tester.pump();
      expect(find.byKey(const ValueKey('media-stats-overlay')), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 180));
      expect(tester.binding.transientCallbackCount, 0);

      mode.value = MediaStatsOverlayMode.hidden;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 140));
      expect(find.byKey(const ValueKey('media-stats-overlay')), findsNothing);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('CommandPaletteOverlay and PlaybackEndOverlay wrap with VelaOverlayTransition', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CommandPaletteOverlay(
              entries: const [
                CommandPaletteEntry(
                  id: 'a',
                  kind: CommandPaletteEntryKind.controlCenterSection,
                  title: '播放设置',
                ),
              ],
              onSelected: (_) {},
              onClose: () {},
            ),
          ),
        ),
      );
      expect(find.byType(VelaOverlayTransition), findsWidgets);
      await tester.pump(const Duration(milliseconds: 200));
      for (final state in tester.stateList<VelaOverlayTransitionState>(
        find.byType(VelaOverlayTransition),
      )) {
        expect(state.isAnimating, isFalse);
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlaybackEndOverlay(
              currentTitle: 'EP 01',
              onReplay: () {},
              onOpenQueue: () {},
              onHome: () {},
            ),
          ),
        ),
      );
      expect(find.byType(VelaOverlayTransition), findsWidgets);
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('showControlCenterDialog applies Scale+Fade transition and honors Reduce Motion', (tester) async {
      for (final reduceMotion in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: VelaAppearanceScope(
              tokens: VelaVisualTokens.fromPreferences(
                AppearancePreferences(reduceMotion: reduceMotion),
              ),
              child: Scaffold(
                body: Builder(
                  builder: (context) => TextButton(
                    onPressed: () => showControlCenterDialog<void>(
                      context: context,
                      builder: (_) => const AlertDialog(title: Text('dialog')),
                    ),
                    child: const Text('open-dialog'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open-dialog'));
        await tester.pump();
        if (!reduceMotion) {
          expect(find.byType(ScaleTransition), findsWidgets);
          expect(find.byType(FadeTransition), findsWidgets);
        } else {
          expect(
            find.ancestor(
              of: find.byType(AlertDialog),
              matching: find.byType(ScaleTransition),
            ),
            findsNothing,
          );
        }
        await tester.pumpAndSettle();
        expect(find.text('dialog'), findsOneWidget);
        await tester.tapAt(const Offset(4, 4));
        await tester.pumpAndSettle();
        expect(find.text('dialog'), findsNothing);
      }
    });
  });

  group('HomeMatrixBackground & CinemaCurtainTransition', () {
    testWidgets('hover stays 0% wakeup; tap starts ~700ms ripple and stops cleanly without blocking buttons', (tester) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);
      var openedCenter = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
            child: Scaffold(
              body: EmptyStageHome(
                controller: controller,
                onOpenControlCenter: () => openedCenter++,
              ),
            ),
          ),
        ),
      );

      final matrixState = tester.state<HomeMatrixBackgroundState>(
        find.byType(HomeMatrixBackground),
      );
      expect(matrixState.isAnimating, isFalse);
      expect(tester.binding.transientCallbackCount, 0);

      // Mouse hover must NEVER wake up any animation.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(20, 20));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(const Offset(180, 180));
      await tester.pump();
      expect(matrixState.isAnimating, isFalse);
      expect(tester.binding.transientCallbackCount, 0);

      // Tapping the control-center button both triggers the ripple AND invokes button callback.
      await tester.tap(find.byKey(const ValueKey('empty-open-control-center')));
      await tester.pump();
      expect(openedCenter, 1);
      expect(matrixState.isAnimating, isTrue);
      expect(matrixState.activeRippleOrigin, isNotNull);

      await tester.pump(const Duration(milliseconds: 720));
      expect(matrixState.isAnimating, isFalse);
      expect(matrixState.activeRippleOrigin, isNull);
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('Reduce Motion disables tap ripple; OLED completely hides HomeMatrixBackground', (tester) async {
      final controller = createControlCenterTestController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(reduceMotion: true),
            ),
            child: Scaffold(body: EmptyStageHome(controller: controller)),
          ),
        ),
      );

      final matrixState = tester.state<HomeMatrixBackgroundState>(
        find.byType(HomeMatrixBackground),
      );
      await tester.tapAt(const Offset(120, 120));
      await tester.pump();
      expect(matrixState.isAnimating, isFalse);
      expect(tester.binding.transientCallbackCount, 0);

      // Standalone HomeMatrixBackground under OLED also renders nothing.
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(
              const AppearancePreferences(oledPureBlack: true),
            ),
            child: const Scaffold(
              body: HomeMatrixBackground(child: Text('child-only')),
            ),
          ),
        ),
      );
      expect(find.text('child-only'), findsOneWidget);
      expect(find.byKey(const ValueKey('empty-stage-precision-grid')), findsNothing);
    });

    testWidgets('recent card click calls open synchronously at 0ms without legacy cover overlay', (tester) async {
      final controller = _RecordingRecentController();
      addTearDown(controller.dispose);

      final entry = RecentWatchEntry(
        locator: 'C:/videos/Test Show - 01.mkv',
        displayTitle: 'Test Show',
        episodeKey: 'test-show-ep1',
        lastPosition: const Duration(minutes: 2),
        duration: const Duration(minutes: 24),
        lastOpenedAt: DateTime.utc(2026, 6, 1),
      );
      await tester.runAsync(() => controller.historyStore.upsert(entry));

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
            child: Scaffold(
              body: EmptyStageHome(controller: controller),
            ),
          ),
        ),
      );

      final card = find.text('Test Show');
      expect(card, findsOneWidget);
      await tester.ensureVisible(card);
      await tester.pump();
      expect(card.hitTestable(), findsOneWidget);
      await tester.tap(card);
      // 0ms synchronous trigger before any duration pump.
      expect(controller.openedEntries, [entry]);

      await tester.pump();
      expect(find.byKey(const ValueKey('home-cover-transition-overlay')), findsNothing);
      await tester.pump(const Duration(milliseconds: 750));
      expect(tester.binding.transientCallbackCount, 0);
    });

    testWidgets('CinemaCurtainTransition does not leak timers or tickers on early host dispose', (tester) async {
      final opening = ValueNotifier<MediaOpeningState>(const MediaOpeningState());
      final playback = ValueNotifier<PlaybackState>(const PlaybackState());
      addTearDown(opening.dispose);
      addTearDown(playback.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults),
            child: CinemaCurtainTransition(
              mediaVisible: false,
              openingMediaNotifier: opening,
              playbackStateListenable: playback,
              homeBuilder: (_) => const SizedBox.expand(child: Text('home')),
              playbackBuilder: (_) => const SizedBox.expand(child: Text('playback')),
            ),
          ),
        ),
      );

      opening.value = const MediaOpeningState(
        isOpening: true,
        displayTitle: 'Test EP01',
        phaseLabel: '正在打开',
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('cinema-curtain-scrim')), findsOneWidget);

      // Early host teardown mid-dimming (~80ms < 160ms) with active 450ms/1500ms timers.
      await tester.pump(const Duration(milliseconds: 80));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });
  });
}

class _FakeUpdateController extends Fake implements VelaSelfUpdateController {
  @override
  final ValueNotifier<AppRuntimePreferences> runtimePreferences =
      ValueNotifier(AppRuntimePreferences.defaults);

  @override
  Future<void> setDownloadSource(DownloadSourcePreferences value) async {
    runtimePreferences.value = runtimePreferences.value.copyWith(downloadSource: value);
  }

  @override
  final ValueNotifier<UpdateProgressSnapshot> progress =
      ValueNotifier<UpdateProgressSnapshot>(
        const UpdateProgressSnapshot(phase: UpdatePhase.idle),
      );

  @override
  final ValueNotifier<UpdateChannel> channel =
      ValueNotifier<UpdateChannel>(UpdateChannel.stable);

  @override
  final ValueNotifier<InstallerUpdateFailure?> installerFailureListenable =
      ValueNotifier<InstallerUpdateFailure?>(null);

  @override
  InstallerUpdateFailure? get installerFailure => null;

  @override
  VelaReleaseInfo? get release => null;

  @override
  Future<void> load() async {}

  @override
  void dispose() {
    progress.dispose();
    channel.dispose();
    runtimePreferences.dispose();
    installerFailureListenable.dispose();
  }
}

class _RecordingRecentController extends VelaPlayerController {
  _RecordingRecentController()
    : super(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );

  final List<RecentWatchEntry> openedEntries = <RecentWatchEntry>[];

  @override
  Future<void> openRecentEntry(RecentWatchEntry entry) async {
    openedEntries.add(entry);
  }
}
