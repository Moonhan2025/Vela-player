import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_overlay.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_inline_action_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/episode_queue_drawer.dart';
import 'package:vela_desktop/src/ui/media_stats_overlay.dart';
import 'package:vela_desktop/src/ui/playback_end_overlay.dart';
import 'package:vela_desktop/src/ui/playback_osd_overlay.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController;
import 'chromatic_theme_and_motion_integration_test.dart'
    show mountChromaticShell;

const _item = MediaItem(
  id: 'demo',
  providerId: 'fake',
  kind: MediaSourceKind.localFile,
  displayTitle: 'One',
  locator: 'one.mkv',
);
Finder _key(String key) => find.byKey(ValueKey(key));
Finder _in(Finder panel, Finder match) =>
    find.descendant(of: panel, matching: match);

void _contrast(
  Color foreground,
  Color background,
  double minimum,
  Object label,
) {
  final ink = Color.alphaBlend(foreground, background);
  expect(
    wcagContrastRatio(ink.toARGB32(), background.toARGB32()),
    greaterThanOrEqualTo(minimum),
    reason: '$label: $ink on $background',
  );
}

// Resolve the actual inherited text and icon styles, including the unstyled
// aspect heading. Compose nested chip and row fills over the video surface.
void _checkPanel(
  WidgetTester tester,
  Finder root,
  VelaVisualTokens tokens,
  List<String> labels,
) {
  expect(tokens.isLight, isFalse, reason: 'playback surfaces must lock dark');
  final panel = tester.element(root);
  final frame = tester.widget<Container>(
    find
        .descendant(of: root, matching: find.byType(Container), matchRoot: true)
        .first,
  );
  final surface = (frame.decoration! as BoxDecoration).color!;
  expect(surface, tokens.overlaySurfaceColor);
  expect(surface.toARGB32() & 0xffffff, isNot(0xffffff));
  final base = Color.alphaBlend(surface, Colors.white);
  expect(base.computeLuminance(), lessThan(.08));
  for (final label in labels) {
    expect(_in(root, find.text(label)), findsWidgets, reason: label);
  }
  Color background(Element element) {
    final fills = <Color>[];
    element.visitAncestorElements((parent) {
      if (parent == panel || parent.widget == frame) return false;
      final w = parent.widget;
      if (w is FilledButton) {
        fills.add(w.style!.backgroundColor!.resolve({})!);
      } else if (w is ChoiceChip) {
        fills.add((w.selected ? w.selectedColor : w.backgroundColor)!);
      } else if (w is Container && w.decoration is BoxDecoration) {
        final color = (w.decoration! as BoxDecoration).color;
        if (color != null) fills.add(color);
      }
      return true;
    });
    return fills.reversed.fold(
      base,
      (under, over) => Color.alphaBlend(over, under),
    );
  }

  final texts = _in(root, find.byType(Text)).evaluate();
  expect(texts, isNotEmpty);
  for (final element in texts) {
    final widget = element.widget as Text;
    final color = DefaultTextStyle.of(element).style.merge(widget.style).color!;
    _contrast(color, background(element), 4.5, widget.data ?? 'text');
  }
  for (final element in _in(root, find.byType(Icon)).evaluate()) {
    final icon = element.widget as Icon;
    final ink = icon.color ?? IconTheme.of(element).color!;
    _contrast(ink, background(element), 3, icon.icon ?? 'icon');
  }
  for (final element in _in(root, find.byType(ChoiceChip)).evaluate()) {
    final chip = element.widget as ChoiceChip;
    final target = find.byWidget(chip);
    final ink = tester.widget<Ink>(_in(target, find.byType(Ink)));
    final painted = (ink.decoration! as ShapeDecoration).color!;
    expect(painted, chip.selected ? chip.selectedColor : chip.backgroundColor);
    final fill = Color.alphaBlend(painted, base);
    expect(fill.computeLuminance(), lessThan(.15));
    if (chip.selected) _contrast(chip.checkmarkColor!, fill, 3, 'checkmark');
  }
  for (final element in _in(root, find.byType(Slider)).evaluate()) {
    final slider = element.widget as Slider;
    final theme = SliderTheme.of(element);
    final active = slider.activeColor ?? theme.activeTrackColor!;
    _contrast(active, base, 3, 'slider');
  }
}

VelaVisualTokens _darkTokensFor(VelaVisualTokens light) => VelaVisualTokens(
  accentArgb: light.accentArgb,
  accentSoftArgb: light.accentSoftArgb,
  stageMaskArgb: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).stageMaskArgb,
  surfaceArgb: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).surfaceArgb,
  insetSurfaceArgb: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).insetSurfaceArgb,
  hairlineBorderArgb: VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).hairlineBorderArgb,
  oledPureBlack: false,
  reduceMotion: light.reduceMotion,
  qualityTier: light.qualityTier,
);

void main() {
  testWidgets(
    'open speed card survives live theme/accent changes and stays darkroom',
    (tester) async {
      final app = await mountChromaticShell(tester);
      await tester.runAsync(
        () => app.player.openMediaItem(_item, showToast: false),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 110));
      await tester.pump(const Duration(milliseconds: 150));
      final osd = find.byType(PlaybackOsdOverlay);
      final state = tester.state(osd);
      await tester.tap(_key('osd-speed-pill'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      for (final prefs in [
        const AppearancePreferences(
          surfaceTheme: VelaSurfaceTheme.chromaticDark,
        ),
        const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.oledBlack),
        for (final accent in VelaAccentPalette.values)
          AppearancePreferences(
            surfaceTheme: VelaSurfaceTheme.chromaticLight,
            accent: accent,
          ),
      ]) {
        await tester.runAsync(() => app.store.update(prefs));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.state(osd), same(state));
        final tokens = VelaAppearanceScope.of(tester.element(osd));
        expect(tokens.isLight, isFalse);
        expect(
          tokens.oledPureBlack,
          prefs.surfaceTheme == VelaSurfaceTheme.oledBlack,
        );
        expect(tokens.accentArgb, prefs.accent.primaryArgb);
        _checkPanel(tester, _key('popover-speed'), tokens, [
          '倍速',
          '观影辅助 · 睡眠定时',
        ]);

        // Unified dark glass danmaku capsule & restrained send button.
        final capsule = tester.widget<Container>(
          _key('osd-danmaku-capsule-surface'),
        );
        final capsuleBox = capsule.decoration! as BoxDecoration;
        expect(capsuleBox.color, const Color(0x5212151E));
        expect(capsuleBox.border!.top.color, const Color(0x1FFFFFFF));

        final sendBox =
            tester
                    .widget<AnimatedContainer>(
                      _in(
                        _key('osd-danmaku-send-button'),
                        find.byType(AnimatedContainer),
                      ),
                    )
                    .decoration!
                as BoxDecoration;
        expect(sendBox.color, tokens.accentColor.withValues(alpha: 0.22));
        expect(sendBox.color!.a, lessThan(0.5));
        expect(
          sendBox.border!.top.color,
          tokens.accentColor.withValues(alpha: 0.42),
        );
        final sendLabel = tester.widget<Text>(
          _in(_key('osd-danmaku-send-button'), find.text('发送')),
        );
        final sendBg = Color.alphaBlend(
          sendBox.color!,
          Color.alphaBlend(const Color(0x5212151E), Colors.black),
        );
        _contrast(sendLabel.style!.color!, sendBg, 4.5, 'send-${prefs.accent}');
      }

      // Typing into the danmaku capsule elevates send tint while staying restrained.
      await tester.enterText(
        _in(_key('osd-danmaku-capsule-surface'), find.byType(TextField)),
        '前方高能',
      );
      await tester.pump();
      final activeTokens = VelaAppearanceScope.of(tester.element(osd));
      final typedBox =
          tester
                  .widget<AnimatedContainer>(
                    _in(
                      _key('osd-danmaku-send-button'),
                      find.byType(AnimatedContainer),
                    ),
                  )
                  .decoration!
              as BoxDecoration;
      expect(typedBox.color, activeTokens.accentColor.withValues(alpha: 0.34));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets(
    'standalone playback overlays lock darkroom even under light scope',
    (tester) async {
      final player = createControlCenterTestController();
      addTearDown(player.dispose);
      final lightTokens = VelaVisualTokens.fromPreferences(
        const AppearancePreferences(
          surfaceTheme: VelaSurfaceTheme.chromaticLight,
        ),
      );
      final darkTokens = _darkTokensFor(lightTokens);
      final fps = ValueNotifier(60.0);
      addTearDown(fps.dispose);
      Future<void> mount(Widget child) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: VelaAppearanceScope(
              tokens: lightTokens,
              child: Scaffold(body: Center(child: child)),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
      }

      await mount(
        DanmakuInlineActionBar(
          timestamp: Duration.zero,
          sourceLabel: 'Local',
          onBlockKeyword: () {},
          onBlockSimilar: () {},
          onCopy: () {},
        ),
      );
      _checkPanel(tester, _key('danmaku-inline-action-bar'), darkTokens, [
        '屏蔽词',
        '屏蔽相似',
        '复制',
      ]);
      var exits = 0;
      await mount(
        PlaybackEndOverlay(
          currentTitle: 'One',
          onReplay: () {},
          onOpenQueue: () {},
          onHome: () => exits++,
        ),
      );
      _checkPanel(tester, _key('playback-end-overlay'), darkTokens, [
        '本集播放结束',
        'One',
        '退出播放',
      ]);
      expect(find.text('回主页'), findsNothing);
      expect(_in(_key('end-home'), find.byIcon(Icons.arrow_back_rounded)), findsOneWidget);
      await tester.tap(_key('end-home'));
      expect(exits, 1);
      await mount(
        MediaStatsOverlay(
          controller: player,
          mode: MediaStatsOverlayMode.pinned,
          uiFpsListenable: fps,
          onClose: () {},
        ),
      );
      for (final (index, label) in ['文件名', '播放进度', '置信度'].indexed) {
        await tester.tap(_key('media-stats-tab-$index'));
        await tester.pump();
        _checkPanel(tester, _key('media-stats-overlay'), darkTokens, [label]);
      }

      // Workspace CustomTitleBar (!playing) stays light under light scope.
      await mount(CustomTitleBar(controller: player));
      final idleScrim = tester.widget<DecoratedBox>(
        _key('custom-title-bar-scrim'),
      );
      final idleBox = idleScrim.decoration as BoxDecoration;
      expect(idleBox.gradient, isNull);
      expect(idleBox.color, lightTokens.canvasColor);
      final idleClose = tester.widget<Icon>(
        _in(find.byType(CustomTitleBar), find.byIcon(Icons.close)),
      );
      expect(idleClose.color, lightTokens.textPrimaryColor);

      // Workspace DanmakuSearchDialog (!mediaVisible) stays light under light scope.
      await mount(
        DanmakuSearchDialog(controller: player, initialKeyword: 'One'),
      );
      expect(
        VelaAppearanceScope.of(
          tester.element(find.byType(DanmakuSearchDialog)),
        ).isLight,
        isTrue,
      );

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    },
  );

  for (final theme in VelaSurfaceTheme.values) {
    testWidgets('playback chrome and every popover lock darkroom for ${theme.name}', (
      tester,
    ) async {
      final app = await mountChromaticShell(tester);
      await tester.runAsync(() async {
        await app.store.update(AppearancePreferences(surfaceTheme: theme));
        await app.player.openMediaItem(_item, showToast: false);
      });
      app.player.playbackQueueCoordinator.setQueue(
        PlaybackQueue(
          currentIndex: 0,
          entries: [
            for (final season in [1, 0])
              PlaybackQueueEntry(
                item: _item,
                logicalEpisodeKey: LogicalEpisodeKey('demo', 'S${season}E1'),
                seasonNumber: season,
                episodeNumber: 1,
                episodeDisplayTitle: 'One',
                isNonMainFeatureOverride: season == 0,
              ),
          ],
        ),
        _item.locator,
      );
      Future<void> settle() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
      }

      await settle();
      await settle();
      final osd = find.byType(PlaybackOsdOverlay);
      final tokens = VelaAppearanceScope.of(tester.element(osd));
      expect(tokens.isLight, isFalse);
      expect(tokens.oledPureBlack, theme == VelaSurfaceTheme.oledBlack);
      expect(Theme.of(tester.element(osd)).brightness, Brightness.dark);

      // Top playback title bar always locks to darkroom gradient & white chrome.
      final title = find.byType(CustomTitleBar);
      expect(_in(title, find.byTooltip('退出播放')), findsOneWidget);
      expect(find.byTooltip('返回主页'), findsNothing);
      for (final icon in [
        Icons.picture_in_picture_alt_rounded,
        Icons.photo_camera_outlined,
        Icons.remove,
        Icons.crop_square,
        Icons.close,
      ]) {
        final glyph = _in(title, find.byIcon(icon));
        final hit = tester.getRect(
          find.ancestor(of: glyph, matching: find.byType(GestureDetector)).first,
        );
        expect(hit.size, const Size(46, 32));
        expect(hit.top, tester.getTopLeft(title).dy);
        expect(tester.getCenter(glyph), hit.center);
      }
      for (final label in ['画中画', '截图 (F12)']) {
        expect(find.byTooltip(label), findsNothing);
        expect(_in(title, find.bySemanticsLabel(label)), findsOneWidget);
      }
      final scrim = tester.widget<DecoratedBox>(_key('custom-title-bar-scrim'));
      final gradient = (scrim.decoration as BoxDecoration).gradient!;
      final heading = tester.widget<Text>(_in(title, find.text('One')));
      expect(gradient.colors.every((c) => c.a == 0.0), isTrue);
      expect(heading.style!.shadows, isNotEmpty);
      expect(heading.style!.color, tokens.playbackForeground);
      final headerBase = Color.alphaBlend(gradient.colors.first, Colors.black);
      _contrast(heading.style!.color!, headerBase, 4.5, 'episode');
      for (final icon in tester.widgetList<Icon>(
        _in(title, find.byType(Icon)),
      )) {
        expect(icon.color, tokens.playbackForeground);
        _contrast(icon.color!, headerBase, 3, icon.icon!);
      }

      // Bottom OSD scrim always uses dark cinema gradient (never milky white).
      final bar = tester
          .widgetList<Container>(_in(osd, find.byType(Container)))
          .map((e) => e.decoration)
          .whereType<BoxDecoration>()
          .map((e) => e.gradient)
          .whereType<LinearGradient>()
          .first;
      expect(bar.colors, const [
        Color(0x00000000),
        Color(0x26000000),
        Color(0x4A000000),
      ]);
      final bottom = Color.alphaBlend(bar.colors.last, Colors.black);
      for (final icon in tester.widgetList<Icon>(_in(osd, find.byType(Icon)))) {
        if (icon.icon != null) _contrast(icon.color!, bottom, 3, icon.icon!);
      }
      final clock = _in(osd, find.textContaining(RegExp(r'\d+:\d+ / ')));
      _contrast(tester.widget<Text>(clock).style!.color!, bottom, 4.5, 'time');

      // Danmaku toggles share unified dark glass pill language.
      final toggleBox =
          tester
                  .widget<AnimatedContainer>(
                    _in(
                      _key('osd-danmaku-toggle'),
                      find.byType(AnimatedContainer),
                    ),
                  )
                  .decoration!
              as BoxDecoration;
      expect(toggleBox.color, tokens.accentColor.withValues(alpha: 0.20));
      final settingsBox =
          tester
                  .widget<AnimatedContainer>(
                    _in(
                      _key('osd-danmaku-settings'),
                      find.byType(AnimatedContainer),
                    ),
                  )
                  .decoration!
              as BoxDecoration;
      expect(settingsBox.color, const Color(0x5212151E));
      expect(settingsBox.border!.top.color, const Color(0x1FFFFFFF));

      Future<void> open(
        String name,
        Finder trigger,
        List<String> labels,
      ) async {
        await tester.tap(trigger);
        await settle();
        _checkPanel(tester, _key('popover-$name'), tokens, labels);
      }

      await open('danmaku', find.byIcon(Icons.tune_rounded), [
        '弹幕样式与过滤',
        '去重强度',
        '滚动',
        '固定',
        '彩色',
        '高级',
        '标准',
        '弹幕字号',
      ]);
      final advanced = _in(_key('popover-danmaku'), find.text('高级设置'));
      await tester.ensureVisible(advanced);
      await tester.tap(advanced);
      await settle();
      _checkPanel(tester, _key('popover-danmaku'), tokens, [
        '更多弹幕设置',
        '弹幕字体',
        '描边类型',
      ]);
      await open('sendStyle', find.byIcon(Icons.format_color_text), [
        '字号',
        '模式',
        '颜色',
      ]);
      await open('speed', _key('osd-speed-pill'), [
        '倍速',
        '观影辅助 · 睡眠定时',
        '1.0x',
      ]);
      expect(_in(_key('popover-speed'), find.byType(ChoiceChip)), findsWidgets);
      await open('tracks', _key('osd-subtitle-pill'), [
        '音轨',
        '字幕',
        '副字幕',
        '关闭字幕',
        '外挂字幕',
      ]);
      await open('aspect', find.byIcon(Icons.aspect_ratio_rounded), [
        '画面比例',
        for (final preset in VideoAspectPreset.values) preset.displayLabel,
      ]);
      await open('quality', _key('osd-quality-pill'), ['画质', '画质设置']);
      await tester.tapAt(const Offset(50, 120));
      await settle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(180, 180));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(
        tester.getCenter(find.byIcon(Icons.volume_up_rounded)),
      );
      await settle();
      _checkPanel(tester, _key('popover-volume'), tokens, []);
      expect(_key('osd-volume-slider'), findsOneWidget);
      await mouse.moveTo(const Offset(180, 180));
      await settle();
      await tester.tap(_key('osd-episode-queue'));
      await settle();
      expect(find.byType(EpisodeQueueDrawer), findsOneWidget);
      _checkPanel(tester, _key('episode-queue-drawer'), tokens, [
        '第一季',
        '特典',
        '正在播放',
      ]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets(
    'toast & danmaku search lock darkroom in playback while overlays stay light',
    (tester) async {
      final app = await mountChromaticShell(tester);
      const lightPrefs = AppearancePreferences(
        surfaceTheme: VelaSurfaceTheme.chromaticLight,
        accent: VelaAccentPalette.emeraldMint,
      );
      await tester.runAsync(() => app.store.update(lightPrefs));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      VelaVisualTokens scopeOf(Type type) =>
          VelaAppearanceScope.of(tester.element(find.byType(type)));

      // Workspace (!mediaVisible): toast follows global light theme.
      expect(app.player.mediaVisible, isFalse);
      expect(scopeOf(VelaLeftSlideToast).isLight, isTrue);

      // Standalone DanmakuSearchDialog in workspace context stays light.
      await tester.runAsync(
        () => app.player.openMediaItem(_item, showToast: false),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump(const Duration(milliseconds: 260));
      expect(app.player.mediaVisible, isTrue);

      // Playback (mediaVisible): toast and DanmakuSearchDialog lock darkroom.
      expect(scopeOf(VelaLeftSlideToast).isLight, isFalse);
      expect(
        scopeOf(VelaLeftSlideToast).accentArgb,
        lightPrefs.accent.primaryArgb,
      );

      app.player.openManualDanmakuSearch();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));
      expect(scopeOf(DanmakuSearchDialog).isLight, isFalse);
      expect(
        scopeOf(DanmakuSearchDialog).accentArgb,
        lightPrefs.accent.primaryArgb,
      );
      Navigator.of(tester.element(find.byType(DanmakuSearchDialog))).pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 240));

      // CommandPaletteOverlay and ControlCenterOverlay stay light even in playback!
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(scopeOf(CommandPaletteOverlay).isLight, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();

      await tester.tap(_key('osd-settings'));
      await tester.pump();
      expect(scopeOf(ControlCenterOverlay).isLight, isTrue);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    },
  );
}
