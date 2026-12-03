import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/win32_plan_b_surface_host.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/vela_micro_widgets.dart';

import 'control_center_ui_test.dart';

const _gridKey = ValueKey<String>('empty-stage-precision-grid');
const _maskKey = ValueKey<String>('empty-stage-mask');
const _hoverMethod = 'onFileDragStateChanged';
const _filePoint = {'isDragging': true, 'x': 24, 'y': 10.5};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('enter and over decode logical positions; leave resets hover', () async {
    final channel = _IncomingChannel();
    final host = Win32PlanBSurfaceHost(channel: channel);
    addTearDown(host.dispose);
    final state = host.fileDragHoverListenable;

    await channel.send(_hoverMethod, _filePoint);
    expect(state.value.isDragging, isTrue);
    expect(state.value.logicalPosition, const Offset(24, 10.5));
    await channel.send(_hoverMethod, {'isDragging': true, 'x': 42, 'y': 12});
    expect(state.value.logicalPosition, const Offset(42, 12));
    await channel.send(_hoverMethod, {'isDragging': false, 'x': 42, 'y': 12});
    expect(state.value.isDragging, isFalse);
    expect(state.value.logicalPosition, isNull);
  });

  test('malformed drag flags clear hover; invalid coordinates are omitted', () async {
    final channel = _IncomingChannel();
    final host = Win32PlanBSurfaceHost(channel: channel);
    addTearDown(host.dispose);
    final state = host.fileDragHoverListenable;

    for (final point in <Map<String, Object?>>[
      {'x': '12', 'y': 8},
      {'x': 12},
      {'x': -1, 'y': 8},
      {'x': 12, 'y': double.infinity},
      {'x': double.nan, 'y': 8},
    ]) {
      await channel.send(_hoverMethod, _filePoint);
      await channel.send(_hoverMethod, {'isDragging': true, ...point});
      expect(state.value.isDragging, isTrue);
      expect(state.value.logicalPosition, isNull, reason: '');
    }

    for (final payload in <Object?>[
      null,
      'text/plain',
      {'x': 12, 'y': 8},
      {'isDragging': 'true', 'x': 12, 'y': 8},
    ]) {
      await channel.send(_hoverMethod, _filePoint);
      await channel.send(_hoverMethod, payload);
      expect(state.value.isDragging, isFalse, reason: '');
      expect(state.value.logicalPosition, isNull);
    }
  });

  test('empty and populated drop events clear hover before delivery', () async {
    final channel = _IncomingChannel();
    final host = Win32PlanBSurfaceHost(channel: channel);
    addTearDown(host.dispose);
    final state = host.fileDragHoverListenable;
    final deliveries = <List<String>>[];
    final hoverAtDelivery = <bool>[];
    final subscription = host.droppedFilesStream.listen((paths) {
      deliveries.add(paths);
      hoverAtDelivery.add(state.value.isDragging);
    });
    addTearDown(subscription.cancel);

    for (final payload in <Object?>[null, <String>[], ['  ', 1]]) {
      await channel.send(_hoverMethod, _filePoint);
      await channel.send('onFilesDropped', payload);
      expect(state.value.isDragging, isFalse);
    }
    expect(deliveries, isEmpty);

    await channel.send(_hoverMethod, _filePoint);
    await channel.send('onFilesDropped', ['episode 1.mkv', '字幕.ass']);
    expect(deliveries, [['episode 1.mkv', '字幕.ass']]);
    expect(hoverAtDelivery, [false]);
  });

  test('a queued callback after disposal cannot publish hover or paths', () async {
    final channel = _IncomingChannel();
    final host = Win32PlanBSurfaceHost(channel: channel);
    final state = host.fileDragHoverListenable;
    final queuedCallback = channel.handler!;
    var dragEvents = 0;
    final paths = <List<String>>[];
    state.addListener(() => dragEvents++);
    final subscription = host.droppedFilesStream.listen(paths.add);
    addTearDown(subscription.cancel);
    await channel.send(_hoverMethod, _filePoint);
    await host.dispose();
    final eventsBeforeLateCall = dragEvents;
    final stateBeforeLateCall = state.value;

    expect(channel.handler, isNull);
    await queuedCallback(const MethodCall(
      _hoverMethod,
      {'isDragging': true, 'x': 99, 'y': 98},
    ));
    await queuedCallback(const MethodCall('onFilesDropped', ['late.mkv']));
    expect(dragEvents, eventsBeforeLateCall);
    expect(state.value, stateBeforeLateCall);
    expect(paths, isEmpty);
  });

  testWidgets('empty fullscreen offers working exit and close actions', (tester) async {
    final controller = _TitleBarController(
      windowState: const WindowStateSnapshot(isFullscreen: true),
    );
    addTearDown(controller.dispose);
    await _pumpTitleBar(tester, controller);

    final exit = find.byIcon(Icons.fullscreen_exit_rounded);
    final close = find.byIcon(Icons.close);
    expect(exit, findsOneWidget);
    expect(close, findsOneWidget);
    expect(
      tester.widget<VelaTooltip>(find.ancestor(
        of: exit,
        matching: find.byType(VelaTooltip),
      )).message,
      '退出全屏 (F11)',
    );
    expect(find.byIcon(Icons.remove), findsNothing);
    expect(find.byIcon(Icons.crop_square), findsNothing);
    await tester.tap(exit);
    await tester.tap(close);
    expect(controller.fullscreenToggles, 1);
    expect(controller.closes, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('fullscreen playback keeps its own controls; windowed keeps chrome', (tester) async {
    final controller = _TitleBarController(
      windowState: const WindowStateSnapshot(isFullscreen: true),
      mediaVisible: true,
    );
    addTearDown(controller.dispose);
    await _pumpTitleBar(tester, controller);
    expect(find.byIcon(Icons.fullscreen_exit_rounded), findsNothing);
    expect(find.byIcon(Icons.close), findsNothing);
    expect(find.byIcon(Icons.picture_in_picture_alt_rounded), findsOneWidget);

    controller.windowState = const WindowStateSnapshot();
    for (final mediaVisible in [true, false]) {
      controller.mediaVisible = mediaVisible;
      await _pumpTitleBar(tester, controller);
      expect(find.byIcon(Icons.fullscreen_exit_rounded), findsNothing);
      expect(find.byIcon(Icons.remove), findsOneWidget);
      expect(find.byIcon(Icons.crop_square), findsOneWidget);
      expect(find.byIcon(Icons.close), findsOneWidget);
    }
  });

  testWidgets('default precision grid is static and disabled by OLED', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    for (final oled in [false, true]) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(oledPureBlack: oled),
      );
      await _pumpHome(tester, EmptyStageHome(controller: controller), tokens);
      final mask = tester.widget<ColoredBox>(find.byKey(_maskKey));
      expect(mask.color, oled ? Colors.black : const Color(0xFF0D0D0D));
      final grid = find.byKey(_gridKey);
      if (oled) {
        expect(grid, findsNothing);
      } else {
        expect(tester.widget(grid), isA<RepaintBoundary>());
        expect(find.descendant(of: grid, matching: find.byType(CustomPaint)), findsOneWidget);
      }
      await tester.pump();
      expect(tester.binding.transientCallbackCount, 0);
    }
  });

  testWidgets('pure texture disables the grid and preserves the opaque mask', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    for (final oled in [false, true]) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(oledPureBlack: oled),
      );
      final home = EmptyStageHome(
        controller: controller,
        backgroundTexture: HomeBackgroundTexture.pure,
      );
      await _pumpHome(tester, home, tokens);
      expect(find.byKey(_gridKey), findsNothing);
      expect(
        tester.widget<ColoredBox>(find.byKey(_maskKey)).color,
        oled ? Colors.black : const Color(0xFF0D0D0D),
      );
    }
  });

  testWidgets('file hover highlights the home card and clears on leave or non-files', (tester) async {
    final channel = _IncomingChannel();
    final host = Win32PlanBSurfaceHost(channel: channel);
    final controller = _TitleBarController(playerBackend: _BackendWithHost(host));
    addTearDown(host.dispose);
    addTearDown(controller.dispose);
    final tokens = VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);
    await _pumpHome(tester, EmptyStageHome(controller: controller), tokens);

    final hint = find.text('松开立即播放');
    final button = find.widgetWithText(FilledButton, '打开本地视频');
    final recent = find.text('最近观看');
    final recentElement = tester.element(recent);
    expect(hint, findsNothing);
    for (final payload in <Object?>[
      {'isDragging': false, 'x': 15, 'y': 10},
      {'type': 'text/plain', 'x': 15, 'y': 10},
    ]) {
      await channel.send(_hoverMethod, _filePoint);
      await tester.pump();
      expect(hint, findsOneWidget);
      final cardBorder = tester.widgetList<Container>(
        find.ancestor(of: button, matching: find.byType(Container)),
      ).map((widget) => widget.decoration).whereType<BoxDecoration>().first.border as Border;
      expect(cardBorder.top.color, tokens.accentColor);
      expect(
        tester.widget<FilledButton>(button).style!.backgroundColor!.resolve({}),
        tokens.accentColor,
      );

      await channel.send(_hoverMethod, payload);
      await tester.pump();
      expect(hint, findsNothing);
      expect(tester.element(recent), same(recentElement));
    }
    expect(tester.binding.transientCallbackCount, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('empty home source has no legacy blue overrides', () {
    final source = File('lib/src/ui/empty_stage_home.dart').readAsStringSync();
    expect(RegExp('00aeec', caseSensitive: false).allMatches(source), isEmpty);
  });
}

class _IncomingChannel extends MethodChannel {
  _IncomingChannel() : super('test/plan_b_surface');

  Future<dynamic> Function(MethodCall)? handler;

  @override
  void setMethodCallHandler(Future<dynamic> Function(MethodCall)? handler) {
    this.handler = handler;
  }

  Future<void> send(String method, Object? arguments) async {
    await handler!(MethodCall(method, arguments));
  }
}

class _BackendWithHost extends ControlCenterFakePlayerBackend {
  _BackendWithHost(this._testHost);

  final NativeVideoSurfaceHost _testHost;

  @override
  NativeVideoSurfaceHost get surfaceHost => _testHost;
}

class _TitleBarController extends VelaPlayerController {
  _TitleBarController({
    this.windowState = const WindowStateSnapshot(),
    this.mediaVisible = false,
    PlayerBackend? playerBackend,
  }) : super(
         runtimeConfig: kTestRuntimeConfig,
         playerBackend: playerBackend ?? ControlCenterFakePlayerBackend(),
         qualityEngine: ControlCenterFakeQualityEngine(),
         danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
         mediaProvider: ControlCenterFakeMediaProvider(),
         identityResolver: ControlCenterFakeMediaProvider(),
         historyStore: LocalWatchHistoryStore(persistToDisk: false),
       );

  @override
  WindowStateSnapshot windowState;

  @override
  bool mediaVisible;

  int fullscreenToggles = 0;
  int closes = 0;

  @override
  Future<void> toggleFullscreen() async => fullscreenToggles++;

  @override
  Future<void> closeWindow() async => closes++;
}

class _NoUpdates extends ReleaseUpdateChecker {
  @override
  Future<VelaReleaseInfo?> checkForUpdate() async => null;
}

Future<void> _pumpTitleBar(WidgetTester tester, VelaPlayerController controller) async {
  final checker = _NoUpdates();
  addTearDown(checker.close);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: CustomTitleBar(controller: controller, updateChecker: checker),
    ),
  ));
}

Future<void> _pumpHome(
  WidgetTester tester,
  EmptyStageHome home,
  VelaVisualTokens tokens,
) => tester.pumpWidget(MaterialApp(
  home: Scaffold(body: VelaAppearanceScope(tokens: tokens, child: home)),
));
