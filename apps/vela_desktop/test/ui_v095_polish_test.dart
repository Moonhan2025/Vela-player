import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderShaderMask;
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/app/release_update_check.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/custom_title_bar.dart';
import 'package:vela_desktop/src/ui/danmaku_canvas_overlay.dart';
import 'package:vela_desktop/src/ui/empty_stage_home.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';

import 'control_center_ui_test.dart';

void main() {
  testWidgets('playback settings use plain labels at 600 px', (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Center(child: SizedBox(
        width: 430,
        child: PlaybackSettingsPane(controller: controller),
      ))),
    ));

    expect(find.text('解码器'), findsOneWidget);
    expect(find.byWidgetPredicate(
      (widget) => widget is InputDecorator &&
          widget.decoration.border is OutlineInputBorder,
    ), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('danmaku controls follow mint and gold at 600 px', (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    final pane = DanmakuSettingsPane(controller: controller);
    for (final accent in [VelaAccentPalette.emeraldMint, VelaAccentPalette.amberGold]) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(accent: accent),
      );
      await tester.pumpWidget(MaterialApp(
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Scaffold(body: Center(child: SizedBox(width: 430, child: pane))),
        ),
      ));
      final slider = find.byKey(const ValueKey('danmaku-opacity-slider'));
      final sliderContext = tester.element(slider);
      expect(SliderTheme.of(sliderContext).thumbColor, tokens.accentColor);
      final toggle = tester.widget<Switch>(
        find.descendant(
          of: find.byKey(const ValueKey('danmaku-visible-switch')),
          matching: find.byType(Switch),
        ),
      );
      // ignore: deprecated_member_use
      expect(toggle.activeThumbColor, tokens.accentColor);
      final script = tester.widget<SegmentedButton<DanmakuScriptMode>>(
        find.byType(SegmentedButton<DanmakuScriptMode>),
      );
      expect(script.style?.foregroundColor?.resolve({WidgetState.selected}),
          tokens.accentColor);
      final margin = find.text('底部避让边距');
      final description = find.text('防止底部固定弹幕遮挡字幕');
      expect(tester.getTopLeft(margin).dx, tester.getTopLeft(description).dx);
      final bottomSlider = find.byKey(const ValueKey('danmaku-bottom-safe-margin-slider'));
      final opacitySlider = find.byKey(const ValueKey('danmaku-opacity-slider'));
      final bottomRect = tester.getRect(bottomSlider);
      final opacityRect = tester.getRect(opacitySlider);
      expect((bottomRect.left - opacityRect.left).abs(), lessThanOrEqualTo(0.5));
      expect((bottomRect.right - opacityRect.right).abs(), lessThanOrEqualTo(0.5));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('home and narrow control center show plain titles', (tester) async {
    await tester.binding.setSurfaceSize(const Size(600, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(VelaDesktopApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 500));
    final home = find.byType(EmptyStageHome);
    final title = find.descendant(of: home, matching: find.text('Vela'));
    expect(tester.widget<Text>(title).style?.fontSize, VelaTypographyTokens.display);
    expect(find.textContaining('拖拽本地番剧'), findsNothing);
    expect(tester.widget<ColoredBox>(
      find.byKey(const ValueKey('empty-stage-mask')),
    ).color.a, 1);

    await tester.tap(find.byKey(const ValueKey('empty-open-control-center')));
    await tester.pump(const Duration(milliseconds: 160));
    final header = find.byKey(const ValueKey('control-center-nav-header-drag'));
    expect(find.descendant(of: header, matching: find.text('控制中心')), findsOneWidget);
    expect(find.textContaining('版本 $kAppVersion · 渠道'), findsNothing);
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();
    final about = find.byType(AboutVelaPane);
    final cards = find.descendant(
      of: about,
      matching: find.byType(ControlCenterCard),
    );
    expect(cards, findsWidgets);
    expect(find.descendant(
      of: cards,
      matching: find.byWidgetPredicate((widget) => widget is Container &&
          widget.decoration is BoxDecoration &&
          (widget.decoration! as BoxDecoration).color == VelaVisualTokens.fromPreferences(AppearancePreferences.defaults).insetSurfaceColor),
    ), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  for (final tag in ['9.9.9', 'v9.9.9']) {
    testWidgets('update notice normalizes $tag and uses appearance tokens',
        (tester) async {
      final canOpenUpdate = tag.startsWith('v');
      var openedUpdate = false;
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(accent: VelaAccentPalette.amberGold),
      );
      await tester.pumpWidget(MaterialApp(
        home: VelaAppearanceScope(
          tokens: tokens,
          child: Builder(builder: (context) => TextButton(
            onPressed: () => showUpdateNoticeDialog(
              context,
              VelaReleaseInfo(
                tagName: tag,
                version: SemanticVersion.tryParse('9.9.9')!,
                htmlUrl: '',
              ),
              onOpenInAppUpdate: canOpenUpdate ? () => openedUpdate = true : null,
            ),
            child: const Text('open'),
          )),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('最新版本：v9.9.9'), findsOneWidget);
      expect(find.text('当前版本：v$kAppVersion'), findsOneWidget);
      expect(tester.widget<AlertDialog>(find.byType(AlertDialog)).backgroundColor,
          tokens.surfaceColor);
      expect(find.text('前往发布页'), findsOneWidget);
      final primary = find.widgetWithText(
        FilledButton,
        canOpenUpdate ? '应用内更新' : '前往发布页',
      );
      expect(tester.widget<FilledButton>(primary).style?.backgroundColor?.resolve({}),
          tokens.accentColor);
      if (canOpenUpdate) {
        await tester.tap(primary);
        await tester.pumpAndSettle();
        expect(openedUpdate, isTrue);
        expect(find.byType(AlertDialog), findsNothing);
      } else {
        expect(find.text('应用内更新'), findsNothing);
      }
    });
  }

  testWidgets('title fade follows OSD without rebuilding the video or paint',
      (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(VelaDesktopApp(controller: controller));
    await tester.pump(const Duration(milliseconds: 500));
    await controller.openMediaItem(const MediaItem(
      id: 'fade-episode',
      providerId: 'fake',
      kind: MediaSourceKind.localFile,
      displayTitle: 'Fade episode',
      locator: 'videos/fade.mkv',
    ), showToast: false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final overlay = find.byType(DanmakuCanvasOverlay);
    final mask = find.descendant(
      of: overlay,
      matching: find.byWidgetPredicate((widget) => widget is ShaderMask),
    );
    final paint = find.descendant(of: overlay, matching: find.byType(CustomPaint));
    final cutout = find.byKey(const ValueKey('plan-b-stage-cutout'));
    final canvasWidget = tester.widget(overlay);
    final paintWidget = tester.widget(paint);
    final stageObject = tester.renderObject(cutout);
    expect(tester.getTopLeft(find.byType(CustomTitleBar)).dy, 0);
    final shader = tester.widget<ShaderMask>(mask);
    final renderMask = tester.renderObject<RenderShaderMask>(mask);
    expect(shader.blendMode, BlendMode.dstIn);
    expect(renderMask.debugLayer, isNotNull);
    expect(shader.shaderCallback(const Rect.fromLTWH(0, 0, 100, 20)),
        isA<ui.Shader>());
    expect(shader.shaderCallback(Rect.zero), isA<ui.Shader>());
    final alpha = await tester.runAsync(() async {
      const bounds = Rect.fromLTWH(0, 0, 1, 100);
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawRect(bounds, Paint()..shader = shader.shaderCallback(bounds));
      final picture = recorder.endRecording();
      final image = await picture.toImage(1, 100);
      final data = (await image.toByteData())!;
      image.dispose();
      picture.dispose();
      return [for (final y in [0, 47, 60, 72, 99]) data.getUint8(y * 4 + 3)];
    });
    expect(alpha, [0, 0, inInclusiveRange(65, 190), 255, 255]);

    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 300));
    final titleOpacity = find.byKey(const ValueKey('shell-title-bar-opacity'));
    expect(tester.widget<AnimatedOpacity>(titleOpacity).opacity, 0);
    expect(tester.widget(overlay), same(canvasWidget));
    expect(tester.widget(paint), same(paintWidget));
    expect(tester.renderObject(cutout), same(stageObject));
    expect(renderMask.debugLayer, isNull);

    tester.widget<CustomTitleBar>(find.byType(CustomTitleBar)).onOpenInAppUpdate!();
    await tester.pump();
    expect(find.byType(GeneralUpdatePane), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
