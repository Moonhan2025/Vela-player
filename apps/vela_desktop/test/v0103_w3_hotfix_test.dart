import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/danmaku/vela_danmaku_pipeline.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/home_matrix_background.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost,
        createControlCenterTestController,
        kTestRuntimeConfig;

class _TestPipSurfaceHost extends ControlCenterFakeSurfaceHost {
  @override
  Future<bool> togglePictureInPicture() async {
    final next = !currentWindowState.isPip;
    emitWindowState(
      currentWindowState.copyWith(
        isPip: next,
        isFullscreen: false,
        isMaximized: false,
      ),
    );
    return next;
  }
}

class _TestPipBackend extends ControlCenterFakePlayerBackend {
  _TestPipBackend() : _host = _TestPipSurfaceHost();

  final _TestPipSurfaceHost _host;

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  Future<void> dispose() async {
    await _host.dispose();
    await super.dispose();
  }
}

class _ToggleResultQualityEngine extends ControlCenterFakeQualityEngine {
  bool nextSucceeded = true;
  int nextElapsedMs = 42;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    if (nextSucceeded) {
      return QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: nextElapsedMs,
      );
    }
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: false,
      elapsedMs: nextElapsedMs,
      errorMessage: 'simulated failure',
    );
  }
}

void main() {
  group('NV-02 / B2: reduceMotion migration & dual-source propagation', () {
    testWidgets(
      'VelaDesktopApp flattens legacy reduceMotion=true when lowMemoryMode=false and tracks runtime switches dynamically',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final dir = Directory.systemTemp.createTempSync('vela_w3_nv02_app_');
        addTearDown(() => dir.deleteSync(recursive: true));

        final settings = AppSettingsStore(
          stateFilePath: p.join(dir.path, 'vela_settings.json'),
          persistToDisk: false,
        );
        final appearance = AppearanceStore(
          file: File(p.join(dir.path, 'vela_appearance.json')),
        );
        final shortcuts = ShortcutCoordinator(directory: dir);
        await tester.runAsync(() async {
          await settings.load();
          await shortcuts.load();
          await appearance.load();
          await appearance.setReduceMotion(true);
        });
        addTearDown(shortcuts.dispose);
        addTearDown(appearance.dispose);
        addTearDown(settings.dispose);

        final controller = createControlCenterTestController(
          settingsStore: settings,
          danmakuPipeline: VelaDanmakuPipeline(runtimeSettings: settings),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          VelaDesktopApp(
            controller: controller,
            appearanceStore: appearance,
            shortcutCoordinator: shortcuts,
          ),
        );
        await tester.pump(const Duration(milliseconds: 900));

        expect(
          controller.runtimePreferencesListenable.value.lowMemoryMode,
          isFalse,
        );
        expect(appearance.preferences.reduceMotion, isTrue);

        final shellCtx = tester.element(find.byType(VelaShellPage));
        final homeCtx = tester.element(find.byType(EmptyStageHome));
        expect(VelaAppearanceScope.of(shellCtx).reduceMotion, isFalse);
        expect(VelaAppearanceScope.of(homeCtx).reduceMotion, isFalse);

        // Home ripple must run (migrated full motion) when tapping the matrix background.
        final matrixState = tester.state<HomeMatrixBackgroundState>(
          find.byType(HomeMatrixBackground),
        );
        await tester.tapAt(const Offset(120, 260));
        await tester.pump();
        expect(matrixState.isAnimating, isTrue);

        // Enabling lowMemoryMode dynamically enables reduceMotion across the root tree.
        await tester.runAsync(() => controller.setLowMemoryMode(true));
        await tester.pump();
        expect(
          controller.runtimePreferencesListenable.value.lowMemoryMode,
          isTrue,
        );
        expect(VelaAppearanceScope.of(shellCtx).reduceMotion, isTrue);
        expect(VelaAppearanceScope.of(homeCtx).reduceMotion, isTrue);
        expect(matrixState.isAnimating, isFalse);

        // Disabling the nested reduceMotion sub-toggle restores full motion immediately.
        await tester.runAsync(() => controller.setLowMemoryReduceMotion(false));
        await tester.pump();
        expect(
          controller.runtimePreferencesListenable.value.lowMemoryMode,
          isTrue,
        );
        expect(VelaAppearanceScope.of(shellCtx).reduceMotion, isFalse);
        expect(VelaAppearanceScope.of(homeCtx).reduceMotion, isFalse);

        await tester.tapAt(const Offset(120, 260));
        await tester.pump();
        expect(matrixState.isAnimating, isTrue);
      },
    );

    testWidgets(
      'standalone EmptyStageHome & ControlCenterOverlay without ancestor scope follow runtimePreferences instead of legacy reduceMotion',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1000, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final dir = Directory.systemTemp.createTempSync('vela_w3_nv02_solo_');
        addTearDown(() => dir.deleteSync(recursive: true));

        final settings = AppSettingsStore(persistToDisk: false);
        final appearance = AppearanceStore(
          file: File(p.join(dir.path, 'vela_appearance.json')),
        );
        await tester.runAsync(() async {
          await settings.load();
          await appearance.load();
          await appearance.setReduceMotion(true);
        });
        addTearDown(appearance.dispose);
        addTearDown(settings.dispose);

        final controller = createControlCenterTestController(
          settingsStore: settings,
          danmakuPipeline: VelaDanmakuPipeline(runtimeSettings: settings),
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EmptyStageHome(
                controller: controller,
                appearancePreferences: const AppearancePreferences(
                  reduceMotion: true,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final maskCtx = tester.element(
          find.byKey(const ValueKey<String>('empty-stage-mask')),
        );
        expect(VelaAppearanceScope.of(maskCtx).reduceMotion, isFalse);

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

        final paneCtx = tester.element(
          find.byKey(const ValueKey<String>('control-center-playback-pane')),
        );
        expect(VelaAppearanceScope.of(paneCtx).reduceMotion, isFalse);
      },
    );
  });

  group(
    'NV-03: EnhancementCoordinator.switchEngineSlot updates lastSwitchMs',
    () {
      test('records elapsedMs on successful switchEngineSlot and preserves prior value on failure', () async {
        final engine = _ToggleResultQualityEngine()
          ..nextSucceeded = true
          ..nextElapsedMs = 37;
        final controller = createControlCenterTestController(
          qualityEngine: engine,
        );
        addTearDown(controller.dispose);

        expect(controller.enhancementCoordinator.lastSwitchMs, isNull);

        final ok = await controller.enhancementCoordinator.switchEngineSlot(1);
        expect(ok?.succeeded, isTrue);
        expect(controller.enhancementCoordinator.lastSwitchMs, 37);

        engine
          ..nextSucceeded = false
          ..nextElapsedMs = 999;
        final failed = await controller.enhancementCoordinator.switchEngineSlot(
          0,
        );
        expect(failed?.succeeded, isFalse);
        expect(controller.enhancementCoordinator.lastSwitchMs, 37);
      });
    },
  );

  group('NV-01: Danmaku & PiP resize transition regression', () {
    testWidgets(
      'DanmakuCanvasOverlay prioritizes visible active danmaku and dense catch-up when shrinking to PiP size',
      (tester) async {
        final pipeline = VelaDanmakuPipeline();
        addTearDown(pipeline.dispose);
        await pipeline.updateFilter(
          pipeline.filterConfig.copyWith(
            displayArea: 1.0,
            dedupStrength: DanmakuDedupStrength.off,
            burstClusterEnabled: false,
            maxVisibleLanes: 24,
          ),
        );

        // 50 concurrent comments at 1s (> 48 single-frame maxCandidates from
        // minWindow; 17 occupy lanes and scroll out of the spawn zone by 11s) +
        // 12 live scrollRtl comments at 11s + upcoming comments 50ms ahead to
        // test both dense catch-up and active-vs-prewarm quota priority.
        final comments = <DanmakuComment>[
          for (var i = 0; i < 50; i++)
            DanmakuComment(
              id: 'burst-1s-$i',
              sourceId: 'remote',
              timestamp: const Duration(milliseconds: 1000),
              text: '早期_${i % 2}',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xFFFFFFFF,
            ),
          for (var i = 50; i < 62; i++)
            DanmakuComment(
              id: 'live-$i',
              sourceId: 'remote',
              timestamp: Duration(milliseconds: 11000 + (i - 50) * 50),
              text: '密集弹幕_$i',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xFFFFFFFF,
            ),
          for (var i = 0; i < 8; i++)
            DanmakuComment(
              id: 'future-$i',
              sourceId: 'remote',
              timestamp: Duration(milliseconds: 12050 + i * 10),
              text: '即将出现_$i',
              mode: DanmakuMode.scrollRtl,
              colorArgb: 0xFFFFFFFF,
            ),
        ];
        await pipeline.applyRemoteComments(
          episodeKey: 'nv01-ep',
          comments: comments,
          label: 'remote',
          serverUrl: '',
          serverLabel: '',
          sourceId: 'remote',
        );

        final tick = ValueNotifier<int>(0);
        addTearDown(tick.dispose);
        var currentPos = const Duration(milliseconds: 12000);

        Widget buildAt(Size size) => Directionality(
          textDirection: TextDirection.ltr,
          child: MediaQuery(
            data: const MediaQueryData(devicePixelRatio: 2.0),
            child: Center(
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: DanmakuCanvasOverlay(
                  repaintListenable: tick,
                  pipeline: pipeline,
                  positionProvider: () => currentPos,
                  visible: true,
                  opacity: 1.0,
                  displayAreaFraction: 1.0,
                  maxVisibleLanes: 24,
                  maxScreenDanmaku: 40,
                  scaleWithScreen: true,
                ),
              ),
            ),
          ),
        );

        await tester.pumpWidget(buildAt(const Size(970, 658)));
        await tester.pump();
        final debug = tester.state(
          find.byType(DanmakuCanvasOverlay),
        ) as DanmakuCanvasOverlayDebugHandle;
        expect(debug.spriteCacheLength, greaterThan(0));

        // Shrink from standard window (970x658) directly to PiP (640x360).
        currentPos = const Duration(milliseconds: 12016);
        await tester.pumpWidget(buildAt(const Size(640, 360)));
        await tester.pump();

        // Frame 1 at PiP size must spend quota on active visible sprites, not
        // starve them with future 150ms-ahead prewarm sprites.
        expect(debug.rasterizedLastFrame, 10);
        final pipKeys = debug.spriteCacheKeys
            .where((k) => k.endsWith('|${40 * 360 / 1080}'))
            .toList();
        expect(pipKeys.length, 10);
        expect(pipKeys.where((k) => k.startsWith('即将出现_')), isEmpty);
        // Dense catch-up places recent comments (past the first 48) on Frame 1.
        expect(
          pipKeys.any((k) {
            final match = RegExp(r'^密集弹幕_(\d+)\|').firstMatch(k);
            return match != null && int.parse(match.group(1)!) >= 48;
          }),
          isTrue,
        );
      },
    );

    testWidgets(
      'Standard window -> PiP in VelaDesktopApp updates PiP chrome and preserves danmaku overlay immediately',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(970, 658));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final dir = Directory.systemTemp.createTempSync('vela_w3_nv01_pip_');
        addTearDown(() => dir.deleteSync(recursive: true));

        final settings = AppSettingsStore(persistToDisk: false);
        final appearance = AppearanceStore(
          file: File(p.join(dir.path, 'vela_appearance.json')),
        );
        final shortcuts = ShortcutCoordinator(directory: dir);
        final pipeline = VelaDanmakuPipeline();
        await tester.runAsync(() async {
          await settings.load();
          await shortcuts.load();
          await appearance.load();
        });
        addTearDown(pipeline.dispose);
        addTearDown(shortcuts.dispose);
        addTearDown(appearance.dispose);
        addTearDown(settings.dispose);

        final backend = _TestPipBackend();
        final controller = VelaPlayerController(
          runtimeConfig: kTestRuntimeConfig,
          playerBackend: backend,
          qualityEngine: ControlCenterFakeQualityEngine(),
          danmakuPipeline: pipeline,
          mediaProvider: ControlCenterFakeMediaProvider(),
          identityResolver: ControlCenterFakeMediaProvider(),
          historyStore: LocalWatchHistoryStore(persistToDisk: false),
          settingsStore: settings,
        );
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          VelaDesktopApp(
            controller: controller,
            appearanceStore: appearance,
            shortcutCoordinator: shortcuts,
          ),
        );
        await tester.pump(const Duration(milliseconds: 900));

        await tester.runAsync(
          () => controller.openMediaItem(
            const MediaItem(
              id: 'pip-item',
              providerId: 'fake',
              kind: MediaSourceKind.localFile,
              displayTitle: 'PiP Test.mkv',
              locator: 'C:/videos/PiP Test.mkv',
            ),
            showToast: false,
          ),
        );
        // Attach the current episode after open has retired the previous pool.
        await tester.runAsync(() async {
          await pipeline.applyRemoteComments(
            episodeKey: 'pip-ep',
            comments: const [
              DanmakuComment(
                id: 'pip-c1',
                sourceId: 'remote',
                timestamp: Duration.zero,
                text: '画中画弹幕可见',
                mode: DanmakuMode.topFixed,
                colorArgb: 0xFFFFFFFF,
              ),
            ],
            label: 'remote',
            serverUrl: '',
            serverLabel: '',
            sourceId: 'remote',
          );
        });
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.byTooltip('画中画'), findsNothing);
        expect(find.bySemanticsLabel('画中画'), findsOneWidget);
        final beforePip = tester.state(
          find.byType(DanmakuCanvasOverlay),
        ) as DanmakuCanvasOverlayDebugHandle;
        expect(
          beforePip.spriteCacheKeys.any((k) => k.startsWith('画中画弹幕可见|')),
          isTrue,
        );
        expect(find.byTooltip('弹幕设置'), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('画中画'));
        await tester.binding.setSurfaceSize(const Size(640, 360));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(controller.windowState.isPip, isTrue);
        expect(find.byTooltip('退出画中画'), findsNothing);
        expect(find.bySemanticsLabel('退出画中画'), findsOneWidget);
        expect(find.byTooltip('弹幕设置'), findsNothing);

        final debug = tester.state(
          find.byType(DanmakuCanvasOverlay),
        ) as DanmakuCanvasOverlayDebugHandle;
        expect(
          debug.spriteCacheKeys.any((k) => k.startsWith('画中画弹幕可见|')),
          isTrue,
        );
      },
    );
  });
}
