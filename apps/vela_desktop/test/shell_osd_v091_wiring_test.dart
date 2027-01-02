import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;
import 'dart:ui' as ui show Image;

// ignore: deprecated_member_use
import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/config/vela_runtime_config.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/playback/win32_ime_guard.dart';
import 'package:vela_desktop/src/startup/startup_timing.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_brand_mark.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';
import 'package:vela_desktop/src/ui/vela_shell_page.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

const _runtimeConfig = VelaRuntimeConfig(
  ajiRuntimeRoot: '',
  animejanaiConfPath: '',
  defaultHwdec: 'nvdec',
  defaultMediaDir: '',
  danmuApiEndpoint: '',
  danmuApiLauncherPath: '',
);

const _item = MediaItem(
  id: 'v091-ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'V091 Test EP01.mkv',
  locator: 'C:/videos/V091 Test EP01.mkv',
);

const _item2 = MediaItem(
  id: 'v091-ep2',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'V091 Test EP02.mkv',
  locator: 'C:/videos/V091 Test EP02.mkv',
);

void main() {
  testWidgets('open lifecycle slow EOF then failed replacement returns home', (
    tester,
  ) async {
    final ctrl = await _mountThumbnailShell(
      tester,
      _FakeThumbnailPreviewService(),
    );
    final backend = ctrl.playerBackend as _FakePlayerBackend;
    const slow = MediaItem(
      id: 'slow',
      providerId: 'fake',
      kind: MediaSourceKind.officialStream,
      displayTitle: 'slow.mkv',
      locator: 'https://example.invalid/slow.mkv',
    );
    const fail = MediaItem(
      id: 'fail',
      providerId: 'fake',
      kind: MediaSourceKind.officialStream,
      displayTitle: 'fail.mkv',
      locator: 'https://example.invalid/fail.mkv?token=private',
    );
    await ctrl.openMediaItem(slow, showToast: false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    backend.emitStatus(PlaybackStatus.completed);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(ctrl.playbackEndState, isNotNull);
    expect(find.text('本集播放结束'), findsOneWidget);
    final history = ctrl.recentWatch.single;
    expect(history.locator, slow.locator);
    backend.gate = Completer<void>();
    final opening = ctrl.openMediaItem(fail);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(ctrl.playbackEndState, isNull);
    backend.gate!.completeError(StateError(fail.locator));
    await opening;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(ctrl.mediaVisible, isFalse);
    expect(ctrl.openingMediaNotifier.value.isOpening, isFalse);
    expect(find.text('本集播放结束'), findsNothing);
    expect(find.text('打开媒体失败'), findsOneWidget);
    expect(ctrl.activeToast?.subtitle, 'fail.mkv');
    expect(find.text('fail.mkv'), findsOneWidget);
    expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
    final saved = ctrl.recentWatch.single;
    expect(saved.locator, history.locator);
    expect(saved.lastPosition, history.lastPosition);
    expect(saved.duration, history.duration);
    backend.gate = null;
    await ctrl.openMediaItem(slow, showToast: false);
    await tester.pump();
    expect(ctrl.mediaVisible, isTrue);
    expect(ctrl.playbackEndState, isNull);
    await tester.pumpWidget(const SizedBox());
  });
  for (final action in ['replace', 'home', 'dispose']) {
    testWidgets('open lifecycle late error after $action', (tester) async {
      final backend = _FakePlayerBackend();
      final ctrl = _buildController(backend: backend);
      await ctrl.initialize();
      final gate = backend.gate = Completer<void>();
      final first = ctrl.openMediaItem(_item, showToast: false);
      await tester.pump();
      expect(backend.openCalls, 1);
      backend.gate = null;
      final next = switch (action) {
        'replace' => ctrl.openMediaItem(_item2, showToast: false),
        'home' => ctrl.closeCurrentMedia(),
        _ => Future<void>.value(),
      };
      if (action == 'dispose') ctrl.dispose();
      gate.completeError(StateError('obsolete'));
      await first;
      await next;
      await tester.pump();
      if (action != 'dispose') {
        backend._stateController.add(
          const PlaybackState(status: PlaybackStatus.error, currentUri: 'old'),
        );
        backend._stateController.add(
          const PlaybackState(
            status: PlaybackStatus.completed,
            currentUri: 'old',
          ),
        );
        await tester.pump();
        expect(ctrl.activeToast?.title, isNot('打开媒体失败'));
        expect(ctrl.playbackEndState, isNull);
        expect(ctrl.mediaVisible, action == 'replace');
        if (action == 'replace') {
          expect(ctrl.playbackState.currentUri, _item2.locator);
        }
        ctrl.dispose();
      }
      expect(tester.takeException(), isNull);
    });
  }

  test('open lifecycle missing recent file retains existing message', () async {
    final backend = _FakePlayerBackend();
    final ctrl = _buildController(backend: backend);
    addTearDown(ctrl.dispose);
    await ctrl.initialize();
    final folder = await Directory.systemTemp.createTemp('vela-missing');
    addTearDown(folder.delete);
    await ctrl.openRecentEntry(RecentWatchEntry(
      locator: p.join(folder.path, 'gone.mkv'),
      displayTitle: 'gone.mkv',
      episodeKey: 'missing',
      lastPosition: Duration.zero,
      duration: Duration.zero,
      lastOpenedAt: DateTime.now(),
    ));
    expect(ctrl.activeToast?.title, '文件不存在或已移动');
    expect(backend.openCalls, 0);
  });

  group('Win32ImeGuard & focus-driven IME dual guard', () {
    test('Win32ImeGuard setImeEnabled/dispose are fail-open', () {
      final guard = Win32ImeGuard();
      guard.setImeEnabled(false);
      guard.setImeEnabled(true);
      guard.dispose();
      // Idempotent second dispose is safe.
      guard.dispose();
    });

    testWidgets(
      'cold launch detaches IME; entering/leaving any TextField syncs IME; lifecycle resume re-syncs',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final imeGuard = _RecordingImeGuard();
        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: imeGuard,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Cold launch with no focused EditableText detaches IME right away.
        expect(imeGuard.calls, isNotEmpty);
        expect(imeGuard.calls.last, isFalse);

        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // Focus danmaku capsule -> IME enabled.
        await tester.tap(find.byType(TextField).first);
        await tester.pump();
        expect(imeGuard.calls.last, isTrue);

        // Tap stage while text input is focused -> _dismissTextInput() blurs,
        // detaches IME, and does NOT toggle play/pause (wait past double-tap
        // disambiguation window for onTap to fire).
        await tester.tapAt(const Offset(640, 200));
        await tester.pump(const Duration(milliseconds: 350));
        expect(imeGuard.calls.last, isFalse);
        expect(backend.playPauseToggles, 0);

        // Open danmaku settings popover and focus blocked-keywords TextField.
        await tester.tap(find.byIcon(Icons.tune_rounded));
        await tester.pump(const Duration(milliseconds: 220));
        final blockedField = find.byWidgetPredicate(
          (w) =>
              w is TextField &&
              (w.decoration?.hintText?.contains('屏蔽词') ?? false),
        );
        expect(blockedField, findsOneWidget);
        await tester.ensureVisible(blockedField);
        await tester.tap(blockedField);
        await tester.pump();
        expect(imeGuard.calls.last, isTrue);

        // Esc dismisses focused text input and detaches IME.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(imeGuard.calls.last, isFalse);

        // Lifecycle resume re-syncs IME state.
        final callsBeforeResume = imeGuard.calls.length;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(imeGuard.calls.length, greaterThan(callsBeforeResume));
        expect(imeGuard.calls.last, isFalse);
      },
    );

    testWidgets(
      'physical-key fallback triggers hotkeys on VK_PROCESSKEY when idle, and text focus shields all bare hotkeys',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final engine = _FakeQualityEngine();
        final controller = _buildController(backend: backend, engine: engine);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: _RecordingImeGuard(),
            ),
          ),
        );
        await tester.pump();
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // Simulate an IME-intercepted key where logicalKey is non-matching
        // while physicalKey still carries the real scan code.
        Future<void> sendProcessKey(PhysicalKeyboardKey physical) async {
          await tester.sendKeyDownEvent(
            LogicalKeyboardKey.f12,
            physicalKey: physical,
          );
          await tester.sendKeyUpEvent(
            LogicalKeyboardKey.f12,
            physicalKey: physical,
          );
          await tester.pump();
        }

        await sendProcessKey(PhysicalKeyboardKey.keyI);
        expect(
          tester
              .widget<MediaStatsOverlay>(find.byType(MediaStatsOverlay))
              .mode,
          MediaStatsOverlayMode.temporary,
        );

        await sendProcessKey(PhysicalKeyboardKey.space);
        expect(backend.playPauseToggles, 1);

        await sendProcessKey(PhysicalKeyboardKey.keyK);
        expect(backend.playPauseToggles, 1);
        await sendProcessKey(PhysicalKeyboardKey.space);
        expect(backend.playPauseToggles, 2);

        await sendProcessKey(PhysicalKeyboardKey.keyD);
        expect(controller.danmakuVisible, isFalse);

        await sendProcessKey(PhysicalKeyboardKey.digit2);
        expect(engine.activeSlot, 1);

        // Now focus the danmaku TextField: bare single-key shortcuts must be
        // completely ignored so IME typing never triggers playback hotkeys.
        await tester.tap(find.byType(TextField).first);
        await tester.pump();

        await sendProcessKey(PhysicalKeyboardKey.space);
        await sendProcessKey(PhysicalKeyboardKey.keyK);
        await sendProcessKey(PhysicalKeyboardKey.keyD);
        await sendProcessKey(PhysicalKeyboardKey.keyT);
        await sendProcessKey(PhysicalKeyboardKey.digit1);
        expect(backend.playPauseToggles, 2);
        expect(controller.danmakuVisible, isFalse);
        expect(engine.activeSlot, 1);
      },
    );
  });

  group('Empty titlebar, queue drawer OSD/watermark & pause badge', () {
    testWidgets(
      'empty-state titlebar stays visible after returning home; queue drawer hides OSD and pause watermark',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 520));

        // Empty state: WorkspaceSidebar is visible & interactive (CustomTitleBar is playback-only).
        expect(find.byType(WorkspaceSidebar), findsOneWidget);
        expect(find.byType(CustomTitleBar), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('workspace-sidebar-drag-area')),
          findsOneWidget,
        );

        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // Playback state: CustomTitleBar replaces WorkspaceSidebar.
        expect(find.byType(CustomTitleBar), findsOneWidget);
        expect(find.byType(WorkspaceSidebar), findsNothing);
        final titleOpacityFinder = find.byKey(
          const ValueKey<String>('shell-title-bar-opacity'),
        );
        expect(tester.widget<AnimatedOpacity>(titleOpacityFinder).opacity, 1.0);

        // Let OSD auto-hide after 3s during playback, then close media back to home.
        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 240));
        expect(tester.widget<AnimatedOpacity>(titleOpacityFinder).opacity, 0.0);
        await controller.closeCurrentMedia();
        await tester.pump(const Duration(milliseconds: 240));

        // Back on empty home: WorkspaceSidebar is permanently visible & draggable.
        expect(find.byType(WorkspaceSidebar).hitTestable(), findsOneWidget);
        expect(find.byType(CustomTitleBar), findsNothing);
        expect(
          find.byKey(const ValueKey<String>('workspace-sidebar-drag-area')),
          findsOneWidget,
        );

        // Open media and pause to reveal _PausedBadge.
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        backend.emitStatus(PlaybackStatus.paused);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));

        final pausedBadge = find.byKey(
          const ValueKey<String>('stage-paused-badge'),
        );
        expect(pausedBadge, findsOneWidget);
        // Right edge shifted to 25 (1280 - 25 = 1255).
        expect(tester.getRect(pausedBadge).right, closeTo(1255.0, 0.5));
        // No '继续播放' tooltip on the pause watermark.
        expect(
          find.descendant(
            of: pausedBadge,
            matching: find.byType(VelaTooltip),
          ),
          findsNothing,
        );

        // Open episode queue drawer -> hides bottom OSD and pause watermark.
        await tester.tap(
          find.byKey(const ValueKey<String>('osd-episode-queue')),
        );
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.byType(EpisodeQueueDrawer), findsOneWidget);
        expect(pausedBadge, findsNothing);
        expect(
          tester
              .widget<PlaybackOsdOverlay>(find.byType(PlaybackOsdOverlay))
              .visible,
          isFalse,
        );

        // Close queue drawer -> pause watermark and OSD return.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.byType(EpisodeQueueDrawer), findsNothing);
        expect(pausedBadge, findsOneWidget);

        // Open ControlCenter -> pause watermark hides.
        await tester.tap(find.byKey(const ValueKey<String>('osd-settings')));
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(ControlCenterOverlay), findsOneWidget);
        expect(pausedBadge, findsNothing);
      },
    );
  });

  group('OSD auto-hide lock lifecycle', () {
    testWidgets(
      'closing media while an OSD popover is open clears the lock so the next episode auto-hides',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          VelaDesktopApp(
            controller: controller,
            startupArgs: const <String>['skip'],
          ),
        );
        await tester.pump(const Duration(milliseconds: 520));

        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        // Open the quality popover: it holds the shell's auto-hide lock.
        await tester.tap(find.text('原画'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('画质'), findsOneWidget);

        // Close media while the popover is still open (the sticky-lock case).
        await controller.closeCurrentMedia();
        await tester.pump(const Duration(milliseconds: 240));
        expect(find.text('画质'), findsNothing);

        // Next episode: the OSD must auto-hide again after the 3s timer.
        await controller.openMediaItem(_item2, showToast: false);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        expect(
          tester
              .widget<PlaybackOsdOverlay>(find.byType(PlaybackOsdOverlay))
              .visible,
          isTrue,
        );

        await tester.pump(const Duration(seconds: 4));
        await tester.pump(const Duration(milliseconds: 240));
        expect(
          tester
              .widget<PlaybackOsdOverlay>(find.byType(PlaybackOsdOverlay))
              .visible,
          isFalse,
          reason: 'media close must release the popover auto-hide lock',
        );
      },
    );
  });

  group('Quality pill plain labels, fallback banner & centered capsule', () {
    testWidgets(
      'quality pill shows plain-language labels, fallback dot/banner, and opens enhancement center',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final createdDir = await tester.runAsync<Directory>(() async {
          final created =
              await Directory.systemTemp.createTemp('vela_quality_v091_');
          await File(p.join(created.path, 'animejanai.conf')).writeAsString('');
          return created;
        });
        final dir = createdDir!;
        addTearDown(() => dir.deleteSync(recursive: true));

        final engine = _MixedSlotsQualityEngine();
        final controller = _buildController(
          engine: engine,
          runtimeConfig: VelaRuntimeConfig(
            ajiRuntimeRoot: dir.path.replaceAll('\\', '/'),
            animejanaiConfPath:
                p.join(dir.path, 'animejanai.conf').replaceAll('\\', '/'),
            defaultHwdec: 'nvdec',
            defaultMediaDir: '',
            danmuApiEndpoint: '',
            danmuApiLauncherPath: '',
          ),
        );
        addTearDown(controller.dispose);
        await tester.runAsync(() => controller.initialize());

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 100));
        await controller.openMediaItem(_item, showToast: false);
        controller.enhancementStatus.value = const EnhancementStatus(
          enabled: true,
          requestedPreset: EnhancementPreset.s1UpscaleRife,
          effectivePreset: EnhancementPreset.s0Passthrough,
          activation: EnhancementActivation.bypassed,
          gpuTier: EnhancementGpuTier.officialSm89,
          bypassReason: EnhancementBypassReason.sourceOutOfRange,
          preflight: EnhancementPreflightResult(
            gpuTier: EnhancementGpuTier.officialSm89,
            items: <EnhancementMissingItem>[],
          ),
        );
        await tester.pump(const Duration(milliseconds: 120));

        // Fallback dot is shown when bypassed.
        expect(
          find.byKey(const ValueKey<String>('osd-quality-fallback-dot')),
          findsOneWidget,
        );
        expect(find.text('原画'), findsOneWidget);

        // Open quality popover: fallback banner + clean plain labels.
        await tester.tap(find.text('原画'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(
          find.byKey(const ValueKey<String>('quality-popover-status-banner')),
          findsOneWidget,
        );
        expect(
          find.text(EnhancementStatus.sourceOutOfRangeMessage),
          findsWidgets,
        );
        expect(find.text('双擎'), findsOneWidget);
        expect(find.text('AnimeJaNai V3.1 Balanced'), findsNothing);
        expect(find.textContaining('display-resample'), findsNothing);
        expect(find.textContaining('S2 ·'), findsNothing);

        // Action row opens ControlCenter directly on enhancement section.
        await tester.tap(
          find.byKey(const ValueKey<String>('quality-open-enhancement-center')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(
          find.byKey(const ValueKey<String>('control-center-enhancement-pane')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'danmaku capsule centers on wide window and falls back cleanly at 900x600 and 600x600 without overflow',
      (WidgetTester tester) async {
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = _buildController();
        addTearDown(controller.dispose);

        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 100));
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        final centeredCapsule = find.byKey(
          const ValueKey<String>('osd-danmaku-capsule-centered'),
        );
        expect(centeredCapsule, findsOneWidget);
        expect(tester.getCenter(centeredCapsule).dx, closeTo(640.0, 0.5));
        expect(tester.takeException(), isNull);

        // 900x600 falls back to Row + Expanded without overlap/overflow.
        await tester.binding.setSurfaceSize(const Size(900, 600));
        await tester.pump(const Duration(milliseconds: 120));
        expect(centeredCapsule, findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 600x600 compact mode also renders without overflow.
        await tester.binding.setSurfaceSize(const Size(600, 600));
        await tester.pump(const Duration(milliseconds: 120));
        expect(centeredCapsule, findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('High-frequency ValueNotifier subscriptions & thumbnail preview', () {
    testWidgets(
      'position and telemetry updates refresh OSD seekbar & i/T without controller notifications',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump(const Duration(milliseconds: 100));
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        expect(backend.observing, isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
        await tester.pump();
        expect(backend.observing, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await tester.pump();

        var controllerNotifications = 0;
        controller.addListener(() => controllerNotifications++);

        backend.emitPosition(const Duration(minutes: 1, seconds: 23));
        backend.emitTelemetry(
          const PlaybackTelemetry(
            vo: 'gpu-next',
            currentVo: 'gpu-next',
            estimatedVfFps: 47.952,
          ),
        );
        await tester.pump();

        expect(controllerNotifications, 0);
        expect(find.text('01:23 / 24:00'), findsWidgets);
        expect(find.text('47.952'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
        await tester.pump();
        expect(backend.observing, isFalse);
        controller.setDiagnosticsVisible(true);
        expect(backend.observing, isTrue);
        controller.setDiagnosticsVisible(false);
        expect(backend.observing, isFalse);
      },
    );

    testWidgets(
      'seekbar hover requests thumbnail, decodes RGBA preview card, cancels on exit, and fails open on null',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final thumbService = _FakeThumbnailPreviewService();
        final controller = _buildController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: const NoopImeGuard(),
              thumbnailService: thumbService,
            ),
          ),
        );
        await tester.pump();
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        expect(thumbService.setMediaCalls, contains(_item.locator));

        final seekbarPainter = find.descendant(
          of: find.byType(PlaybackOsdOverlay),
          matching: find.byWidgetPredicate(
            (w) =>
                w is CustomPaint &&
                w.painter.runtimeType.toString() == '_SeekBarPainter',
          ),
        );
        final seekRect = tester.getRect(seekbarPainter);

        final mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        // Hover over seekbar -> decodes thumbnail and shows 168x94 card
        // positioned tightly above the seekbar (2px gap).
        await mouse.moveTo(seekRect.center);
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pump();

        expect(thumbService.requestCount, greaterThanOrEqualTo(1));
        final cardFinder = find.byKey(
          const ValueKey<String>('seekbar-thumbnail-preview-card'),
        );
        expect(cardFinder, findsOneWidget);
        final cardRect = tester.getRect(cardFinder);
        expect(kSeekbarThumbnailPreviewSize, const Size(168, 94));
        expect(cardRect.size, kSeekbarThumbnailPreviewSize);
        expect(seekRect.top - cardRect.bottom, closeTo(2.0, 0.5));
        expect(cardRect.left, greaterThanOrEqualTo(0.0));
        expect(cardRect.right, lessThanOrEqualTo(1280.0));

        // Pointer exit -> cancels pending and removes card.
        await mouse.moveTo(const Offset(100, 100));
        await tester.pump();
        expect(thumbService.cancelCount, greaterThanOrEqualTo(1));
        expect(cardFinder, findsNothing);

        // Revisiting the same second reuses the resident texture.
        final count = thumbService.requests.length;
        thumbService.returnNull = true;
        await mouse.moveTo(seekRect.center);
        await tester.pump();
        expect(cardFinder, findsOneWidget);
        expect(thumbService.requests.length, count);
        await mouse.moveTo(const Offset(100, 100));
        await tester.pump();

        // Fail-open for an uncached second.
        await mouse.moveTo(seekRect.center + Offset(seekRect.width / 4, 0));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pump();
        expect(cardFinder, findsNothing);
        expect(find.text('18:00'), findsOneWidget);

        // Media change syncs setMediaSource.
        await controller.openMediaItem(_item2, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));
        expect(thumbService.setMediaCalls.last, _item2.locator);

        // Injected service is NOT disposed by shell.
        await tester.pumpWidget(const SizedBox.shrink());
        expect(thumbService.disposeCalls, 0);
      },
    );

    testWidgets(
      'self-update beforeShutdown waits for the shell thumbnail release',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final thumbService = _FakeThumbnailPreviewService();
        final controller = _buildController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: const NoopImeGuard(),
              thumbnailService: thumbService,
            ),
          ),
        );
        await tester.pump();
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));
        expect(thumbService.setMediaCalls, contains(_item.locator));

        final hook = controller.selfUpdate.beforeShutdown;
        expect(
          hook,
          isNotNull,
          reason: 'the shell must mount its thumbnail release on updates',
        );

        final gate = thumbService.releaseGate = Completer<void>();
        await controller.closeCurrentMedia();
        await tester.pump();
        expect(thumbService.setMediaCalls.last, isNull);

        var shutdownAllowed = false;
        final handoff = hook!().then((_) => shutdownAllowed = true);
        await tester.pump();
        expect(
          shutdownAllowed,
          isFalse,
          reason: 'shutdown must stay gated on the thumbnail worker release',
        );
        gate.complete();
        await handoff;
        expect(shutdownAllowed, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        expect(controller.selfUpdate.beforeShutdown, isNull);
      },
    );

    testWidgets(
      'shell disposes only its own beforeShutdown hook',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final controller = _buildController();
        addTearDown(controller.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: const NoopImeGuard(),
              thumbnailService: _FakeThumbnailPreviewService(),
            ),
          ),
        );
        await tester.pump();
        expect(controller.selfUpdate.beforeShutdown, isNotNull);

        Future<void> injected() async {}
        controller.selfUpdate.beforeShutdown = injected;
        await tester.pumpWidget(const SizedBox.shrink());
        expect(controller.selfUpdate.beforeShutdown, same(injected));
      },
    );

    testWidgets(
      'seekbar hover micro-jitter and drag scrubbing render preview card with DefaultThumbnailPreviewService',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final gate = Completer<void>();
        var decodeCalls = 0;
        final decoder = _RecordingShellFrameDecoder(
          onDecode: (_) async {
            decodeCalls++;
            if (decodeCalls == 1) {
              await gate.future;
            }
          },
        );
        final thumbService = DefaultThumbnailPreviewService(
          decoder: decoder,
          debounceDuration: const Duration(milliseconds: 10),
        );
        addTearDown(thumbService.dispose);

        final controller = _buildController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: velaDesktopTheme(),
            home: VelaShellPage(
              controller: controller,
              startupArgs: const <String>['skip'],
              imeGuard: const NoopImeGuard(),
              thumbnailService: thumbService,
            ),
          ),
        );
        await tester.pump();
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        final seekbarFinder = find.byKey(const ValueKey('osd-seekbar'));
        final seekRect = tester.getRect(seekbarFinder);

        final mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        // Hover at center (bucket 720s) and let debounce fire into decode.
        await mouse.moveTo(seekRect.center);
        await tester.pump(const Duration(milliseconds: 25));
        expect(decodeCalls, 1);

        // Micro-jitter within the same 1s bucket while decode is still running.
        await mouse.moveTo(seekRect.center + const Offset(0.25, 0));
        await tester.pump();

        // Release decode; card must render without being cancelled by jitter.
        gate.complete();
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
        await tester.pump();

        final cardFinder = find.byKey(
          const ValueKey<String>('seekbar-thumbnail-preview-card'),
        );
        expect(cardFinder, findsOneWidget);
        expect(decodeCalls, 1);

        // Drag scrub to another bucket and verify previous frame stays visible
        // (never clears to blank) while moving smoothly with cursor.
        final drag = await tester.startGesture(seekRect.center);
        await tester.pump();
        expect(cardFinder, findsOneWidget);
        final startCardLeft = tester.getRect(cardFinder).left;
        await drag.moveBy(Offset(seekRect.width * 0.25, 0));
        await tester.pump();
        // Even before the new scrub frame finishes decoding, the preview card
        // remains mounted and tracks the pointer horizontally.
        expect(cardFinder, findsOneWidget);
        expect(tester.getRect(cardFinder).left, greaterThan(startCardLeft));
        await tester.pump(const Duration(milliseconds: 20));
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        });
        await tester.pump();
        expect(cardFinder, findsOneWidget);
        expect(decodeCalls, greaterThanOrEqualTo(2));
        await drag.up();
        await tester.pump();
        expect(cardFinder, findsNothing);
      },
    );
    testWidgets(
      'seekbar refines keyframes to exact seconds after 180ms with deterministic pointer timing',
      (tester) async {
        final thumbnails = _FakeThumbnailPreviewService()..returnNull = true;
        final controller = await _mountThumbnailShell(tester, thumbnails);
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds: 120));

        final seekbar = tester.getRect(
          find.byKey(const ValueKey('osd-seekbar')),
        );
        Offset atSecond(double second) => Offset(
          seekbar.left + seekbar.width * second / 1440,
          seekbar.center.dy,
        );
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        addTearDown(mouse.removePointer);

        await mouse.moveTo(atSecond(200.25));
        expect(thumbnails.requests.last.step, 1);
        await mouse.moveTo(
          atSecond(204.25),
          timeStamp: const Duration(milliseconds: 40),
        );
        expect(thumbnails.requests.last.step, 2);
        expect(thumbnails.requests.last.exact,isFalse);
        await tester.pump(const Duration(milliseconds: 179));
        expect(thumbnails.requests.last.step, 2);
        await tester.pump(const Duration(milliseconds: 1));
        expect(thumbnails.requests.last, (
          position: const Duration(milliseconds: 204250),
          step: 1,
          exact: true,
        ));

        await mouse.moveTo(
          Offset.zero,
          timeStamp: const Duration(milliseconds: 201),
        );
        final drag = await tester.startGesture(atSecond(200.25));
        await drag.moveTo(
          atSecond(230.25),
          timeStamp: const Duration(milliseconds: 300),
        );
        await drag.moveTo(
          atSecond(232.25),
          timeStamp: const Duration(milliseconds: 420),
        );
        expect(thumbnails.requests.last.exact, isFalse);
        await drag.moveTo(
          atSecond(234.25),
          timeStamp: const Duration(milliseconds: 539),
        );
        expect(thumbnails.requests.last.step, 2);
        await tester.pump(const Duration(milliseconds: 180));
        expect(thumbnails.requests.last, (
          position: const Duration(milliseconds: 234250),
          step: 1,
          exact: true,
        ));
        await drag.up();
        expect(thumbnails.requests.map((r) => r.exact), containsAllInOrder([false,true,false,true]));
      },
    );

    for (final switchEpisode in [false, true]) {
      testWidgets(
        'seekbar cancels the settle request on ${switchEpisode ? 'episode switch' : 'pointer exit'}',
        (tester) async {
          final thumbnails = _FakeThumbnailPreviewService()..returnNull = true;
          final controller = await _mountThumbnailShell(tester, thumbnails);
          await controller.openMediaItem(_item, showToast: false);
          await tester.pump(const Duration(milliseconds: 120));
          final seekbar = tester.getRect(
            find.byKey(const ValueKey('osd-seekbar')),
          );

          final mouse = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await mouse.addPointer(location: Offset.zero);
          addTearDown(mouse.removePointer);
          await mouse.moveTo(seekbar.center);
          await mouse.moveTo(
            seekbar.center + const Offset(25, 0),
            timeStamp: const Duration(milliseconds: 70),
          );
          expect(thumbnails.requests.last.step, 2);
          if (switchEpisode) {
            await controller.openMediaItem(_item2, showToast: false);
          } else {
            await mouse.moveTo(
              Offset.zero,
              timeStamp: const Duration(milliseconds: 90),
            );
          }
          await tester.pump();
          final count = thumbnails.requests.length;
          await tester.pump(const Duration(milliseconds: 200));
          expect(thumbnails.requests, hasLength(count));
        },
      );
    }

    testWidgets('seekbar cancels settling when a held drag leaves the track',
        (tester) async {
      final thumbnails = _FakeThumbnailPreviewService()..returnNull = true;
      final controller = await _mountThumbnailShell(tester, thumbnails);
      await controller.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      final seekbar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: seekbar.center);
      addTearDown(mouse.removePointer);
      await mouse.down(seekbar.center);
      await mouse.moveBy(const Offset(30, 0),
        timeStamp: const Duration(milliseconds: 20));
      await mouse.moveBy(const Offset(30, 0),
        timeStamp: const Duration(milliseconds: 40));
      expect(thumbnails.requests.last.step, 2);
      await mouse.moveTo(Offset(seekbar.right + 5, seekbar.center.dy),
        timeStamp: const Duration(milliseconds: 70));
      await tester.pump();
      final count = thumbnails.requests.length;
      await tester.pump(const Duration(milliseconds: 180));
      await mouse.up();
      expect(thumbnails.requests, hasLength(count));
    });

    testWidgets(
      'Shell prewarms only when enabled and releases on switch, home, disable and disposal',
      (tester) async {
        final decoder = _RecordingShellFrameDecoder();
        final service = DefaultThumbnailPreviewService(decoder: decoder);
        addTearDown(service.dispose);
        final controller = await _mountThumbnailShell(tester, service);
        Future<void> setEnabled(bool enabled) =>
            controller.setPlaybackPreferences(
              controller.playbackPreferencesNotifier.value.copyWith(
                seekThumbnailPreviewEnabled: enabled,
              ),
            );

        await setEnabled(false);
        await controller.openMediaItem(_item, showToast: false);
        await tester.pump();
        expect(decoder.events, isEmpty);

        await setEnabled(true);
        await tester.pump(const Duration(milliseconds:1499));
        expect(decoder.events,isEmpty);
        await tester.pump(const Duration(milliseconds:1));
        expect(decoder.events, ['open ${_item.locator}']);

        await controller.openMediaItem(_item2, showToast: false);
        await tester.pump();
        expect(decoder.events.last,'close');
        await tester.pump(const Duration(milliseconds:1500));
        expect(decoder.events, [
          'open ${_item.locator}',
          'close',
          'open ${_item2.locator}',
        ]);

        await controller.closeCurrentMedia();
        await tester.pump();
        expect(decoder.events.last, 'close');
        expect(decoder.isOpen, isFalse);

        await controller.openMediaItem(_item, showToast: false);
        await tester.pump(const Duration(milliseconds:1500));
        await setEnabled(false);
        await tester.pump();
        expect(decoder.events.length, 6);
        expect(decoder.events.last, 'close');
        expect(decoder.isOpen, isFalse);

        await setEnabled(true);
        await tester.pump(const Duration(milliseconds:1500));
        expect(decoder.isOpen, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
        expect(decoder.events.length, 8);
        expect(decoder.events.last, 'close');
        expect(decoder.isOpen, isFalse);
      },
    );

    testWidgets('texture LRU touches, evicts and disposes at each session boundary', (tester) async {
      final thumbnails = _FakeThumbnailPreviewService();
      final c = await _mountThumbnailShell(tester, thumbnails);
      await c.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      final rect = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      var t = 0;
      final preview = find.descendant(
        of: find.byKey(const ValueKey('seekbar-thumbnail-preview-card')),
        matching: find.byType(RawImage),
      );
      ui.Image? previous;
      Future<ui.Image> visit(int i, {bool cached = false}) async {
        final before = thumbnails.requestCount;
        final target = rect.center + Offset(i * 4, 0);
        await mouse.moveTo(target, timeStamp: Duration(milliseconds: t += 150));
        await tester.pump();
        // Each move targets a different bucket. While its pixels decode the
        // card deliberately keeps the last image. Await this transition only.
        final expected = before + (cached ? 0 : 1);
        expect(thumbnails.requestCount, expected);
        if (!cached) {
          final request = thumbnails.requests.last;
          final fraction = (target.dx - rect.left) / rect.width;
          final ms = (c.playbackState.duration.inMilliseconds * fraction).round();
          expect(request.position, Duration(milliseconds: ms));
          expect(request.exact, isTrue);
          expect(request.step, 1);
        }
        for (var attempt = 0; attempt <= 100; attempt++) {
          if (attempt > 0) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump();
          }
          if (preview.evaluate().isNotEmpty) {
            final image = tester.widget<RawImage>(preview).image;
            if (image != null && !identical(image, previous)) {
              expect(thumbnails.requestCount, expected);
              expect(image.debugDisposed, isFalse);
              previous = image;
              return image;
            }
          }
        }
        fail('No new thumbnail at visit $i '
            '(cached: $cached, requests: ${thumbnails.requestCount})');
      }
      final images = [for (var i = 0; i < 32; i++) await visit(i)];
      expect(images.toSet(), hasLength(32));
      expect(await visit(0, cached: true), same(images.first));
      await visit(32);
      expect(images[1].debugDisposed, isTrue);
      expect(images.first.debugDisposed, isFalse);
      await c.openMediaItem(_item2, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      expect(images.every((i) => i.debugDisposed), isTrue);
      final onDisable = await visit(1);
      Future<void> enable(bool value) => c.setPlaybackPreferences(
          c.playbackPreferencesNotifier.value.copyWith(seekThumbnailPreviewEnabled: value));
      await enable(false);
      await tester.pump();
      expect(onDisable.debugDisposed, isTrue);
      await enable(true);
      await tester.pump();
      final onHome = await visit(2);
      await c.closeCurrentMedia();
      await tester.pump();
      expect(onHome.debugDisposed, isTrue);
      await c.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      final onDispose = await visit(3);
      await tester.pumpWidget(const SizedBox());
      expect(onDispose.debugDisposed, isTrue);
    });

    testWidgets('late moving frame never replaces the settled exact texture', (tester) async {
      final thumbnails = _FakeThumbnailPreviewService();
      final c = await _mountThumbnailShell(tester, thumbnails);
      await c.openMediaItem(_item, showToast: false);
      await tester.pump(const Duration(milliseconds: 120));
      final rect = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      thumbnails.coarseGate = Completer<void>();
      await mouse.moveTo(rect.center);
      await mouse.moveTo(rect.center + const Offset(30, 0),
          timeStamp: const Duration(milliseconds: 40));
      expect(thumbnails.requests.last.exact, isFalse);
      await tester.pump(const Duration(milliseconds: 180));
      expect(thumbnails.requests.last.exact, isTrue);
      Future<ui.Image> image() async {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        return tester.widget<RawImage>(find.descendant(
          of: find.byKey(const ValueKey('seekbar-thumbnail-preview-card')),
          matching: find.byType(RawImage))).image!;
      }
      final exact = await image();
      thumbnails.coarseGate!.complete();
      await tester.pump();
      expect(await image(), same(exact));
      expect(exact.debugDisposed, isFalse);
    });

    testWidgets('low memory and pause suppress scheduled warmup', (tester) async {
      final decoder = _RecordingShellFrameDecoder();
      final service = DefaultThumbnailPreviewService(decoder: decoder);
      addTearDown(service.dispose);
      final controller = await _mountThumbnailShell(tester,service);
      await controller.setLowMemoryMode(true);
      await controller.openMediaItem(_item, showToast:false);
      await tester.pump(const Duration(seconds:2));
      expect(decoder.events,isEmpty);
      await controller.setLowMemoryMode(false);
      await tester.pump(const Duration(seconds:1));
      await controller.playerBackend.pause();
      await tester.pump(const Duration(seconds:2));
      expect(decoder.events,isEmpty);
      await controller.playerBackend.play();
      await tester.pump();
      await tester.pump(const Duration(milliseconds:1500));
      expect(decoder.isOpen,isTrue);
    });

    for (final updating in [false, true]) {
      testWidgets(
        'Shell exit awaits release ${updating ? 'already started by applying' : 'of the live session'}',
        (tester) async {
          final decoder = _RecordingShellFrameDecoder();
          final service = DefaultThumbnailPreviewService(decoder: decoder);
          addTearDown(service.dispose);
          final controller = await _mountThumbnailShell(tester, service);
          await controller.openMediaItem(_item, showToast: false);
          await tester.pump(const Duration(milliseconds:1500));
          expect(decoder.isOpen, isTrue);

          final release = Completer<void>();
          decoder.onClose = () => release.future;
          if (updating) {
            final progress =
                controller.selfUpdate.progress
                    as ValueNotifier<UpdateProgressSnapshot>;
            progress.value = const UpdateProgressSnapshot(
              phase: UpdatePhase.applying,
            );
            expect(decoder.events.last, 'close');
          }
          AppExitResponse? response;
          final exit = tester.binding.handleRequestAppExit().then((value) {
            response = value;
          });
          await tester.pump();
          final responseWhileClosing = response;
          release.complete();
          await exit;
          expect(responseWhileClosing, isNull);
          expect(response, AppExitResponse.exit);
          expect(decoder.events, ['open ${_item.locator}', 'close']);
          expect(decoder.isOpen, isFalse);
        },
      );
    }
  });

  group('VelaStartupSplash shell integration', () {
    testWidgets(
      'lands in the home slot before warm-up and keeps the empty host hidden',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        await tester.pump();

        expect(
          find.byKey(const ValueKey<String>('vela-startup-splash')),
          findsOneWidget,
        );
        final titleBar = find.byType(CustomTitleBar);
        expect(
          find.descendant(of: titleBar, matching: find.text('Vela')),
          findsNothing,
        );
        final homeMark = find.descendant(
          of: find.byType(EmptyStageHome),
          matching: find.byType(VelaBrandMark),
        );
        double homeMarkOpacity() => tester
            .widget<Opacity>(
              find.ancestor(of: homeMark, matching: find.byType(Opacity)).first,
            )
            .opacity;
        final start = tester.getCenter(find.byType(VelaBrandMark).last);
        final target = tester.getCenter(homeMark);
        expect(homeMarkOpacity(), 0);
        expect(backend.initializeCalls, 0);

        await tester.pump(const Duration(milliseconds: 530));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final flyingMark = find.byKey(
          const ValueKey<String>('vela-startup-flying-mark'),
        );
        expect(flyingMark, findsOneWidget);
        expect(
          (tester.getCenter(flyingMark) - target).distance,
          lessThan((start - target).distance),
        );
        expect(tester.getSize(flyingMark).width, inExclusiveRange(44, 72));
        expect(homeMarkOpacity(), 0);
        expect(backend.initializeCalls, 0);
        expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
        expect(
          tester.widget<ColoredBox>(
            find.byKey(const ValueKey<String>('empty-stage-mask')),
          ).color,
          const Color(0xFF0D0D0D),
        );

        await tester.pump(const Duration(milliseconds: 320));
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('vela-startup-splash')),
          findsNothing,
        );
        expect(homeMarkOpacity(), 1);
        expect(tester.getCenter(homeMark), target);
        expect(backend.initializeCalls, 1);
        expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('resizing during flight fades the mark at its last position', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = _buildController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 530));
      await tester.pump(const Duration(milliseconds: 50));

      final mark = find.byKey(const ValueKey<String>('vela-startup-flying-mark'));
      await tester.binding.setSurfaceSize(const Size(1200, 680));
      await tester.pump();
      final lastPosition = tester.getRect(mark);
      await tester.pump(const Duration(milliseconds: 30));
      expect(tester.getRect(mark), lastPosition);
      expect(
        tester.widget<Opacity>(find.ancestor(of: mark, matching: find.byType(Opacity)).first).opacity,
        lessThan(1),
      );
      expect(controller.initialized, isFalse);

      await tester.pump(const Duration(milliseconds: 320));
      await tester.pump();
      expect(mark, findsNothing);
      expect(
        find.descendant(
          of: find.byType(EmptyStageHome),
          matching: find.byType(VelaBrandMark),
        ),
        findsOneWidget,
      );
      expect(controller.initialized, isTrue);
      expect(tester.takeException(), isNull);
    });

    for (final delay in [300, 600, 900]) {
      testWidgets('forward at ${delay}ms yields before the launch batch', (tester) async {
        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend, batchStartup: true);
        var elapsedMs = 0;
        final timing = StartupTimingRecorder.instance;
        timing.resetForTest(elapsedMsProvider: () => elapsedMs);
        addTearDown(timing.resetForTest);
        addTearDown(controller.dispose);
        final splash = find.byKey(const ValueKey<String>('vela-startup-splash'));
        await tester.pumpWidget(VelaDesktopApp(controller: controller));
        expect(splash, findsOneWidget);
        final elapsed = Duration(milliseconds: delay);
        Timer(elapsed, () {
          elapsedMs = delay;
          controller.dispatchForwardedLaunch(SingleInstanceLaunchPayload([_item.locator]));
        });
        await tester.pump(elapsed);
        await tester.pump();
        expect(splash, findsNothing);
        expect(find.byType(EmptyStageHome), findsNothing);
        expect(timing.snapshot().forwardedMediaMs, delay);
        expect(timing.snapshot().splashFinishedMs, delay);
        expect(backend.openCalls, 0);
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(seconds: 1));
        expect(backend.initializeCalls, 1);
        expect(backend.openCalls, 1);
        expect(controller.currentItem?.locator, _item.locator);
        expect(backend.stageVisibleOnOpen, isTrue);
      });
    }

    testWidgets('empty forward does not interrupt the brand animation', (tester) async {
      final backend = _FakePlayerBackend();
      final controller = _buildController(backend: backend, batchStartup: true);
      addTearDown(controller.dispose);
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      await tester.pump(const Duration(milliseconds: 300));
      controller.dispatchForwardedLaunch(SingleInstanceLaunchPayload(const []));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey<String>('vela-startup-splash')), findsOneWidget);
      expect(backend.initializeCalls, 0);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(backend.initializeCalls, 1);
      expect(backend.openCalls, 0);
    });

    testWidgets('forward received before gate release skips empty splash', (tester) async {
      final backend = _FakePlayerBackend();
      final controller = _buildController(backend: backend, batchStartup: true);
      addTearDown(controller.dispose);
      controller.dispatchForwardedLaunch(SingleInstanceLaunchPayload([_item.locator]));
      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      expect(find.byKey(const ValueKey<String>('vela-startup-splash')), findsNothing);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(seconds: 1));
      expect(backend.initializeCalls, 1);
      expect(backend.openCalls, 1);
    });

    testWidgets('an early drop dismisses the splash and joins one warm-up', (
      WidgetTester tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final backend = _FakePlayerBackend()..initializeGate = Completer<void>();
      final drops = StreamController<List<String>>();
      addTearDown(drops.close);
      final controller = _buildController(
        backend: backend,
        droppedFiles: drops.stream,
      );
      addTearDown(controller.dispose);
      final splash = find.byKey(const ValueKey<String>('vela-startup-splash'));

      await tester.pumpWidget(VelaDesktopApp(controller: controller));
      expect(splash, findsOneWidget);
      expect(backend.initializeCalls, 0);
      drops.add(<String>[_item.locator]);
      await tester.idle();
      final warmup = controller.ensureBackendWarmedUp();
      expect(controller.ensureBackendWarmedUp(), same(warmup));

      await tester.pump();
      expect(splash, findsNothing);
      expect(backend.initializeCalls, 1);
      expect(backend.openCalls, 0);
      expect(backend.surfaceHost.currentWindowState.isStageVisible, isFalse);
      expect(controller.ensureBackendWarmedUp(), same(warmup));

      backend.initializeGate!.complete();
      await tester.pump();
      await warmup;
      expect(backend.openCalls, 1);
      expect(backend.stageVisibleOnOpen, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'launch media skips the splash and initializes playback immediately',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final backend = _FakePlayerBackend();
        final controller = _buildController(backend: backend);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          VelaDesktopApp(
            controller: controller,
            startupArgs: const <String>['C:/videos/ep01.mkv'],
          ),
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey<String>('vela-startup-splash')),
          findsNothing,
        );
        expect(backend.initializeCalls, 1);
        expect(backend.openCalls, 1);
      },
    );
  });

  group('switchQualitySlot source-range guard', () {
    test('4K out-of-range source bypasses to S0 with a warning toast', () async {
      final backend = _RangePlayerBackend(<String, String>{
        'width': '3840',
        'height': '2160',
        'container-fps': '23.976',
      });
      final engine = _FakeQualityEngine();
      final controller = _buildController(backend: backend, engine: engine);
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.switchQualitySlot(1);

      expect(engine.activeSlot, 0);
      expect(controller.activeSlot, 0);
      expect(controller.enhancementStatus.value.isBypassed, isTrue);
      expect(
        controller.activeToast?.title,
        EnhancementStatus.sourceOutOfRangeMessage,
      );
      expect(controller.activeToast?.kind, VelaToastKind.warning);
    });

    test('1080p60 out-of-range source stays at S0 and is bypassed', () async {
      final backend = _RangePlayerBackend(<String, String>{
        'width': '1920',
        'height': '1080',
        'container-fps': '60',
      });
      final engine = _FakeQualityEngine();
      final controller = _buildController(backend: backend, engine: engine);
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.switchQualitySlot(1);

      expect(engine.activeSlot, 0);
      expect(controller.activeSlot, 0);
      expect(controller.enhancementStatus.value.isBypassed, isTrue);
    });

    test('1080p24 in-range source activates the enhancement slot', () async {
      final backend = _RangePlayerBackend(<String, String>{
        'width': '1920',
        'height': '1080',
        'container-fps': '24',
      });
      final engine = _FakeQualityEngine();
      final controller = _buildController(backend: backend, engine: engine);
      addTearDown(controller.dispose);

      await controller.initialize();
      await controller.switchQualitySlot(1);

      expect(engine.activeSlot, 1);
      expect(controller.activeSlot, 1);
      expect(controller.enhancementStatus.value.isActive, isTrue);
      expect(controller.activeToast?.title, contains('已切换画质'));
    });
  });
}

Widget thumbnailShellApp(VelaShellPage shell) =>
    MaterialApp(theme: velaDesktopTheme(), home: shell);

Future<VelaPlayerController> _mountThumbnailShell(
  WidgetTester tester,
  ThumbnailPreviewService service,
) async {
  await tester.binding.setSurfaceSize(const Size(1280, 720));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final controller = _buildController();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    thumbnailShellApp(
      VelaShellPage(
        controller: controller,
        startupArgs: const ['skip'],
        imeGuard: const NoopImeGuard(),
        thumbnailService: service,
      ),
    ),
  );
  await tester.pump();
  return controller;
}

VelaPlayerController buildLocalThumbnailController(String runtimeRoot) {
  final history = LocalWatchHistoryStore(persistToDisk: false);
  final media = LocalFileMediaSourceProvider(historyStore: history);
  return VelaPlayerController(
    runtimeConfig: VelaRuntimeConfig(
      ajiRuntimeRoot: runtimeRoot, animejanaiConfPath: '',
      defaultHwdec: 'nvdec', defaultMediaDir: '',
      danmuApiEndpoint: '', danmuApiLauncherPath: '',
    ),
    playerBackend: _FakePlayerBackend()..mediaDuration = const Duration(seconds: 60),
    qualityEngine: _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: history,
  );
}

VelaPlayerController buildOpenController(PlayerBackend backend) =>
    _buildController(backend: backend);

VelaPlayerController _buildController({
  PlayerBackend? backend,
  _FakeQualityEngine? engine,
  VelaRuntimeConfig runtimeConfig = _runtimeConfig,
  Stream<List<String>>? droppedFiles,
  bool batchStartup = false,
}) {
  final media = _FakeMediaSourceProvider();
  return VelaPlayerController(
    runtimeConfig: runtimeConfig,
    playerBackend: backend ?? _FakePlayerBackend(),
    qualityEngine: engine ?? _FakeQualityEngine(),
    danmakuPipeline: _FakeDanmakuPipeline(),
    mediaProvider: media,
    identityResolver: media,
    historyStore: LocalWatchHistoryStore(persistToDisk: false),
    droppedFilesStream: droppedFiles,
    scheduleStartupBatch: batchStartup ? Timer.new : null,
  );
}

class _RecordingImeGuard implements PlatformImeGuard {
  final List<bool> calls = <bool>[];
  int disposeCalls = 0;

  @override
  void setImeEnabled(bool enabled) {
    calls.add(enabled);
  }

  @override
  void dispose() {
    disposeCalls++;
  }
}

class _FakeThumbnailPreviewService implements ThumbnailPreviewService {
  final List<String?> setMediaCalls = <String?>[];
  Completer<void>? releaseGate;
  final requests = <({Duration position, int? step, bool exact})>[];
  int get requestCount => requests.length;
  int cancelCount = 0;
  int disposeCalls = 0;
  Completer<void>? coarseGate;
  bool returnNull = false;

  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {
    setMediaCalls.add(locator);
    if (locator == null) await releaseGate?.future;
  }

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  }) async {
    requests.add((position: position, step: bucketStepSeconds, exact: exact));
    if (!exact) await coarseGate?.future;
    if (returnNull) return null;
    const w = 168;
    const h = 94;
    final bytes = Uint8List(w * h * 4);
    for (var i = 0; i < bytes.length; i += 4) {
      bytes[i] = 251;
      bytes[i + 1] = 114;
      bytes[i + 2] = 153;
      bytes[i + 3] = 255;
    }
    return ThumbnailPreviewResult(
      bucketSeconds: (position.inSeconds ~/ 2) * 2,
      width: w,
      height: h,
      rgbaBytes: bytes,
    );
  }

  @override
  void cancelPending() {
    cancelCount++;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }
}

class _RecordingShellFrameDecoder implements ThumbnailFrameDecoder {
  _RecordingShellFrameDecoder({this.onDecode});

  final Future<void> Function(Duration position)? onDecode;
  final events = <String>[];
  Future<void> Function()? onClose;
  bool _open = false;

  @override
  bool get isOpen => _open;

  @override
  Future<bool> open(String locator) async {
    events.add('open $locator');
    _open = true;
    return true;
  }

  @override
  Future<Uint8List?> decodeFrameAt(
    Duration position, {
    required int width,
    required int height,
    bool exact = true,
  }) async {
    await onDecode?.call(position);
    final bytes = Uint8List(width * height * 4);
    for (var i = 0; i < bytes.length; i += 4) {
      bytes[i] = 0xFB;
      bytes[i + 1] = 0x72;
      bytes[i + 2] = 0x99;
      bytes[i + 3] = 0xFF;
    }
    return bytes;
  }

  @override
  Future<void> close() async {
    events.add('close');
    await onClose?.call();
    _open = false;
  }

  @override
  Future<void> dispose() async {
    _open = false;
  }
}

class _FakeSurfaceHost implements NativeVideoSurfaceHost {
  final _controller = StreamController<WindowStateSnapshot>.broadcast();
  WindowStateSnapshot _state = const WindowStateSnapshot();

  @override
  VideoSurfaceMode get mode => VideoSurfaceMode.nativeWindowHost;

  @override
  WindowStateSnapshot get currentWindowState => _state;

  @override
  Stream<WindowStateSnapshot> get windowStateStream => _controller.stream;

  @override
  Future<int?> acquireNativeHandle() async => 4067078;

  @override
  Future<void> syncStageRect(
    SurfaceRect logicalRect,
    double devicePixelRatio, {
    required bool visible,
  }) async {
    _state = _state.copyWith(isStageVisible: visible && !logicalRect.isEmpty);
    if (!_controller.isClosed) _controller.add(_state);
  }

  @override
  Future<bool> toggleFullscreen() async {
    _state = _state.copyWith(isFullscreen: !_state.isFullscreen);
    if (!_controller.isClosed) _controller.add(_state);
    return _state.isFullscreen;
  }

  @override
  Future<bool> togglePictureInPicture() async => false;

  @override
  Future<void> beginWindowDrag() async {}

  @override
  Future<void> minimizeWindow() async {}

  @override
  Future<bool> toggleMaximizeWindow() async => false;

  @override
  Future<void> closeWindow() async {}

  @override
  Future<void> dispose() async {
    await _controller.close();
  }
}

class _FakePlayerBackend implements PlaybackTelemetryControl {
  bool observing = false;
  @override
  void setTelemetryObserved(bool observed) => observing = observed;

  @override
  Future<PlaybackTelemetry?> pollTelemetry() async => null;

  _FakePlayerBackend() : surfaceHost = _FakeSurfaceHost();

  @override
  final NativeVideoSurfaceHost surfaceHost;

  final _stateController = StreamController<PlaybackState>.broadcast();
  final _telemetryController = StreamController<PlaybackTelemetry>.broadcast();
  final _logController = StreamController<BackendLogEntry>.broadcast();

  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  Duration mediaDuration = const Duration(minutes: 24);
  int playPauseToggles = 0;
  int initializeCalls = 0;
  int openCalls = 0;
  Completer<void>? gate;
  bool? stageVisibleOnOpen;
  Completer<void>? initializeGate;

  void emitStatus(PlaybackStatus status) {
    _state = _state.copyWith(status: status);
    _stateController.add(_state);
  }

  void emitPosition(Duration position) {
    _state = _state.copyWith(position: position);
    _stateController.add(_state);
  }

  void emitTelemetry(PlaybackTelemetry telemetry) {
    _telemetryController.add(telemetry);
  }

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateController.stream;

  @override
  Stream<PlaybackTelemetry> get telemetryStream => _telemetryController.stream;

  @override
  Stream<BackendLogEntry> get logStream => _logController.stream;

  @override
  Future<void> initialize(PlayerBackendConfig config) async {
    initializeCalls++;
    await initializeGate?.future;
    _telemetryController.add(
      const PlaybackTelemetry(vo: 'gpu-next', currentVo: 'gpu-next'),
    );
  }

  @override
  Future<void> open(MediaOpenRequest request) async {
    openCalls++;
    if (gate != null) await gate!.future;
    stageVisibleOnOpen = surfaceHost.currentWindowState.isStageVisible;
    _state = _state.copyWith(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      duration: mediaDuration,
      position: const Duration(seconds: 12),
    );
    _stateController.add(_state);
  }

  @override
  Future<void> play() async {
    emitStatus(PlaybackStatus.playing);
  }

  @override
  Future<void> pause() async {
    emitStatus(PlaybackStatus.paused);
  }

  @override
  Future<void> togglePlayPause() async {
    playPauseToggles++;
  }

  @override
  Future<void> seek(Duration position, {bool exact = false}) async {
    emitPosition(position);
  }

  @override
  Future<void> setRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<void> selectTrack(TrackType type, String trackId) async {}

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _stateController.add(_state);
  }

  @override
  Future<void> setEngineProperty(String name, String value) async {}

  @override
  Future<String?> getEngineProperty(String name) async => '';

  @override
  Future<void> sendEngineCommand(List<String> command) async {}

  @override
  Future<void> dispose() async {
    await surfaceHost.dispose();
    await _stateController.close();
    await _telemetryController.close();
    await _logController.close();
  }
}

class _RangePlayerBackend extends _FakePlayerBackend {
  _RangePlayerBackend(this._properties);

  final Map<String, String> _properties;

  @override
  Future<String?> getEngineProperty(String name) async =>
      _properties[name] ?? '';
}

class _FakeQualityEngine implements QualityProfileEngine {
  final _slotController = StreamController<int>.broadcast();
  int _slot = 0;

  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: '超分',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
  ];

  @override
  int get activeSlot => _slot;

  @override
  bool get isFilterAttached => true;

  @override
  bool get isFilterFailed => false;

  @override
  Stream<int> get activeSlotStream => _slotController.stream;

  @override
  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config) async =>
      availableSlots;

  @override
  Future<QualitySwitchResult> switchSlot(int slotIndex) async {
    _slot = slotIndex;
    _slotController.add(slotIndex);
    return QualitySwitchResult(
      targetSlot: slotIndex,
      succeeded: true,
      elapsedMs: 12,
    );
  }

  @override
  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex) =>
      switchSlot(slotIndex);

  @override
  void markFilterFailed() {}

  @override
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  }) async => null;

  @override
  Future<void> dispose() async {
    await _slotController.close();
  }
}

class _MixedSlotsQualityEngine extends _FakeQualityEngine {
  @override
  List<QualitySlotSpec> get availableSlots => const <QualitySlotSpec>[
    QualitySlotSpec(
      slotIndex: 0,
      name: '直通',
      tier: QualityTier.passthrough,
      backend: QualityBackendKind.passthrough,
    ),
    QualitySlotSpec(
      slotIndex: 1,
      name: 'S1 · Vela S1 · 超分+RIFE',
      tier: QualityTier.flagship,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
      usesRife: true,
    ),
    QualitySlotSpec(
      slotIndex: 2,
      name: 'S3 · Vela S2 · display-resample · AnimeJaNai V3.1 Balanced',
      tier: QualityTier.upscaleOnly,
      backend: QualityBackendKind.tensorRt,
      usesUpscale: true,
    ),
  ];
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
  }) => const <DanmakuComment>[];

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {}

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {}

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

class _FakeMediaSourceProvider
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
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaCatalogPage> search(
    String query, {
    String? cursor,
    int limit = 50,
  }) async => const MediaCatalogPage(items: <MediaItem>[]);

  @override
  Future<MediaOpenRequest> resolvePlayable(MediaItem item) async =>
      MediaOpenRequest(uri: item.locator);

  @override
  Future<MediaEpisodeIdentity?> resolveFromLocalFile(String filePath) async =>
      null;

  @override
  Future<MediaEpisodeIdentity?> resolveFromItem(MediaItem item) async => null;
}
