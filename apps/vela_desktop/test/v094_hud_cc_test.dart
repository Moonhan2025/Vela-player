import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/app/shortcut_coordinator.dart';
import 'package:vela_desktop/src/app/vela_player_controller.dart';
import 'package:vela_desktop/src/media/local_file_media_source_provider.dart';
import 'package:vela_desktop/src/playback/thumbnail_preview_service.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';

import 'control_center_ui_test.dart';

const _duration = Duration(minutes: 1);
const _op = MediaChapter(
  index: 0,
  title: 'Opening',
  start: Duration.zero,
  end: Duration(seconds: 10),
  kind: ChapterSegmentKind.opening,
);

void main() {
  testWidgets('600 px control center keeps recording Esc inside the pane',
      (tester) async {
    final controller = createControlCenterTestController();
    final shortcuts = ShortcutCoordinator();
    final appearance = AppearanceStore();
    addTearDown(controller.dispose);
    addTearDown(shortcuts.dispose);
    addTearDown(appearance.dispose);
    var closes = 0;
    await tester.binding.setSurfaceSize(const Size(600, 560));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_host(_center(
      controller,
      () => closes++,
      shortcuts: shortcuts,
      appearance: appearance,
    )));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('control-center-nav-shortcuts')));
    await tester.pumpAndSettle();
    final slot = find.byKey(
      const ValueKey((ShortcutAction.togglePlayPause, false)),
    );
    await tester.ensureVisible(slot);
    await tester.tap(slot);
    await tester.pumpAndSettle();
    expect(find.text('清除绑定'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('清除绑定'), findsNothing);
    expect(closes, 0);
    expect(tester.takeException(), isNull);
    tester.widget<OutlinedButton>(slot).onPressed!();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('清除绑定'), findsNothing);
    expect(closes, 0);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closes, 1);

    await tester.tap(find.byKey(const ValueKey('control-center-nav-appearance')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('appearance updates the control center surface, border and accent',
      (tester) async {
    final settings = AppSettingsStore(persistToDisk: false);
    addTearDown(settings.dispose);
    await tester.runAsync(() => settings.load());
    final controller = createControlCenterTestController(settingsStore: settings);
    final directory = Directory.systemTemp.createTempSync('vela-hud-cc-');
    final appearance = AppearanceStore(directory: directory);
    addTearDown(() => directory.delete(recursive: true));
    addTearDown(appearance.dispose);
    addTearDown(controller.dispose);
    await tester.pumpWidget(_host(_center(controller, () {}, appearance: appearance)));
    await tester.pumpAndSettle();

    Material surface() => tester.widget<Material>(
      find.byWidgetPredicate((widget) => widget is Material && widget.elevation == 24),
    );
    Icon playbackIcon() => tester.widget<Icon>(
      find.descendant(
        of: find.byKey(const ValueKey('control-center-nav-playback')),
        matching: find.byType(Icon),
      ),
    );
    expect(surface().color, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).surfaceColor);
    expect(playbackIcon().color, VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).accentColor);
    expect(find.byKey(const ValueKey('control-center-nav-shortcuts')), findsOneWidget);

    const preferences = AppearancePreferences(
      accent: VelaAccentPalette.skyCyan,
      oledPureBlack: true,
      reduceMotion: true,
    );
    await tester.runAsync(() => appearance.update(preferences));
    // Runtime low-memory mode controls motion, independently of legacy prefs.
    await tester.runAsync(() => controller.setLowMemoryMode(true));
    await tester.pump();
    expect(surface().color, appearance.tokens.stageMaskColor);
    expect(playbackIcon().color, Color(appearance.tokens.accentArgb));
    expect(appearance.tokens.overlayBorder, Border.all(color: const Color(0x66FFFFFF)));
    expect(find.ancestor(
      of: find.byKey(const ValueKey('control-center-nav-playback')),
      matching: find.byWidgetPredicate((widget) => widget is DecoratedBox &&
          widget.position == DecorationPosition.foreground &&
          widget.decoration is BoxDecoration &&
          (widget.decoration as BoxDecoration).border == appearance.tokens.overlayBorder),
    ), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('control-center-nav-appearance')));
    await tester.pump();
    final pane = find.byType(AppearanceSettingsPane);
    expect(pane, findsOneWidget);
    final origin = tester.getTopLeft(pane);
    double opacity() => tester.widget<Opacity>(
      find.ancestor(of: pane, matching: find.byType(Opacity)).first,
    ).opacity;
    // Reduced motion cuts directly to the selected pane.
    expect(opacity(), 1);
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getTopLeft(pane), origin);
    expect(opacity(), 1);
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getTopLeft(pane), origin);
    expect(opacity(), 1);
  });

  testWidgets('playback switches and danmaku safe margin update preferences',
      (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(_host(_center(controller, () {})));
    await tester.pumpAndSettle();

    for (final (page, key) in [
      ('playback', 'playback-auto-skip-op-ed-switch'),
      ('video', 'playback-screenshot-subtitles-switch'),
    ]) {
      await tester.tap(find.byKey(ValueKey('control-center-nav-$page')));
      await tester.pumpAndSettle();
      final toggle = find.byKey(ValueKey(key));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
    }
    final prefs = controller.playbackPreferencesNotifier.value;
    expect(prefs.autoSkipOpEd, isTrue);
    expect(prefs.screenshotIncludeSubtitles, isFalse);

    await tester.tap(find.byKey(const ValueKey('control-center-nav-danmaku')));
    await tester.pumpAndSettle();
    final margin = find.byKey(const ValueKey('danmaku-bottom-safe-margin-slider'));
    await tester.ensureVisible(margin);
    final slider = tester.widget<Slider>(margin);
    expect(slider.min, 0);
    expect(slider.max, 240);
    slider.onChanged!(120);
    await tester.pump();
    expect(controller.danmakuFilterConfig.bottomSafeMarginPx, 120);
    expect(find.text('120 px'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('control-center-nav-appearance')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('纯黑'));
    await tester.tap(find.text('纯黑'));
    await tester.pumpAndSettle();
    expect(
      find.byWidgetPredicate((widget) =>
          widget is Material && widget.elevation == 24 &&
          widget.color == const Color(0xFF000000)),
      findsOneWidget,
    );
  });

  testWidgets('invalid chapter positions and zero duration produce no marks',
      (tester) async {
    final controller = _HudController();
    addTearDown(controller.dispose);
    await _pumpHud(tester, controller);
    final seekbar = find.byKey(const ValueKey('osd-seekbar'));
    final paint = find.descendant(of: seekbar, matching: find.byType(CustomPaint));
    void expectMarks(int count) {
      final painter = tester.widget<CustomPaint>(paint).painter!;
      final size = tester.getSize(paint);
      expect(
        (Canvas canvas) => painter.paint(canvas, size),
        paintsExactlyCountTimes(#drawLine, count),
      );
    }

    expectMarks(0);
    controller.chapters.value = const [
      MediaChapter(index: 1, title: 'Negative', start: Duration(seconds: -1)),
      _op,
      MediaChapter(index: 2, title: 'Part B', start: Duration(seconds: 30)),
      MediaChapter(index: 3, title: 'End', start: _duration),
      MediaChapter(index: 4, title: 'Beyond', start: Duration(seconds: 61)),
    ];
    await tester.pump();
    expectMarks(1);
    controller.position.value = const PlaybackState(status: PlaybackStatus.playing);
    await tester.pump();
    expectMarks(0);
  });

  for (final withThumbnail in [false, true]) {
    testWidgets('long hover chapter fits with thumbnail = $withThumbnail',
        (tester) async {
      final controller = _HudController();
      addTearDown(controller.dispose);
      await _pumpHud(
        tester,
        controller,
        thumbnailService: withThumbnail ? _Thumbnail() : null,
      );
      final seekbar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
      final cursor = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await cursor.addPointer(location: Offset.zero);
      addTearDown(cursor.removePointer);
      await tester.runAsync(() async {
        await cursor.moveTo(seekbar.centerRight - const Offset(3, 0));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      final longTitle = 'OP ${'章节标题' * 60}';
      controller.chapters.value = [
        MediaChapter(
          index: 0,
          title: longTitle,
          start: Duration.zero,
          end: _duration,
        ),
      ];
      await tester.pump();
      final title = find.text(longTitle);
      expect(title, findsOneWidget);
      expect(tester.widget<Text>(title).maxLines, 1);
      expect(tester.widget<Text>(title).overflow, TextOverflow.ellipsis);
      expect(tester.getSize(title).width, lessThanOrEqualTo(168));
      expect(tester.getTopRight(title).dx, lessThanOrEqualTo(seekbar.right));
      expect(find.byKey(const ValueKey('seekbar-thumbnail-preview-card')),
          withThumbnail ? findsOneWidget : findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'thumbnail card shows Opening and Ending titles and only time for A Part and B Part',
    (tester) async {
      final controller = _HudController();
      addTearDown(controller.dispose);
      controller.chapters.value = parseMpvChapterList(
        '[{"title":"Opening","time":0},{"title":"A Part","time":15},'
        '{"title":"B Part","time":30},{"title":"Ending","time":45}]',
        mediaDuration: _duration,
      );
      await _pumpHud(tester, controller, thumbnailService: _Thumbnail());

      final seekbar = tester.getRect(find.byKey(const ValueKey('osd-seekbar')));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      final card = find.byKey(const ValueKey('seekbar-thumbnail-preview-card'));
      final timeCodes = ['00:05', '00:20', '00:35', '00:50'];
      final titles = ['Opening', 'A Part', 'B Part', 'Ending'];
      for (var index = 0; index < titles.length; index++) {
        await tester.runAsync(() async {
          await mouse.moveTo(
            Offset(
              seekbar.left + seekbar.width * (5 + 15 * index) / 60,
              seekbar.center.dy,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 30));
        });
        await tester.pump();
        expect(
          find.descendant(of: card, matching: find.text(timeCodes[index])),
          findsOneWidget,
        );
        expect(
          find.descendant(of: card, matching: find.text(titles[index])),
          index == 0 || index == 3 ? findsOneWidget : findsNothing,
        );
      }
    },
  );

  testWidgets('600 px title bar keeps chapter skip beside PiP and outside the HUD',
      (tester) async {
    final controller = _HudController();
    addTearDown(controller.dispose);
    await tester.binding.setSurfaceSize(const Size(600, 480));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final focus = FocusNode();
    addTearDown(focus.dispose);
    await tester.pumpWidget(_host(Stack(
      fit: StackFit.expand,
      children: [
        PlaybackOsdOverlay(
          controller: controller,
          visible: false,
          danmakuFocusNode: focus,
          onUserInteraction: () {},
          onLockAutoHideChanged: (_) {},
        ),
        Positioned(top: 0, left: 0, right: 0, child: CustomTitleBar(controller: controller)),
      ],
    )));
    await tester.pumpAndSettle();
    final seekbar = find.byKey(const ValueKey('osd-seekbar'));
    final previousSeekbar = tester.widget(seekbar);
    final label = find.text('跳过片头');
    const suggestion = ChapterSkipSuggestion(
      chapter: _op,
      targetPosition: Duration(seconds: 10),
    );

    expect(label, findsNothing);
    controller.suggestions.value = suggestion;
    await tester.pump();
    expect(tester.widget(seekbar), same(previousSeekbar));
    expect(label.hitTestable(), findsOneWidget);
    final capsule = find.ancestor(of: label, matching: find.byType(TextButton));
    final pip = find.byIcon(Icons.picture_in_picture_alt_rounded);
    expect(tester.getRect(capsule).right, tester.getCenter(pip).dx - 23);
    expect(tester.getSize(capsule).height, inInclusiveRange(28.0, 30.0));
    expect(tester.takeException(), isNull);
    await tester.tap(label);
    await tester.pump();
    expect(controller.skips, 1);
    expect(label, findsNothing);

    controller.suggestions.value = const ChapterSkipSuggestion(
      chapter: MediaChapter(
        index: 2,
        title: 'Ending',
        start: Duration(seconds: 50),
        end: _duration,
        kind: ChapterSegmentKind.ending,
      ),
      targetPosition: _duration,
    );
    await tester.pump();
    expect(find.text('跳过片尾').hitTestable(), findsOneWidget);
    await tester.tap(
      find.text('跳过片尾'),
      buttons: kSecondaryMouseButton,
      kind: ui.PointerDeviceKind.mouse,
    );
    await tester.pump();
    expect(controller.dismissals, 1);
    expect(find.text('跳过片尾'), findsNothing);

    controller.hasMedia = false;
    controller.suggestions.value = suggestion;
    await tester.pump();
    expect(label, findsNothing);
  });
}

Widget _host(Widget child) => MaterialApp(home: Scaffold(body: child));

ControlCenterOverlay _center(
  VelaPlayerController controller,
  VoidCallback close, {
  ShortcutCoordinator? shortcuts,
  AppearanceStore? appearance,
}) =>
    ControlCenterOverlay(
      controller: controller,
      enhancementStatus: controller.enhancementStatus,
      shortcutCoordinator: shortcuts,
      appearanceStore: appearance,
      onClose: close,
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnhancementEnabled: (_) async {},
      onSelectEnhancementPreset: (_) async {},
      onRefreshPreflight: () async {},
    );

Future<void> _pumpHud(
  WidgetTester tester,
  _HudController controller, {
  bool visible = true,
  ThumbnailPreviewService? thumbnailService,
}) async {
  final focus = FocusNode();
  addTearDown(focus.dispose);
  await tester.pumpWidget(_host(PlaybackOsdOverlay(
    controller: controller,
    visible: visible,
    danmakuFocusNode: focus,
    onUserInteraction: () {},
    onLockAutoHideChanged: (_) {},
    thumbnailService: thumbnailService,
  )));
  await tester.pumpAndSettle();
}

class _HudController extends VelaPlayerController {
  _HudController()
    : super(
        runtimeConfig: kTestRuntimeConfig,
        playerBackend: ControlCenterFakePlayerBackend(),
        qualityEngine: ControlCenterFakeQualityEngine(),
        danmakuPipeline: ControlCenterFakeDanmakuPipeline(),
        mediaProvider: ControlCenterFakeMediaProvider(),
        identityResolver: ControlCenterFakeMediaProvider(),
        historyStore: LocalWatchHistoryStore(persistToDisk: false),
      );

  final chapters = ValueNotifier<List<MediaChapter>>([]);
  final suggestions = ValueNotifier<ChapterSkipSuggestion?>(null);
  final position = ValueNotifier(
    const PlaybackState(status: PlaybackStatus.playing, duration: _duration),
  );
  bool hasMedia = true;
  int skips = 0;
  int dismissals = 0;

  @override
  bool get mediaVisible => hasMedia;

  @override
  ValueListenable<List<MediaChapter>> get chaptersListenable => chapters;

  @override
  ValueListenable<ChapterSkipSuggestion?> get skipSuggestionListenable => suggestions;

  @override
  ValueListenable<PlaybackState> get playbackPositionListenable => position;

  @override
  Future<void> skipCurrentChapterSegment() async {
    skips++;
    suggestions.value = null;
  }

  @override
  void dismissCurrentSkipSuggestion() {
    dismissals++;
    suggestions.value = null;
  }

  @override
  void dispose() {
    chapters.dispose();
    suggestions.dispose();
    position.dispose();
    super.dispose();
  }
}

class _Thumbnail implements ThumbnailPreviewService {
  @override
  Future<void> setMediaSource(String? locator, {Duration? duration}) async {}

  @override
  Future<ThumbnailPreviewResult?> requestThumbnail(
    Duration position, {
    bool exact = true,
    int? bucketStepSeconds,
    bool immediate = false,
  }) async => ThumbnailPreviewResult(
    bucketSeconds: position.inSeconds,
    width: 1,
    height: 1,
    rgbaBytes: Uint8List.fromList([0, 0, 0, 255]),
  );

  @override
  void cancelPending() {}

  @override
  Future<void> dispose() async {}
}
