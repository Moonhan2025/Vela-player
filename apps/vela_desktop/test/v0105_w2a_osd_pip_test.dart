import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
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
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

import 'control_center_ui_test.dart'
    show
        ControlCenterFakeMediaProvider,
        ControlCenterFakePlayerBackend,
        ControlCenterFakeQualityEngine,
        ControlCenterFakeSurfaceHost,
        kTestRuntimeConfig;

const _testMedia = MediaItem(
  id: 'w2a-osd-pip-ep1',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'W2A OSD PiP EP01.mkv',
  locator: 'C:/videos/W2A OSD PiP EP01.mkv',
);

const _testMediaPrev = MediaItem(
  id: 'w2a-osd-pip-ep0',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'W2A OSD PiP EP00.mkv',
  locator: 'C:/videos/W2A OSD PiP EP00.mkv',
);

void main() {
  group('Wave 2A: OSD subtitle/speed split & width layout', () {
    testWidgets(
      'bottom bar places 字幕 pill between 画质 and 1.0x with 7px gaps and splits popovers cleanly',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        final quality = find.byKey(const ValueKey<String>('osd-quality-pill'));
        final subtitle = find.byKey(const ValueKey<String>('osd-subtitle-pill'));
        final speed = find.byKey(const ValueKey<String>('osd-speed-pill'));
        final aspect = find.byTooltip('画面比例');

        expect(quality, findsOneWidget);
        expect(subtitle, findsOneWidget);
        expect(speed, findsOneWidget);
        expect(aspect, findsOneWidget);

        expect(tester.getRect(subtitle).left - tester.getRect(quality).right, 7);
        expect(tester.getRect(speed).left - tester.getRect(subtitle).right, 7);
        expect(tester.getRect(aspect).left - tester.getRect(speed).right, 7);

        // Subtitle pill opens tracks/subtitles popover only.
        await tester.tap(subtitle);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('音轨'), findsOneWidget);
        expect(find.text('外挂字幕'), findsOneWidget);
        expect(find.text('关闭字幕'), findsOneWidget);
        expect(find.text('副字幕'), findsOneWidget);
        expect(find.byKey(const ValueKey('osd-subtitle-scale')), findsOneWidget);
        expect(find.byKey(const ValueKey('osd-subtitle-position')), findsOneWidget);
        expect(find.text('复位字幕样式'), findsOneWidget);
        expect(find.text('倍速'), findsNothing);
        expect(find.text('观影辅助 · 睡眠定时'), findsNothing);

        // Speed pill switches directly to pure speed + sleep timer popover.
        await tester.tap(speed);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.text('倍速'), findsOneWidget);
        expect(find.text('0.5x'), findsOneWidget);
        expect(find.text('2.0x'), findsOneWidget);
        expect(find.text('观影辅助 · 睡眠定时'), findsOneWidget);
        expect(find.byKey(const ValueKey('osd-sleep-off')), findsOneWidget);
        expect(find.byKey(const ValueKey('osd-sleep-quit_app')), findsOneWidget);
        expect(find.text('音轨'), findsNothing);
        expect(find.text('关闭字幕'), findsNothing);
        expect(find.text('外挂字幕'), findsNothing);
        expect(find.text('副字幕'), findsNothing);
        expect(find.byKey(const ValueKey('osd-subtitle-scale')), findsNothing);
        expect(find.text('复位字幕样式'), findsNothing);

        // Enhancement lock hint stays reachable in pure speed popover.
        await tester.runAsync(() => env.controller.switchQualitySlot(1));
        await tester.pump();
        expect(find.text('增强模式下倍速锁定 1.0x'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'deadlock #3: centered danmaku capsule does not overlap at 1280x720 and 860px falls back with zero overflow',
      (tester) async {
        final env = await _mountShell(
          tester,
          size: const Size(1280, 720),
          longDurationWithPrevEpisode: true,
        );

        final centered = find.byKey(
          const ValueKey<String>('osd-danmaku-capsule-centered'),
        );
        final quality = find.byKey(const ValueKey<String>('osd-quality-pill'));
        final subtitle = find.byKey(const ValueKey<String>('osd-subtitle-pill'));
        final speed = find.byKey(const ValueKey<String>('osd-speed-pill'));
        final timeReadout = find.textContaining('1:30:00');

        expect(centered, findsOneWidget);
        expect(tester.getCenter(centered).dx, closeTo(640.0, 0.5));
        expect(quality, findsOneWidget);
        expect(subtitle, findsOneWidget);
        expect(speed, findsOneWidget);
        expect(timeReadout, findsOneWidget);

        final danmakuToggleRect = tester.getRect(find.byTooltip('关闭弹幕 (D)'));
        expect(
          tester.getRect(timeReadout).right,
          lessThanOrEqualTo(danmakuToggleRect.left),
        );
        expect(
          tester.getRect(centered).right,
          lessThanOrEqualTo(tester.getRect(quality).left),
        );
        expect(tester.takeException(), isNull);

        // 860px intermediate width with prev episode & >1h duration: zero overflow.
        await tester.binding.setSurfaceSize(const Size(860, 600));
        await tester.pump(const Duration(milliseconds: 120));
        expect(centered, findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        expect(quality, findsOneWidget);
        expect(subtitle, findsOneWidget);
        expect(speed, findsOneWidget);
        expect(
          tester.getRect(timeReadout).right,
          lessThanOrEqualTo(tester.getRect(quality).left),
        );
        expect(tester.takeException(), isNull);

        // Keep reference alive until test ends cleanly.
        expect(env.controller.mediaVisible, isTrue);
      },
    );
  });

  group('Wave 2A: PiP titlebar chrome & auto-hide boundaries', () {
    testWidgets(
      'PiP titlebar button has key, transparent active background, accent icon, and hover background only on hover',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        final pipAction = find.byKey(
          const ValueKey<String>('titlebar-pip-action'),
        );
        expect(pipAction, findsOneWidget);

        await tester.tap(pipAction);
        await tester.binding.setSurfaceSize(const Size(640, 360));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));

        expect(env.controller.windowState.isPip, isTrue);

        AnimatedContainer actionContainer() => tester.widget<AnimatedContainer>(
          find.descendant(
            of: pipAction,
            matching: find.byType(AnimatedContainer),
          ),
        );
        Icon actionIcon() => tester.widget<Icon>(
          find.descendant(of: pipAction, matching: find.byType(Icon)),
        );

        final tokens = VelaAppearanceScope.of(
          tester.element(find.byType(CustomTitleBar)),
        );
        final unhoveredBg =
            (actionContainer().decoration as BoxDecoration).color;
        expect(unhoveredBg, Colors.transparent);
        expect(unhoveredBg, isNot(const Color(0xFF1F2430)));
        expect(actionIcon().color, tokens.accentColor);

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(200, 200));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(pipAction));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));

        final hoveredBg = (actionContainer().decoration as BoxDecoration).color;
        expect(hoveredBg, const Color(0x1AFFFFFF));

        await mouse.moveTo(const Offset(200, 200));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 180));
        expect(
          (actionContainer().decoration as BoxDecoration).color,
          Colors.transparent,
        );
      },
    );

    testWidgets(
      'deadlock #1a: hovering bottom OSD without MouseRegion.onExit then entering PiP auto-hides OSD & titlebar after 3s and wakes on hover',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(300, 200));
        addTearDown(mouse.removePointer);

        // Hover bottom OSD bar so _hoveredOsd becomes true.
        await mouse.moveTo(tester.getCenter(find.byIcon(Icons.tune_rounded)));
        await tester.pump();

        // Enter PiP directly without triggering MouseRegion.onExit (simulating
        // Win32 SetWindowPos moving the window away from the OS cursor without
        // delivering WM_MOUSELEAVE to Flutter).
        await env.controller.togglePictureInPicture();
        await tester.pump();
        expect(env.controller.windowState.isPip, isTrue);

        // Stationary for 3s -> both bottom OSD and CustomTitleBar must hide synchronously.
        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, true);

        // Re-hovering the stage immediately wakes both OSD and CustomTitleBar.
        await mouse.moveTo(const Offset(320, 180));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, false);

        // Moving pointer out of the stage and staying idle 3s hides both again.
        await mouse.moveTo(const Offset(-10, -10));
        await tester.pump();
        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, true);
      },
    );

    testWidgets(
      'deadlock #1b: entering PiP with an open OSD popover closes popover and auto-hides OSD & titlebar after 3s',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        await tester.tap(find.text('1.0x'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(find.byKey(const ValueKey<String>('osd-popover-scrim')), findsOneWidget);

        await env.controller.togglePictureInPicture();
        await tester.binding.setSurfaceSize(const Size(640, 360));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        expect(find.byKey(const ValueKey<String>('osd-popover-scrim')), findsNothing);
        expect(find.text('倍速'), findsNothing);

        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, true);
      },
    );

    testWidgets(
      'deadlock #2: entering PiP while danmaku input holds focus unfocuses node and auto-hides OSD & titlebar after 3s',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        final fieldFinder = find.byType(TextField);
        await tester.tap(fieldFinder);
        await tester.pump();
        final focusNode = tester.widget<TextField>(fieldFinder).focusNode!;
        expect(focusNode.hasFocus, isTrue);

        await env.controller.togglePictureInPicture();
        await tester.binding.setSurfaceSize(const Size(640, 360));
        await tester.pump();
        await tester.pump();

        expect(focusNode.hasFocus, isFalse);
        expect(find.byType(TextField), findsNothing);

        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, true);
      },
    );

    testWidgets(
      'PiP scrubbing keeps OSD visible while dragging seekbar and hides 3s after release',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1280, 720));

        await env.controller.togglePictureInPicture();
        await tester.binding.setSurfaceSize(const Size(640, 360));
        await tester.pump();

        final seekbar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
        final drag = await tester.startGesture(seekbar.centerLeft + const Offset(20, 0));
        await drag.moveBy(const Offset(120, 0));
        await tester.pump(const Duration(seconds: 3, milliseconds: 200));
        _expectChromeHidden(tester, false);

        await drag.up();
        await tester.pump();
        await tester.pump(const Duration(seconds: 3, milliseconds: 50));
        await tester.pump(const Duration(milliseconds: 240));
        _expectChromeHidden(tester, true);
      },
    );
  });

  group('v0.10.5 W4: OSD popover resize & F11 anchor alignment', () {
    Rect popoverCardRect(WidgetTester tester, String popoverName) {
      if (popoverName == 'volume') {
        return tester.getRect(find.byKey(const ValueKey<String>('osd-volume-card')));
      }
      final popoverRoot = find.byKey(ValueKey<String>('popover-$popoverName'));
      expect(popoverRoot, findsOneWidget);
      expect(find.descendant(of:popoverRoot,matching:find.byType(BackdropFilter)),findsNothing);
      return tester.getRect(
        find.descendant(
          of: popoverRoot,
          matching: find.byType(ClipRRect),
        ).first,
      );
    }

    Future<void> expectPopoverAligned(
      WidgetTester tester, {
      required String popoverName,
      required Finder anchorFinder,
      required double overlayWidth,
      double halfClampWidth = 170.0,
    }) async {
      final cardRect = popoverCardRect(tester, popoverName);
      final anchorCenter = tester.getCenter(anchorFinder);
      final minCenter = halfClampWidth + 8.0;
      final maxCenter = overlayWidth - halfClampWidth - 8.0;
      final expectedCenterDx = anchorCenter.dx.clamp(minCenter, maxCenter);

      expect(cardRect.left, greaterThanOrEqualTo(8.0 - 0.5));
      expect(cardRect.right, lessThanOrEqualTo(overlayWidth - 8.0 + 0.5));
      expect(cardRect.center.dx, closeTo(expectedCenterDx, 2.0));
    }

    testWidgets(
      'quality popover stays in-bounds and re-centers on 1920x1080 fullscreen -> 1280x720 shrink',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1920, 1080));
        final host = env.backend.surfaceHost as ControlCenterFakeSurfaceHost;
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.pump();

        final qualityPill = find.byKey(const ValueKey<String>('osd-quality-pill'));
        await tester.tap(qualityPill);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        await expectPopoverAligned(
          tester,
          popoverName: 'quality',
          anchorFinder: qualityPill,
          overlayWidth: 1920,
        );

        // Exit fullscreen & shrink window to 1280x720.
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: false),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pump();
        await tester.pump();

        await expectPopoverAligned(
          tester,
          popoverName: 'quality',
          anchorFinder: qualityPill,
          overlayWidth: 1280,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'tracks (字幕) and speed (1.0x) popovers re-center across both shrink (1920->1280) and expand (1280->1920)',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1920, 1080));
        final host = env.backend.surfaceHost as ControlCenterFakeSurfaceHost;
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.pump();

        final subtitlePill = find.byKey(const ValueKey<String>('osd-subtitle-pill'));
        final speedPill = find.byKey(const ValueKey<String>('osd-speed-pill'));

        // 1) Open 字幕 popover at 1920x1080 -> shrink to 1280x720 -> expand back to 1920x1080.
        await tester.tap(subtitlePill);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await expectPopoverAligned(
          tester,
          popoverName: 'tracks',
          anchorFinder: subtitlePill,
          overlayWidth: 1920,
        );

        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: false),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'tracks',
          anchorFinder: subtitlePill,
          overlayWidth: 1280,
        );

        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'tracks',
          anchorFinder: subtitlePill,
          overlayWidth: 1920,
        );

        // 2) Switch to 1.0x speed popover at 1920x1080 -> shrink to 1280x720 -> expand to 1920x1080.
        await tester.tap(speedPill);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await expectPopoverAligned(
          tester,
          popoverName: 'speed',
          anchorFinder: speedPill,
          overlayWidth: 1920,
        );

        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: false),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'speed',
          anchorFinder: speedPill,
          overlayWidth: 1280,
        );

        host.emitWindowState(
          env.controller.windowState.copyWith(isMaximized: true),
        );
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'speed',
          anchorFinder: speedPill,
          overlayWidth: 1920,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'volume popover re-centers across shrink (1920->1280) and expand (1280->1920)',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1920, 1080));
        final host = env.backend.surfaceHost as ControlCenterFakeSurfaceHost;
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.pump();

        final volumeIcon = find.byIcon(Icons.volume_up_rounded);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(200, 200));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(tester.getCenter(volumeIcon));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        await expectPopoverAligned(
          tester,
          popoverName: 'volume',
          anchorFinder: volumeIcon,
          overlayWidth: 1920,
          halfClampWidth: 28.0,
        );

        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: false),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'volume',
          anchorFinder: volumeIcon,
          overlayWidth: 1280,
          halfClampWidth: 28.0,
        );

        // Keep mouse on the volume icon before the 250ms hover-exit timer fires.
        await mouse.moveTo(tester.getCenter(volumeIcon));
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.binding.setSurfaceSize(const Size(1920, 1080));
        await tester.pump();
        await tester.pump();
        await expectPopoverAligned(
          tester,
          popoverName: 'volume',
          anchorFinder: volumeIcon,
          overlayWidth: 1920,
          halfClampWidth: 28.0,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'immediate resize frame clamps quality popover within [8, 1272] with zero single-frame overflow',
      (tester) async {
        final env = await _mountShell(tester, size: const Size(1920, 1080));
        final host = env.backend.surfaceHost as ControlCenterFakeSurfaceHost;
        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: true),
        );
        await tester.pump();

        final qualityPill = find.byKey(const ValueKey<String>('osd-quality-pill'));
        await tester.tap(qualityPill);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        host.emitWindowState(
          env.controller.windowState.copyWith(isFullscreen: false),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 720));
        // Pump ONLY a single frame before the post-frame anchor recompute runs.
        await tester.pump();

        final immediateRect = popoverCardRect(tester, 'quality');
        expect(immediateRect.left, greaterThanOrEqualTo(8.0 - 0.5));
        expect(immediateRect.right, lessThanOrEqualTo(1272.0 + 0.5));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'short window (< 440px height) clamps popover vertically without overflow',
      (tester) async {
        await _mountShell(tester, size: const Size(1280, 720));

        final subtitlePill = find.byKey(const ValueKey<String>('osd-subtitle-pill'));
        await tester.tap(subtitlePill);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        await tester.binding.setSurfaceSize(const Size(1280, 360));
        await tester.pump();
        await tester.pump();

        final cardRect = popoverCardRect(tester, 'tracks');
        expect(cardRect.top, greaterThanOrEqualTo(8.0 - 0.5));
        expect(cardRect.left, greaterThanOrEqualTo(8.0 - 0.5));
        expect(cardRect.right, lessThanOrEqualTo(1272.0 + 0.5));
        expect(tester.takeException(), isNull);
      },
    );
  });
}

void _expectChromeHidden(WidgetTester tester, bool hidden) {
  final osdIgnore = tester.widget<IgnorePointer>(
    find.descendant(
      of: find.byType(PlaybackOsdOverlay),
      matching: find.byType(IgnorePointer),
    ).first,
  );
  final osdOpacity = tester.widget<AnimatedOpacity>(
    find.descendant(
      of: find.byType(PlaybackOsdOverlay),
      matching: find.byType(AnimatedOpacity),
    ).first,
  );
  final titleIgnore = tester.widget<IgnorePointer>(
    find.byKey(const ValueKey<String>('shell-title-bar-hit')),
  );
  final titleOpacity = tester.widget<AnimatedOpacity>(
    find.byKey(const ValueKey<String>('shell-title-bar-opacity')),
  );

  expect(osdIgnore.ignoring, hidden);
  expect(osdOpacity.opacity, hidden ? 0.0 : 1.0);
  expect(titleIgnore.ignoring, hidden);
  expect(titleOpacity.opacity, hidden ? 0.0 : 1.0);
}

Future<({VelaPlayerController controller, _PipTestBackend backend})>
_mountShell(
  WidgetTester tester, {
  required Size size,
  bool longDurationWithPrevEpisode = false,
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));

  final dir = Directory.systemTemp.createTempSync('vela_w2a_osd_pip_');
  addTearDown(() => dir.deleteSync(recursive: true));

  final settings = AppSettingsStore(
    stateFilePath: p.join(dir.path, 'vela_settings.json'),
    persistToDisk: false,
  );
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

  final backend = _PipTestBackend(
    initialDuration: longDurationWithPrevEpisode
        ? const Duration(hours: 1, minutes: 30)
        : const Duration(minutes: 24),
  );
  final provider = _PipMediaProvider(
    playlist: longDurationWithPrevEpisode
        ? const <MediaItem>[_testMediaPrev, _testMedia]
        : const <MediaItem>[_testMedia],
  );
  final controller = VelaPlayerController(
    runtimeConfig: kTestRuntimeConfig,
    playerBackend: backend,
    qualityEngine: ControlCenterFakeQualityEngine(),
    danmakuPipeline: pipeline,
    mediaProvider: provider,
    identityResolver: provider,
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
  await tester.pump(const Duration(milliseconds: 500));

  await tester.runAsync(() => controller.openMediaItem(_testMedia, showToast: false));
  await tester.pump(const Duration(milliseconds: 120));
  return (controller: controller, backend: backend);
}

class _PipTestSurfaceHost extends ControlCenterFakeSurfaceHost {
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

class _PipTestBackend extends ControlCenterFakePlayerBackend {
  _PipTestBackend({required this.initialDuration})
      : _host = _PipTestSurfaceHost();

  final Duration initialDuration;
  final _PipTestSurfaceHost _host;
  final _stateCtrl = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  NativeVideoSurfaceHost get surfaceHost => _host;

  @override
  PlaybackState get currentState => _state;

  @override
  Stream<PlaybackState> get stateStream => _stateCtrl.stream;

  @override
  Future<void> open(MediaOpenRequest request) async {
    _state = PlaybackState(
      status: PlaybackStatus.playing,
      currentUri: request.uri,
      position: const Duration(minutes: 2),
      duration: initialDuration,
      tracks: const <TrackInfo>[
        TrackInfo(
          id: '1',
          type: TrackType.audio,
          title: '日语 2.0',
          language: 'ja',
          isSelected: true,
        ),
        TrackInfo(
          id: '2',
          type: TrackType.subtitle,
          title: '简体中文',
          language: 'zh',
          isSelected: true,
        ),
        TrackInfo(
          id: '3',
          type: TrackType.subtitle,
          title: 'English',
          language: 'en',
        ),
      ],
    );
    _stateCtrl.add(_state);
  }

  @override
  Future<String?> getEngineProperty(String name) async {
    if (name == 'sid') return '2';
    return super.getEngineProperty(name);
  }

  @override
  Future<void> dispose() async {
    await _stateCtrl.close();
    await _host.dispose();
    await super.dispose();
  }
}

class _PipMediaProvider extends ControlCenterFakeMediaProvider {
  _PipMediaProvider({required this.playlist});

  final List<MediaItem> playlist;

  @override
  Future<MediaCatalogPage> browse({
    String? folderId,
    String? cursor,
    int limit = 50,
  }) async => MediaCatalogPage(items: playlist);
}
