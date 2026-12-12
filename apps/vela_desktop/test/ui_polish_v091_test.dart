import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/slot_labels.dart';
import 'package:vela_desktop/src/ui/vela_brand_mark.dart';
import 'package:vela_desktop/src/ui/vela_startup_splash.dart';

const VelaRuntimeConfig _kTestRuntimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

void main() {
  group('Global typography unification', () {
    test('velaDesktopTheme sets Microsoft YaHei UI and CJK fallback chain', () {
      final theme = velaDesktopTheme();
      expect(theme.textTheme.bodyMedium?.fontFamily, 'Microsoft YaHei UI');
      expect(
        theme.textTheme.bodyMedium?.fontFamilyFallback,
        containsAllInOrder(const <String>[
          'Microsoft YaHei UI',
          'Microsoft YaHei',
          'Noto Sans CJK SC',
          'sans-serif',
        ]),
      );
    });
  });

  group('VelaBrandMark', () {
    testWidgets('renders cleanly across multiple sizes and ambient glow modes', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Wrap(
              spacing: 12,
              children: <Widget>[
                VelaBrandMark(size: 24),
                VelaBrandMark(size: 30, borderRadius: 9),
                VelaBrandMark(size: 44, showAmbientGlow: true),
                VelaBrandMark(size: 72, showAmbientGlow: true),
                VelaBrandMark(size: 96),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(VelaBrandMark), findsNWidgets(5));
      expect(tester.takeException(), isNull);
    });
  });

  group('VelaStartupSplash', () {
    testWidgets('animates on opaque #0D0D0D backdrop and fires onFinished once', (
      WidgetTester tester,
    ) async {
      var finishedCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VelaStartupSplash(
              onFinished: () => finishedCount++,
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('vela-startup-splash')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<ColoredBox>(
              find.byKey(const ValueKey<String>('vela-startup-splash')),
            )
            .color,
        const Color(0xFF0D0D0D),
      );
      expect(find.byType(VelaBrandMark), findsOneWidget);
      expect(find.text('Vela'), findsOneWidget);
      expect(finishedCount, 0);

      // The splash starts after a single post-frame callback and completes in
      // 900 ms without any fixed settle timer.
      await tester.pump();
      expect(finishedCount, 0);

      await tester.pump(const Duration(milliseconds: 200));
      expect(finishedCount, 0);

      await tester.pump(const Duration(milliseconds: 699));
      expect(finishedCount, 0);
      await tester.pump(const Duration(milliseconds: 1));
      expect(finishedCount, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(finishedCount, 1);

      // Disposing after completion leaves zero lingering tickers.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('skip: true renders empty and invokes onFinished once immediately', (
      WidgetTester tester,
    ) async {
      var finishedCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VelaStartupSplash(
              skip: true,
              onFinished: () => finishedCount++,
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('vela-startup-splash')),
        findsNothing,
      );
      await tester.pump();
      expect(finishedCount, 1);
      expect(tester.takeException(), isNull);
    });
  });

  group('Plain-language slot labels', () {
    test('qualitySlotPrimaryLabel and slotTierSuffix return plain Chinese labels', () {
      const s0 = QualitySlotSpec(
        slotIndex: 0,
        name: '直通（关闭超分/补帧）',
        tier: QualityTier.passthrough,
        backend: QualityBackendKind.passthrough,
      );
      const s1 = QualitySlotSpec(
        slotIndex: 1,
        name: 'S1 超分+RIFE',
        tier: QualityTier.flagship,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
        usesRife: true,
      );
      const s2 = QualitySlotSpec(
        slotIndex: 2,
        name: 'S3 · Vela S2 · AnimeJaNai V3.1 Balanced',
        tier: QualityTier.upscaleOnly,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
      );
      const s3 = QualitySlotSpec(
        slotIndex: 3,
        name: 'S3 · video-sync=display-resample · tscale=oversample · RIFE 4.26',
        tier: QualityTier.interpolationOnly,
        backend: QualityBackendKind.tensorRt,
        usesRife: true,
      );

      expect(qualitySlotPrimaryLabel(s0), '原画');
      expect(qualitySlotPrimaryLabel(s1), '双擎');
      expect(qualitySlotPrimaryLabel(s2), '超分');
      expect(qualitySlotPrimaryLabel(s3), '补帧');

      expect(slotTierSuffix(s0), '原画');
      expect(slotTierSuffix(s1), '双擎');
      expect(slotTierSuffix(s2), '超分');
      expect(slotTierSuffix(s3), '补帧');

      expect(qualitySlotModelSubtitle(s0), isNull);
      expect(qualitySlotModelSubtitle(s2), 'AnimeJaNai V3.1 Balanced');
      expect(qualitySlotModelSubtitle(s3), 'RIFE 4.26');
    });

    test('qualitySlotModelSubtitle returns null when name has only jargon or duplicate label', () {
      const jargonOnly = QualitySlotSpec(
        slotIndex: 2,
        name: 'S2 · display-resample · video-sync=display-resample · tscale=oversample',
        tier: QualityTier.upscaleOnly,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
      );
      const duplicateLabel = QualitySlotSpec(
        slotIndex: 1,
        name: '超分',
        tier: QualityTier.upscaleOnly,
        backend: QualityBackendKind.tensorRt,
        usesUpscale: true,
      );

      expect(qualitySlotModelSubtitle(jargonOnly), isNull);
      expect(qualitySlotModelSubtitle(duplicateLabel), isNull);
    });

    testWidgets('EmptyStageHome renders VelaBrandMark and recent progress', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final history = LocalWatchHistoryStore(persistToDisk: false);
      final controller = _createTestController(historyStore: history);
      addTearDown(controller.dispose);
      await tester.runAsync(() => controller.initialize());
      await history.upsert(
        RecentWatchEntry(
          locator: 'C:/anime/ep01.mkv',
          displayTitle: 'Test Anime EP01',
          episodeKey: 'fake-ep1',
          lastPosition: const Duration(minutes: 4, seconds: 12),
          duration: const Duration(minutes: 24),
          lastOpenedAt: DateTime(2026, 1, 1),
          lastSlot: 0,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(body: EmptyStageHome(controller: controller)),
        ),
      );
      await tester.pump();

      expect(find.byType(VelaBrandMark), findsOneWidget);
      expect(find.text('Test Anime'), findsOneWidget);
      expect(find.text('第 1 集 · 04:12 / 24:00'), findsOneWidget);
      expect(find.text('预设画质'), findsNothing);
      expect(find.textContaining('槽位 0'), findsNothing);
      expect(find.textContaining('display-resample'), findsNothing);
      expect(find.textContaining('tscale=oversample'), findsNothing);
    });
  });

  group('PlaybackSettingsPane plain quality labels', () {
    testWidgets(
      'shows 原画 / 超分 / 补帧 / 双擎 without tier enums or S-numbers',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final tempDir = Directory.systemTemp.createTempSync('vela_ui_polish_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final confFile = File('${tempDir.path}/animejanai.conf')
          ..writeAsStringSync('[global]\n');

        final engine = _SwitchableQualityEngine();
        final controller = _createTestController(
          qualityEngine: engine,
          runtimeConfig: VelaRuntimeConfig(
            ajiRuntimeRoot: tempDir.path,
            animejanaiConfPath: confFile.path,
            defaultHwdec: 'nvdec',
            defaultMediaDir: '',
            danmuApiEndpoint: '',
            danmuApiLauncherPath: '',
          ),
        );
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: Scaffold(body: PlaybackSettingsPane(controller: controller)),
          ),
        );
        await tester.pump();

        // S0 passthrough: plain label + plain passthrough description.
        expect(find.text('原画'), findsOneWidget);
        expect(find.text('原画直通'), findsOneWidget);
        expect(find.textContaining('passthrough'), findsNothing);
        expect(find.textContaining('S0 ·'), findsNothing);

        Future<void> expectSlot(
          int slot,
          String primary,
          String model,
        ) async {
          await tester.runAsync(() => controller.switchQualitySlot(slot));
          await tester.pump();

          expect(find.text(primary), findsOneWidget);
          expect(find.text(model), findsOneWidget);
          for (final forbidden in <String>[
            'passthrough',
            'flagship',
            'energySaving',
            'upscaleOnly',
            'interpolationOnly',
            'S3 · Vela',
          ]) {
            expect(
              find.textContaining(forbidden),
              findsNothing,
              reason: 'user-facing pane must never render "$forbidden"',
            );
          }
          expect(tester.takeException(), isNull);
        }

        await expectSlot(1, '超分', 'Video2X 超分');
        await expectSlot(2, '补帧', 'RIFE 4.26 补帧');
        await expectSlot(3, '双擎', '超分+RIFE');
      },
    );
  });

  group('CustomTitleBar', () {
    testWidgets('empty strip stays draggable and playing media shows its title', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final surfaceHost = _RecordingSurfaceHost();
      final controller = _createTestController(surfaceHost: surfaceHost);
      addTearDown(controller.dispose);
      final checker = _NoOpReleaseUpdateChecker();
      addTearDown(checker.close);

      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: CustomTitleBar(
              controller: controller,
              updateChecker: checker,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsNothing);
      expect(find.byIcon(Icons.picture_in_picture_alt_rounded), findsNothing);
      expect(find.byKey(const ValueKey<String>('titlebar-screenshot-action')), findsNothing);
      expect(find.text('Vela'), findsNothing);
      expect(find.byIcon(Icons.remove), findsOneWidget);
      expect(find.byIcon(Icons.crop_square), findsOneWidget);
      expect(find.byIcon(Icons.close), findsOneWidget);
      await tester.dragFrom(const Offset(25, 24), const Offset(70, 0));
      await tester.pump(const Duration(milliseconds: 50));
      expect(surfaceHost.dragCalls, 1);

      await controller.openMediaItem(
        const MediaItem(
          id: 'tb-ep1',
          providerId: 'fake',
          kind: MediaSourceKind.localFile,
          displayTitle: 'TitleBar Test.mkv',
          locator: 'C:/videos/TitleBar Test.mkv',
        ),
        showToast: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: CustomTitleBar(
              controller: controller,
              updateChecker: checker,
            ),
          ),
        ),
      );
      await tester.pump();

      final backIconFinder = find.byIcon(Icons.arrow_back_ios_new_rounded);
      final pipIconFinder = find.byIcon(Icons.picture_in_picture_alt_rounded);
      expect(backIconFinder, findsOneWidget);
      expect(pipIconFinder, findsOneWidget);
      expect(find.byKey(const ValueKey<String>('titlebar-screenshot-action')), findsOneWidget);
      expect(find.text('TitleBar Test.mkv'), findsOneWidget);

      final backActionRect = tester.getRect(
        find.ancestor(
          of: backIconFinder,
          matching: find.byType(AnimatedContainer),
        ),
      );
      final closeActionRect = tester.getRect(
        find.ancestor(
          of: find.byIcon(Icons.close),
          matching: find.byType(AnimatedContainer),
        ),
      );
      expect(backActionRect.left, 0.0);
      expect(backActionRect.width, 46.0);
      expect(closeActionRect.right, 1280.0);
      expect(closeActionRect.width, 46.0);
    });
  });

  group('ControlCenterOverlay drag, double-tap & branding', () {
    testWidgets('top header and top scrim strip trigger beginWindowDrag & toggleMaximizeWindow', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final surfaceHost = _RecordingSurfaceHost();
      final controller = _createTestController(surfaceHost: surfaceHost);
      addTearDown(controller.dispose);
      final status = ValueNotifier<EnhancementStatus>(
        const EnhancementStatus(
          enabled: false,
          requestedPreset: EnhancementPreset.s0Passthrough,
          effectivePreset: EnhancementPreset.s0Passthrough,
          activation: EnhancementActivation.disabled,
          gpuTier: EnhancementGpuTier.officialSm89,
          runtimeSource: EnhancementRuntimeSource.none,
          gpuLabel: 'RTX 4070',
          runtimeRootDisplay: '',
          resolvedSlot: 0,
          preflight: EnhancementPreflightResult(
            gpuTier: EnhancementGpuTier.officialSm89,
            items: <EnhancementMissingItem>[],
          ),
        ),
      );
      addTearDown(status.dispose);
      var closed = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              initialSection: ControlCenterSection.about,
              onClose: () => closed++,
              onImportRuntime: () async {},
              onRemoveRuntime: () async {},
              onSetEnhancementEnabled: (_) async {},
              onSelectEnhancementPreset: (_) async {},
              onRefreshPreflight: () async {},
            ),
          ),
        ),
      );
      await tester.pump();

      final navHeader = find.byKey(
        const ValueKey<String>('control-center-nav-header-drag'),
      );
      expect(find.descendant(of: navHeader, matching: find.text('控制中心')),
          findsOneWidget);
      expect(find.descendant(of: navHeader, matching: find.byType(VelaBrandMark)),
          findsNothing);
      expect(find.byType(VelaBrandMark), findsOneWidget);

      // Top header blank area drag + double-tap.
      final headerFinder = find.byKey(
        const ValueKey<String>('control-center-header-drag'),
      );
      await tester.drag(headerFinder, const Offset(40, 20));
      await tester.pump(const Duration(milliseconds: 350));
      expect(surfaceHost.dragCalls, 1);

      final headerCenter = tester.getCenter(headerFinder);
      await tester.tapAt(headerCenter);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(headerCenter);
      await tester.pump(const Duration(milliseconds: 350));
      expect(surfaceHost.maximizeCalls, 1);
      expect(closed, 0);

      // Top outer scrim strip (y < 48, outside centered panel) drag + double-tap.
      const topScrimPoint = Offset(20, 20);
      await tester.dragFrom(topScrimPoint, const Offset(30, 10));
      await tester.pump(const Duration(milliseconds: 350));
      expect(surfaceHost.dragCalls, 2);

      await tester.tapAt(topScrimPoint);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(topScrimPoint);
      await tester.pump(const Duration(milliseconds: 350));
      expect(surfaceHost.maximizeCalls, 2);
      expect(closed, 0);

      // Scrim below the top strip still closes the control center.
      await tester.tapAt(const Offset(20, 360));
      await tester.pump();
      expect(closed, 1);
    });
  });

  group('EpisodeQueueDrawer floating panel', () {
    testWidgets('renders as floating inset panel below titlebar (top: 52)', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = _createTestController();
      addTearDown(controller.dispose);
      var closed = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                Positioned.fill(
                  child: EpisodeQueueDrawer(
                    controller: controller,
                    onClose: () => closed++,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));

      final drawerFinder = find.byKey(
        const ValueKey<String>('episode-queue-drawer'),
      );
      final scrimFinder = find.byKey(
        const ValueKey<String>('episode-queue-scrim'),
      );
      expect(drawerFinder, findsOneWidget);
      expect(scrimFinder, findsOneWidget);

      final rect = tester.getRect(drawerFinder);
      expect(rect.top, 52.0);
      expect(rect.right, 1280.0 - 10.0);
      expect(rect.bottom, 720.0 - 12.0);

      await tester.tapAt(const Offset(20, 300));
      await tester.pump();
      expect(closed, 1);
    });
  });
}

VelaPlayerController _createTestController({
  _RecordingSurfaceHost? surfaceHost,
  LocalWatchHistoryStore? historyStore,
  QualityProfileEngine? qualityEngine,
  VelaRuntimeConfig? runtimeConfig,
}) {
  final host = surfaceHost ?? _RecordingSurfaceHost();
  final media = _EmptyFakeMediaProvider();
  return VelaPlayerController(
    runtimeConfig: runtimeConfig ?? _kTestRuntimeConfig,
    playerBackend: _FakePlayerBackend(host),
    qualityEngine: qualityEngine ?? _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: historyStore ?? LocalWatchHistoryStore(persistToDisk: false),
  );
}

class _NoOpReleaseUpdateChecker extends ReleaseUpdateChecker {
  @override
  Future<VelaReleaseInfo?> checkForUpdate() async => null;
}

class _RecordingSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();
  int dragCalls = 0;
  int maximizeCalls = 0;

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 1001;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async => false;

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {
    dragCalls++;
  }

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async {
    maximizeCalls++;
    return false;
  }

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend(this.surfaceHost);

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {}

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> togglePlayPause() async {}

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => '';

  @override
  Future<void> sendEngineCommand(List<String> args) async {}

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通（关闭超分/补帧）',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'S1 · AnimeJaNai + RIFE',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
  ];

  @override
  int get activeSlot => 0;

  @override
  bool get isFilterAttached => false;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async =>
      QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: 1,
      );

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) async =>
      QualitySwitchResult(
        targetSlot: slotIndex,
        succeeded: true,
        elapsedMs: 1,
        rebuiltFilterChain: true,
      );

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async =>
      null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _SwitchableQualityEngine extends _FakeQualityEngine {
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通（关闭超分/补帧）',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'S1 · Video2X 超分',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
    QualitySlotSpec(
      slotIndex: 2,
      name: 'S2 · RIFE 4.26 补帧',
      tier: QualityTier.interpolationOnly,
      backend: QualityBackendKind.tensorRt,
      usesRife: true,
    ),
    QualitySlotSpec(
      slotIndex: 3,
      name: 'S3 · Vela S2 · 超分+RIFE',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
  ];

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  int get activeSlot => _slot;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 8,
    );
  }
}

class _FakeDanmakuPipeline implements DanmakuPipeline {
  final _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream =>
      _sourcesController.stream;

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  }) async {
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: const <DanmakuSourceInfo>[],
      totalMergedCount: 0,
      densityBuckets: const <DanmakuDensityBucket>[],
    );
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) =>
      const <DanmakuComment>[];

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> updateFilter(DanmakuFilterConfig config) async {}

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    return DanmakuSendResult(
      comment: DanmakuComment(
        id: 'self',
        sourceId: 'user_local',
        timestamp: request.timestamp,
        text: request.text,
        mode: request.mode,
        colorArgb: request.colorArgb,
        isSelf: true,
      ),
      persistedLocally: true,
      syncedUpstream: false,
    );
  }

  @override
  Future<void> clear() async {}

  @override
  Future<void> dispose() async {
    await _sourcesController.close();
  }
}

class _EmptyFakeMediaProvider
    implements MediaSourceProvider, MediaIdentityResolver {
  @override
  String get providerId => 'fake';

  @override
  String get displayName => 'Fake';

  @override
  MediaSourceKind get kind => MediaSourceKind.localFile;

  @override
  bool get supportsSearch => false;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async =>
      const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
