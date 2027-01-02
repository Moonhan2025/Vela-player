import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/config/index.dart' show AppearanceStore;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/chromatic_mist_background.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/danmaku_search_dialog.dart';
import 'package:vela_desktop/src/ui/home_landing_slot.dart';
import 'package:vela_desktop/src/ui/motion/vela_matched_poster_flight.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';
import 'package:vela_desktop/src/ui/motion/vela_spring_motion.dart';
import 'package:vela_desktop/src/ui/vela_overlay_transition.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/models.dart';
import 'package:vela_desktop/src/ui/workspace/stream_workspace/view.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';
import 'package:vela_desktop/src/ui/workspace/workspace_transition.dart';

import '../../control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;
import 'chromatic_theme_and_motion_integration_test.dart' show mountChromaticShell;

final _search = find.byKey(const ValueKey('control-center-search'));
final _mark = find.byKey(const ValueKey('control-center-search-highlight'));

Future<void> _open(
  WidgetTester tester, {
  ControlCenterSection section = ControlCenterSection.playback,
  AppearanceStore? store,
  ThemeData? rootTheme,
  VoidCallback? close,
}) async {
  final controller = createControlCenterTestController();
  final status = ValueNotifier(testEnhancementStatus());
  addTearDown(controller.dispose);
  addTearDown(status.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: rootTheme,
      home: Scaffold(
        body: ControlCenterOverlay(
          controller: controller,
          enhancementStatus: status,
          initialSection: section,
          appearanceStore: store,
          onClose: close ?? () {},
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
}

Future<void> _query(WidgetTester tester, String query) async {
  await tester.tap(find.bySemanticsLabel('搜索设置'));
  await tester.pumpAndSettle();
  await tester.enterText(_search, query);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, String label) async {
  final target = find.text(label);
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  // The injected store was loaded outside the fake clock.
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pump();
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a stationary mouse keeps the OLED choice legible across a light theme change', (t) async {
    await t.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await _open(t, section: ControlCenterSection.appearance, rootTheme: velaDesktopTheme());
    await _tap(t, '浅色');
    final label = find.text('纯黑');
    await t.ensureVisible(label);
    await t.pumpAndSettle();
    final point = t.getCenter(label);
    final mouse = await t.createGesture(kind: ui.PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(point);
    await t.pumpAndSettle();
    expect(VelaAppearanceScope.of(t.element(label)).isLight, isTrue);

    // Sample the actual glyphs and padding after ink compositing, not the TextStyle.
    Future<double> contrast(String phase) async {
      final box = t.renderObject<RenderBox>(label);
      RenderObject ancestor = box.parent!;
      while (!ancestor.isRepaintBoundary) {
        ancestor = ancestor.parent!;
      }
      final layer = ancestor.debugLayer! as OffsetLayer;
      final origin = box.localToGlobal(Offset.zero, ancestor: ancestor);
      final rect = (origin & box.size).inflate(3);
      final result = await t.runAsync(() async {
        final image = await layer.toImage(rect);
        try {
          final data = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
          int rgb(int x, int y) =>
              0xff000000 | (data.getUint32((y * image.width + x) * 4) >> 8);
          final bg = rgb(1, image.height ~/ 2);
          var ratio = 1.0;
          for (var y = 3; y < image.height - 3; y++) {
            for (var x = 3; x < image.width - 3; x++) {
              final value = wcagContrastRatio(rgb(x, y), bg);
              if (value > ratio) ratio = value;
            }
          }
          debugPrint('OLED $phase bg=${bg.toRadixString(16)} ratio=$ratio');
          return ratio;
        } finally {
          image.dispose();
        }
      });
      return result!;
    }

    await mouse.down(point);
    await t.pump(const Duration(milliseconds: 100));
    await mouse.up();
    await t.pump();
    final initial = await contrast('first');
    await t.pumpAndSettle();
    expect(t.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '纯黑')).selected, isTrue);
    final selected = await contrast('selected');
    await t.pump(const Duration(seconds: 8));
    final stationary = await contrast('stationary');
    await mouse.moveTo(Offset.zero);
    await t.pumpAndSettle();
    final away = await contrast('away');
    await mouse.moveTo(point);
    await t.pumpAndSettle();
    final reentered = await contrast('reentered');
    expect([initial, selected, stationary, away, reentered], everyElement(greaterThanOrEqualTo(4.5)));
  });

  testWidgets('light control center renders readable chips, switches and reset icons', (
    tester,
  ) async {
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearPlatformBrightnessTestValue);
    platform.platformBrightnessTestValue = Brightness.light;
    await _open(tester, section: ControlCenterSection.appearance, rootTheme: velaDesktopTheme());
    await _tap(tester, '浅色');
    final tokens = VelaAppearanceScope.of(tester.element(find.text('跟随系统')));
    expect(tokens.isLight, isTrue);
    expect(tokens.canvasColor, const Color(0xFFF7F8FA));
    expect(tokens.surfaceColor, const Color(0xFFFFFFFF));

    // Verify clean spatial hierarchy: single outer shadow, pure white left nav,
    // macOS light grey #F2F3F6 right pane, and pure white group cards on it.
    final overlayRoot = find.byKey(const ValueKey('control-center-overlay'));
    final leftNav = find
        .ancestor(
          of: find.byKey(const ValueKey('control-center-nav-header-drag')),
          matching: find.byType(Container),
        )
        .first;
    expect(tester.widget<Container>(leftNav).color, tokens.surfaceColor);
    final outerShell = find.descendant(
      of: overlayRoot,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).borderRadius == BorderRadius.circular(18),
      ),
    );
    expect(
      (tester.widget<Container>(outerShell.first).decoration! as BoxDecoration).boxShadow,
      isNotEmpty,
    );
    final rightPane = find.descendant(
      of: overlayRoot,
      matching: find.byWidgetPredicate(
        (w) =>
            w is Container &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).borderRadius == VelaVisualTokensFlutterX.cardRadius &&
            (w.decoration! as BoxDecoration).color == tokens.insetSurfaceColor,
      ),
    );
    expect(rightPane, findsOneWidget);
    expect(
      (tester.widget<Container>(rightPane).decoration! as BoxDecoration).boxShadow,
      isNull,
    );
    final appearanceCard = find
        .ancestor(of: find.text('表面主题'), matching: find.byType(ControlCenterCard))
        .first;
    final cardBox = tester.widget<Container>(
      find.descendant(of: appearanceCard, matching: find.byType(Container)).first,
    ).decoration! as BoxDecoration;
    expect(cardBox.color, tokens.surfaceColor);

    // Selected accent swatch uses subtle outer tint/ring instead of thick black border.
    final selectedSwatch = tester.widget<ChoiceChip>(
      find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is Semantics && w.properties.label == VelaAccentPalette.sakuraPink.displayLabel,
        ),
        matching: find.byType(ChoiceChip),
      ),
    );
    expect(selectedSwatch.selected, isTrue);
    expect(selectedSwatch.side?.color, Color(VelaAccentPalette.sakuraPink.lightSubtleBorderArgb));
    expect(selectedSwatch.side?.color, isNot(tokens.textPrimaryColor));
    expect(selectedSwatch.side?.width, lessThan(2));

    for (final label in ['深色', '浅色', '纯黑']) {
      expect(find.text(label), findsOneWidget);
    }
    for (final old in ['黑苹果', '白苹果', 'OLED 纯黑模式']) {
      expect(find.textContaining(old), findsNothing);
    }
    for (final alias in ['深色', '浅色', '纯黑', 'OLED', '亮色', '暗色']) {
      final match = searchControlCenter(alias).first;
      expect(match.section, ControlCenterSection.appearance);
      expect(match.target, '表面主题');
    }

    void contrast(Color foreground, Color background, double minimum) {
      final ink = Color.alphaBlend(foreground, background);
      expect(wcagContrastRatio(ink.toARGB32(), background.toARGB32()),
          greaterThanOrEqualTo(minimum));
    }

    // All 6 accents stay WCAG AA >= 4.5:1 across light surfaces and CTAs.
    for (final palette in VelaAccentPalette.values) {
      final paletteTokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(
          surfaceTheme: VelaSurfaceTheme.chromaticLight,
          accent: palette,
        ),
      );
      contrast(paletteTokens.onActionAccentColor, paletteTokens.actionAccentColor, 4.5);
      contrast(paletteTokens.accentTextColor, paletteTokens.accentSelectedBgColor, 4.5);
      contrast(paletteTokens.accentTextColor, paletteTokens.surfaceColor, 4.5);
      contrast(paletteTokens.accentTextColor, paletteTokens.canvasColor, 4.5);
    }

    void checkChip(Finder chip, bool selected, Color surface) {
      final raw = find.descendant(of: chip, matching: find.byType(RawChip));
      expect(tester.widget<RawChip>(raw).selected, selected);
      final ink = find.descendant(of: chip, matching: find.byType(Ink));
      final fill = (tester.widget<Ink>(ink).decoration! as ShapeDecoration).color!;
      final background = Color.alphaBlend(fill, surface);
      expect(background.computeLuminance(), greaterThan(.65));
      final text = find.descendant(of: chip, matching: find.byType(RichText));
      contrast(tester.widget<RichText>(text).text.style!.color!, background, 4.5);
    }

    for (final label in ['深色', '浅色', '纯黑']) {
      final chip = find.widgetWithText(ChoiceChip, label);
      expect(tester.widget<ChoiceChip>(chip).showCheckmark, isFalse);
      checkChip(chip, label == '浅色', tokens.surfaceColor);
    }
    for (final enabled in [false, true]) {
      if (enabled) await _tap(tester, '跟随系统');
      final row = find.widgetWithText(ControlCenterSwitchRow, '跟随系统');
      final spring = find.descendant(of: row, matching: find.byType(VelaSpringSwitchThumb));
      final thumb = tester.widget<VelaSpringSwitchThumb>(spring);
      expect(thumb.value, enabled);
      final track = find.ancestor(of: spring, matching: find.byType(DecoratedBox)).first;
      final box = tester.widget<DecoratedBox>(track).decoration as BoxDecoration;
      final ball = (thumb.child! as Container).decoration! as BoxDecoration;
      expect(box.color, enabled ? tokens.actionAccentColor : tokens.controlHoverFillColor);
      expect(ball.color, tokens.surfaceColor);
      expect(ball.border, isNull);
      expect(ball.boxShadow, isNotEmpty);
      if (enabled) {
        expect((box.border! as Border).top.color, tokens.actionAccentColor);
        contrast(ball.color!, box.color!, 3);
      } else {
        expect(box.border, isNull);
      }
    }

    Future<void> navigate(String section) async {
      final nav = find.byKey(ValueKey('control-center-nav-$section'));
      await tester.ensureVisible(nav);
      await tester.tap(nav);
      await tester.pumpAndSettle();
      expect(Theme.of(tester.element(find.byKey(ValueKey('control-center-content-$section'))))
          .brightness, Brightness.light);
    }

    await navigate('audio');
    final limits = find.widgetWithText(VelaSettingRow, '音量上限');
    final choices = find.descendant(of: limits, matching: find.byType(ChoiceChip));
    final states = <bool>{};
    for (final choice in tester.widgetList<ChoiceChip>(choices)) {
      states.add(choice.selected);
      checkChip(find.byWidget(choice), choice.selected, tokens.cardSurfaceColor);
    }
    expect(states, {true, false});
    await navigate('shortcuts');
    final resets = find.byIcon(Icons.restart_alt);
    expect(resets, findsWidgets);
    for (final icon in resets.evaluate()) {
      contrast(IconTheme.of(icon).color!, tokens.cardSurfaceColor, 3);
    }
    await navigate('danmaku');
    final regex = find.widgetWithText(FilterChip, '正则');
    await tester.ensureVisible(regex);
    await tester.pumpAndSettle();
    checkChip(regex, false, tokens.cardSurfaceColor);
    await tester.tap(regex);
    await tester.pumpAndSettle();
    checkChip(regex, true, tokens.cardSurfaceColor);
    for (final section in ControlCenterSection.values) {
      await navigate(section.name);
      final panel = find.byKey(ValueKey('control-center-content-${section.name}'));
      final buttons = find.descendant(of: panel, matching: find.byWidgetPredicate(
        (w) => w is IconButton && w.onPressed != null ||
            w is TextButton && w.enabled || w is OutlinedButton && w.enabled,
      ));
      for (final element in buttons.evaluate()) {
        final button = find.byElementPredicate((e) => identical(e, element));
        for (final icon in find.descendant(of: button, matching: find.byType(Icon)).evaluate()) {
          final color = (icon.widget as Icon).color ?? IconTheme.of(icon).color!;
          contrast(color, tokens.surfaceColor, 3);
        }
        for (final label in find.descendant(of: button, matching: find.byType(Text)).evaluate()) {
          final color = (label.widget as Text).style?.color ?? DefaultTextStyle.of(label).style.color!;
          contrast(color, tokens.surfaceColor, 4.5);
        }
      }
    }
    await _tap(tester, '更新日志');
    final markers = find.descendant(of: find.byType(Dialog), matching: find.byIcon(Icons.circle));
    expect(markers, findsWidgets);
    for (final marker in tester.widgetList<Icon>(markers)) {
      contrast(marker.color!, tokens.surfaceColor, 3);
    }
    final entries = find.descendant(of: find.byType(Dialog), matching: find.byType(Scrollable));
    for (final label in find.descendant(of: entries, matching: find.byType(Text)).evaluate()) {
      final color = (label.widget as Text).style?.color ?? DefaultTextStyle.of(label).style.color!;
      contrast(color, tokens.surfaceColor, 4.5);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shell chrome and embedded discovery leave the full mist visible', (tester) async {
    final app = await mountChromaticShell(tester);
    for (final layout in [WorkspaceNavLayout.topBar, WorkspaceNavLayout.sidebar]) {
      await tester.runAsync(() => app.store.setNavLayout(layout));
      await tester.pumpAndSettle();
      final chrome = find.byType(WorkspaceNavigationChrome);
      expect(tester.widget<WorkspaceNavigationChrome>(chrome).layout, layout);
      final mist = find.byType(ChromaticMistBackground);
      expect(find.descendant(of: chrome, matching: mist), findsNothing);
      expect(tester.getRect(mist), tester.getRect(chrome));
      tester.widget<WorkspaceNavigationChrome>(chrome).onTabSelected(WorkspaceTab.discovery);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('empty-stage-mask')), findsNothing);
      expect(find.byKey(const ValueKey('workspace-discovery-slot-placeholder')), findsOneWidget);
      expect(tester.getRect(mist), tester.getRect(chrome));
      final workspace = find.byKey(const ValueKey('stream-workspace-discovery'));
      expect(tester.widget<StreamWorkspace>(workspace).embedded, isTrue);
      final material = find.descendant(of: workspace, matching: find.byType(Material)).first;
      expect(tester.widget<Material>(material).color!.a, 0);
      final inset = find.ancestor(of: workspace, matching: find.byType(Padding)).first;
      expect(tester.widget<Padding>(inset).child, same(tester.widget(workspace)));
      expect(tester.getRect(workspace).left, tester.getRect(mist).left);
      expect(tester.getSize(workspace).width, tester.getSize(mist).width);
      expect(tester.widget<StreamWorkspace>(workspace).leftSafeInset,
          layout == WorkspaceNavLayout.sidebar ? WorkspaceSidebar.barWidth : 0);
      tester.widget<WorkspaceNavigationChrome>(chrome).onTabSelected(WorkspaceTab.home);
      await tester.pumpAndSettle();
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('online sources use the host canvas only when embedded', (tester) async {
    for (final embedded in [true, false]) {
      await tester.pumpWidget(MaterialApp(home: StreamWorkspace(
        embedded: embedded,
        initialDestination: StreamWorkspaceDestination.rules,
        topSafeInset: embedded ? 0 : WorkspaceWindowChromeStrip.barHeight,
      )));
      final root = find.byType(StreamWorkspace);
      final tokens = VelaAppearanceScope.of(tester.element(root));
      final material = find.descendant(of: root, matching: find.byType(Material)).first;
      expect(tester.widget<Material>(material).color,
          embedded ? tokens.canvasColor.withValues(alpha: 0) : tokens.stageMaskColor);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('reduce motion search operates the live home motion policy', (tester) async {
    final app = await mountChromaticShell(tester);
    void check(bool reduced) {
      final home = tester.element(find.byType(HomeLandingSlot));
      expect(app.player.runtimePreferencesListenable.value.effectiveReduceMotion, reduced);
      expect(VelaAppearanceScope.of(home).reduceMotion, reduced);
      final policy = VelaMotionPolicy.of(home);
      expect(policy.allowMatchedFlight, !reduced);
      final flight = VelaPosterFlightScope.of(home);
      final generation = flight.captureSource(workKey: 'motion', sourceContext: home);
      expect(generation, reduced ? equals(0) : greaterThan(0));
      flight.cancelActiveFlight();
      expect(policy.allowFirstScreenStagger, !reduced);
      expect(policy.allowSmoothWheel, !reduced);
      expect(policy.themeDuration == Duration.zero, reduced);
      expect(app.store.preferences.reduceMotion, isFalse);
    }
    check(false);
    await tester.tap(find.byKey(const ValueKey('workspace-top-bar-settings-button')));
    await tester.pumpAndSettle();
    await _query(tester, '减少动态效果');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('低内存模式'))), isTrue);
    await _tap(tester, '低内存模式');
    check(true);
    await _tap(tester, '减弱动画');
    check(false);
    await tester.tap(find.byKey(const ValueKey('control-center-nav-appearance')));
    await tester.pumpAndSettle();
    await _query(tester, '减少动态效果');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('减弱动画'))), isTrue);
    await _tap(tester, '减弱动画');
    check(true);
    await _tap(tester, '减弱动画');
    check(false);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 3));
  });

  const items = [
    '续播回退',
    '允许双开',
    '视觉画质档位',
    '硬件解码',
    '启用 NVIDIA AI 增强',
    '多声道下混补偿',
    '默认字幕语言',
    '不透明度',
    '长按临时倍速',
    '使用备用封面来源',
    '自定义代理',
    '接收实验性版本',
    '第三方许可',
  ];
  test('all thirteen sections expose individual searchable settings', () {
    expect(items.length, ControlCenterSection.values.length);
    for (final (index, section) in ControlCenterSection.values.indexed) {
      expect(searchControlCenter(section.label).first.section, section);
      final match = searchControlCenter(items[index]).first;
      expect(match.section, section);
      expect(match.target, items[index]);
    }
    expect(searchControlCenter('  HwDec ').first.target, '硬件解码');
    expect(searchControlCenter('硬解').first.section, ControlCenterSection.video);
    expect(searchControlCenter('精密微纹').first.target, '主页背景纹理');
    expect(searchControlCenter('不存在的设置'), isEmpty);
  });

  testWidgets('a submitted setting in each section is visibly marked in the incoming panel', (
    tester,
  ) async {
    await _open(tester);
    for (final (index, section) in ControlCenterSection.values.indexed) {
      final item = items[index];
      await _query(tester, item);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final panel = find.byKey(ValueKey('control-center-content-${section.name}'));
      final label = find.descendant(of: panel, matching: find.text(item));
      expect(label, findsOneWidget, reason: item);
      expect(_mark, findsOneWidget, reason: item);
      final center = tester.getCenter(label);
      expect(tester.getRect(panel).contains(center), isTrue, reason: item);
      expect(tester.getRect(_mark).contains(center), isTrue, reason: item);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shared dropdown uses a spring popover and light status tones pass AA', (
    tester,
  ) async {
    final tokens = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticLight),
    );
    for (final seed in [
      kControlCenterDanger,
      kControlCenterWarning,
      for (final palette in VelaAccentPalette.values) Color(palette.primaryArgb),
    ]) {
      final colors = tokens.statusColors(seed);
      expect(
        wcagContrastRatio(colors.fg.toARGB32(), colors.bg.toARGB32()),
        greaterThanOrEqualTo(4.5),
      );
    }
    int? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: VelaAppearanceScope(
            tokens: tokens,
            child: ControlCenterDropdown<int>(
              value: 1,
              items: const [ControlCenterOption(1, '默认'), ControlCenterOption(2, '自定义')],
              onChanged: (value) => selected = value,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('默认'));
    await tester.pumpAndSettle();
    expect(find.byType(VelaAnchoredSpringPopover), findsOneWidget);
    expect(tester.widget<Text>(find.text('自定义')).style!.color, tokens.textPrimaryColor);
    await tester.tap(find.text('自定义'));
    await tester.pumpAndSettle();
    expect(selected, 2);
    expect(find.byType(VelaAnchoredSpringPopover), findsNothing);
  });

  testWidgets('results preview, enter, scroll and highlight the matching label', (
    tester,
  ) async {
    await _open(tester);
    expect(find.byType(WorkspacePill), findsOneWidget);
    expect(find.byType(VelaSmoothWheelScroll), findsOneWidget);
    expect(find.byType(VelaSpringSwitchThumb), findsWidgets);
    final wheel = tester.widget<VelaSmoothWheelScroll>(find.byType(VelaSmoothWheelScroll));
    expect(wheel.controller.positions, hasLength(1));
    await _query(tester, '不存在的设置');
    expect(find.text('没有匹配的设置'), findsOneWidget);
    await tester.enterText(_search, '极简');
    await tester.pump();
    expect(find.text('极简模式隐藏顶栏'), findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    expect(find.byType(AppearanceSettingsPane), findsOneWidget);
    expect(_mark, findsOneWidget);
    final label = find.text('极简模式隐藏顶栏');
    expect(tester.getRect(_mark).contains(tester.getCenter(label)), isTrue);
    expect(label.hitTestable(), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(_mark, findsNothing);
    await _query(tester, '硬解');
    await tester.tap(find.byKey(const ValueKey('control-center-nav-video')));
    await tester.pumpAndSettle();
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('硬件解码'))), isTrue);
    await _query(tester, '回退');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    expect(tester.getRect(_mark).contains(tester.getCenter(find.text('续播回退'))), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Esc cancels recording before a nonempty search, then returns focus', (
    tester,
  ) async {
    var closed = 0;
    await _open(tester, section: ControlCenterSection.shortcuts, close: () => closed++);
    await _query(tester, '滚轮');
    final slot = find.byKey(ValueKey((ShortcutAction.values.first, false)));
    await tester.ensureVisible(slot);
    await tester.tap(slot);
    await tester.pumpAndSettle();
    expect(find.textContaining('Esc 取消'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.textContaining('Esc 取消'), findsNothing);
    expect(tester.widget<TextField>(_search).controller!.text, '滚轮');
    expect(closed, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    expect(closed, 0);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'control-center-overlay');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closed, 1);
  });

  testWidgets('IME keeps focus and query until composition ends, including empty search', (
    tester,
  ) async {
    var closed = 0;
    await _open(tester, close: () => closed++);
    await _query(tester, 'dan');
    final field = tester.widget<TextField>(_search);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'dan',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(field.focusNode!.hasFocus, isTrue);
    expect(field.controller!.text, 'dan');
    expect(_search, findsOneWidget);
    expect(closed, 0);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '弹', selection: TextSelection.collapsed(offset: 1)),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    expect(field.controller!.text, isEmpty);
    await _query(tester, '');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_search, findsNothing);
    expect(closed, 0);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(closed, 1);
  });

  testWidgets(
    'surface, follow and tier persist, live system brightness never replaces the explicit theme',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('vela-appearance-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = AppearanceStore(directory: dir);
      addTearDown(store.dispose);
      await tester.runAsync(
        () => store.update(
          const AppearancePreferences(
            accent: VelaAccentPalette.emeraldMint,
            navLayout: WorkspaceNavLayout.topBar,
          ),
        ),
      );
      final platform = tester.binding.platformDispatcher;
      addTearDown(platform.clearPlatformBrightnessTestValue);
      platform.platformBrightnessTestValue = Brightness.dark;
      await _open(tester, store: store, section: ControlCenterSection.appearance);
      VelaVisualTokens tokens() => VelaAppearanceScope.of(tester.element(find.text('跟随系统')));
      expect(find.byType(VelaDarkroomOverride), findsNothing);
      await _tap(tester, '浅色');
      expect(tokens().isLight, isTrue);
      await _tap(tester, '跟随系统');
      expect(tokens().isLight, isFalse);
      expect(store.preferences.surfaceTheme, VelaSurfaceTheme.chromaticLight);
      expect(store.preferences.followSystemBrightness, isTrue);
      for (final (label, tier) in [
        ('影院', VisualQualityTier.cinema),
        ('轻快', VisualQualityTier.lite),
        ('均衡', VisualQualityTier.balanced),
      ]) {
        await _tap(tester, label);
        expect(tokens().qualityTier, tier);
      }
      final before = store.preferences;
      platform.platformBrightnessTestValue = Brightness.light;
      await tester.pumpAndSettle();
      expect(tokens().isLight, isTrue);
      expect(identical(store.preferences, before), isTrue);
      await _tap(tester, '纯黑');
      expect(tokens().oledPureBlack, isTrue);
      expect(tokens().isLight, isFalse);
      await _tap(tester, '轻快');
      expect(find.text('减少动态效果'), findsNothing);
      expect(tokens().reduceMotion, isFalse);
      expect(store.preferences.accent, VelaAccentPalette.emeraldMint);
      expect(store.preferences.navLayout, WorkspaceNavLayout.topBar);

      // Let the file I/O futures from the widget's fake clock drain in order.
      final saved = AppearanceStore(directory: dir);
      addTearDown(saved.dispose);
      var loaded = false;
      final load = saved.load().then((_) => loaded = true);
      for (var i = 0; i < 200 && !loaded; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
        await tester.pump();
      }
      expect(loaded, isTrue);
      await load;
      expect(saved.preferences, store.preferences);
      expect(saved.preferences.surfaceTheme, VelaSurfaceTheme.oledBlack);
      expect(saved.preferences.qualityTier, VisualQualityTier.lite);
    },
  );

  testWidgets('danmaku route follows darkroom and starts its spring on pop', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final tokens = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticLight),
    );
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    for (final playing in [false, true]) {
      final route = showDialog<void>(
        context: tester.element(find.byType(Scaffold)),
        builder: (_) => VelaAppearanceScope(
          tokens: tokens,
          child: VelaDarkroomOverride(
            active: playing,
            child: DanmakuSearchDialog(controller: controller, initialKeyword: ''),
          ),
        ),
      );
      await tester.pump();
      final animation = tester.state<VelaOverlayTransitionState>(
        find.byType(VelaOverlayTransition),
      );
      expect(animation.isAnimating, isTrue);
      await tester.pumpAndSettle();
      expect(animation.isAnimating, isFalse);
      final title = tester.element(find.text('搜索并绑定弹幕'));
      final local = VelaAppearanceScope.of(title);
      expect(local.isLight, !playing);
      expect((title.widget as Text).style!.color, local.textPrimaryColor);
      expect(Theme.of(title).brightness, playing ? Brightness.dark : Brightness.light);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pump();
      expect(animation.isAnimating, isTrue);
      await tester.pumpAndSettle();
      await route;
      expect(find.byType(DanmakuSearchDialog), findsNothing);
    }
  });

  testWidgets('playing toast inherits darkroom while the palette stays global', (
    tester,
  ) async {
    for (final theme in VelaSurfaceTheme.values) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme),
      );
      for (final playing in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: VelaAppearanceScope(
                tokens: tokens,
                child: Stack(
                  children: [
                    CommandPaletteOverlay(
                      entries: const [],
                      onSelected: (_) {},
                      onClose: () {},
                    ),
                    Positioned(
                      top: 10,
                      left: 10,
                      child: VelaDarkroomOverride(
                        active: playing,
                        child: const VelaLeftSlideToast(
                          toast: VelaToastMessage(id: 1, title: '已暂停'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        final toast = tester.element(find.text('已暂停'));
        final local = VelaAppearanceScope.of(toast);
        expect(local.isLight, tokens.isLight && !playing);
        expect(local.oledPureBlack, tokens.oledPureBlack);
        expect((toast.widget as Text).style!.color, local.textPrimaryColor);
        final field = tester.widget<TextField>(find.byType(TextField));
        expect(field.style!.color, tokens.textPrimaryColor);
        expect(VelaAppearanceScope.of(tester.element(find.byType(TextField))), tokens);
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('interruptible spring and reduced opacity exit settle without stale layers', (
    tester,
  ) async {
    final key = GlobalKey<VelaOverlayTransitionState>();
    Future<void> show(bool visible, {bool reduced = false}) => tester.pumpWidget(
      VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(AppearancePreferences(reduceMotion: reduced)),
        child: VelaOverlayTransition(
          key: key,
          visible: visible,
          reduceMotionDuration: const Duration(seconds: 1),
          child: const SizedBox.square(dimension: 50),
        ),
      ),
    );
    await show(true);
    expect(tester.widget<ScaleTransition>(find.byType(ScaleTransition)).scale.value, .955);
    await tester.pump(const Duration(milliseconds: 40));
    expect(key.currentState!.isAnimating, isTrue);
    await show(false);
    await tester.pump(const Duration(milliseconds: 25));
    await show(true);
    await tester.pumpAndSettle();
    expect(key.currentState!.isAnimating, isFalse);
    expect(tester.widget<ScaleTransition>(find.byType(ScaleTransition)).scale.value, 1);
    await show(false, reduced: true);
    expect(find.byType(ScaleTransition), findsNothing);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump();
    expect(key.currentState!.isAnimating, isFalse);
    expect(find.byType(FadeTransition), findsNothing);
  });

  for (final theme in [VelaSurfaceTheme.chromaticLight, VelaSurfaceTheme.chromaticDark]) {
    testWidgets('$theme playback dropdown rows align with switches without double padding', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      final status = ValueNotifier(testEnhancementStatus());
      addTearDown(controller.dispose);
      addTearDown(status.dispose);
      await tester.runAsync(
        () => controller.setPlaybackPreferences(
          controller.playbackPreferencesNotifier.value.copyWith(
            autoResumeLastPosition: true,
            resumeRewindSeconds: 5,
          ),
        ),
      );
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(surfaceTheme: theme),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: ControlCenterOverlay(
                controller: controller,
                enhancementStatus: status,
                initialSection: ControlCenterSection.playback,
                onClose: () {},
                onImportRuntime: () async {},
                onRemoveRuntime: () async {},
                onSetEnhancementEnabled: (_) async {},
                onSelectEnhancementPreset: (_) async {},
                onRefreshPreflight: () async {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final switchLabel = find.text('自动续播上次位置');
      final card = find
          .ancestor(of: switchLabel, matching: find.byType(ControlCenterGroupedCard))
          .first;
      final cardRect = tester.getRect(card);
      final switchDx = tester.getTopLeft(switchLabel).dx;
      expect(switchDx - cardRect.left, inInclusiveRange(15.5, 17.5));

      final isDropdown = find.byWidgetPredicate((w) => w is ControlCenterDropdown);
      for (final label in ['续播回退', '多版本选源']) {
        final text = find.descendant(of: card, matching: find.text(label));
        expect(text, findsOneWidget);
        expect(tester.getTopLeft(text).dx, closeTo(switchDx, 0.5));
        final row = find.ancestor(of: text, matching: find.byType(VelaSettingRow)).first;
        final dropdown = find.descendant(of: row, matching: isDropdown).first;
        expect(cardRect.right - tester.getRect(dropdown).right, inInclusiveRange(15.5, 17.5));
      }

      // Expand custom rewind and confirm 回退秒数 aligns with switch label & dropdown edge.
      final rewindRow = find.ancestor(
        of: find.text('续播回退'),
        matching: find.byType(VelaSettingRow),
      ).first;
      final rewindRight = tester
          .getRect(find.descendant(of: rewindRow, matching: isDropdown).first)
          .right;
      await tester.tap(
        find.descendant(of: rewindRow, matching: isDropdown).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('自定义').last);
      await tester.pumpAndSettle();

      final customLabel = find.descendant(of: card, matching: find.text('回退秒数'));
      expect(customLabel, findsOneWidget);
      expect(tester.getTopLeft(customLabel).dx, closeTo(switchDx, 0.5));
      final customRow = find.ancestor(of: customLabel, matching: find.byType(VelaSettingRow)).first;
      final field = find.descendant(of: customRow, matching: find.byType(ControlCenterTextField)).first;
      expect(tester.getRect(field).right, closeTo(rewindRight, 0.5));
      expect(cardRect.right - tester.getRect(field).right, inInclusiveRange(15.5, 17.5));

      // Verify Audio and Video panes do NOT get double horizontal padding.
      await tester.tap(find.byKey(const ValueKey('control-center-nav-audio')));
      await tester.pumpAndSettle();
      final audioLabel = find.text('默认音轨语言');
      await tester.ensureVisible(audioLabel);
      await tester.pumpAndSettle();
      final audioCard = find
          .ancestor(of: audioLabel, matching: find.byType(ControlCenterGroupedCard))
          .first;
      expect(tester.getTopLeft(audioLabel).dx - tester.getRect(audioCard).left, inInclusiveRange(15.5, 17.5));

      await tester.tap(find.byKey(const ValueKey('control-center-nav-video')));
      await tester.pumpAndSettle();
      final videoSwitch = find.text('硬件解码');
      await tester.ensureVisible(videoSwitch);
      await tester.pumpAndSettle();
      final videoCard = find
          .ancestor(of: videoSwitch, matching: find.byType(ControlCenterGroupedCard))
          .first;
      final videoSwitchDx = tester.getTopLeft(videoSwitch).dx;
      for (final label in ['解码器', '默认视频画面比例']) {
        final target = find.descendant(of: videoCard, matching: find.text(label));
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(target).dx, closeTo(videoSwitchDx, 0.5));
      }
    });
  }

  testWidgets('B7 light hierarchy and explicit non-dark controls under dark root theme', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final light = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticLight),
    );
    final dark = VelaVisualTokens.fromPreferences(
      const AppearancePreferences(surfaceTheme: VelaSurfaceTheme.chromaticDark),
    );

    // 1. WorkspaceSidebar: light uses insetSurfaceColor, dark keeps sidebarSurfaceColor.
    for (final (tokens, expectedBg) in [
      (light, light.insetSurfaceColor),
      (dark, dark.sidebarSurfaceColor),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: velaDesktopTheme(),
          home: VelaAppearanceScope(
            tokens: tokens,
            child: Scaffold(
              body: WorkspaceSidebar(
                activeTab: WorkspaceTab.home,
                onTabSelected: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sidebarContainer = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey<String>('workspace-sidebar')),
              matching: find.byType(Container),
            )
            .first,
      );
      expect(
        (sidebarContainer.decoration! as BoxDecoration).color,
        expectedBg,
      );
    }

    // 2. SourceTabStrip 4 ChoiceChips in StreamWorkspace avoid dark root theme fill.
    await tester.pumpWidget(
      MaterialApp(
        theme: velaDesktopTheme(),
        home: VelaAppearanceScope(
          tokens: light,
          child: const Scaffold(
            body: StreamWorkspace(
              embedded: true,
              initialDestination: StreamWorkspaceDestination.rules,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    for (final tab in ['local', 'discover', 'installed', 'manage']) {
      final chipFinder = find.byKey(ValueKey<String>('stream-sources-tab-$tab'));
      final chip = tester.widget<ChoiceChip>(chipFinder);
      expect(Theme.of(tester.element(chipFinder)).canvasColor, Colors.transparent);
      expect(chip.color, isNotNull);
      expect(chip.color!.resolve(const <WidgetState>{}), Colors.transparent);
      expect(
        chip.color!.resolve(const <WidgetState>{WidgetState.selected}),
        Colors.transparent,
      );
      expect(
        chip.color!.resolve(const <WidgetState>{WidgetState.hovered}),
        light.controlHoverFillColor,
      );
      expect(chip.surfaceTintColor, Colors.transparent);
      expect(chip.shadowColor, Colors.transparent);
      expect(chip.elevation, 0);
      expect(chip.pressElevation, 0);
      if (chip.selected) {
        expect(chip.labelStyle?.color, light.accentTextColor);
      }
    }

    // 3. DiscoveryFilterDialog DropdownButtonFormField uses light elevated surface.
    await tester.pumpWidget(
      MaterialApp(
        theme: velaDesktopTheme(),
        home: VelaAppearanceScope(
          tokens: light,
          child: const Scaffold(body: DiscoveryFilterDialog()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final dropdown = tester.widget<DropdownButtonFormField<String>>(
      find.byType(DropdownButtonFormField<String>),
    );
    final fieldState = tester.state(find.byType(DropdownButtonFormField<String>));
    final innerButton = tester.widget<DropdownButton<String>>(
      find.descendant(
        of: find.byWidget(fieldState.widget),
        matching: find.byType(DropdownButton<String>),
      ),
    );
    expect(dropdown, isNotNull);
    expect(innerButton.dropdownColor, light.elevatedSurfaceColor);
    expect(innerButton.style?.color, light.textPrimaryColor);
    expect(innerButton.iconEnabledColor, light.textSecondaryColor);
  });
}
