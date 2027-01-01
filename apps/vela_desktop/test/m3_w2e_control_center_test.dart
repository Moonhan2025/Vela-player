import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_settings_store.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/app/appearance_store.dart';
import 'package:vela_desktop/src/startup/startup_env_probe.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/control_center/custom_slot_risk_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/custom_slot_workshop_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/managed_enhancement_widgets.dart';
import 'package:vela_desktop/src/ui/vela_brand_mark.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

Widget _wrapWithTokens(Widget child, {VelaVisualTokens? tokens}) {
  final effectiveTokens =
      tokens ?? VelaVisualTokens.fromPreferences(AppearancePreferences.defaults);
  return MaterialApp(
    home: VelaAppearanceScope(
      tokens: effectiveTokens,
      child: Builder(
        builder: (context) => Theme(
          data: controlCenterTheme(context, effectiveTokens),
          child: Scaffold(body: child),
        ),
      ),
    ),
  );
}

void main() {
  group('Vela v1.0.0 M3 W2E Control Center', () {
    testWidgets('left rail is 180px at desktop width and 136px narrow; content area caps at 680px', (
      tester,
    ) async {
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      final status = ValueNotifier(testEnhancementStatus());
      addTearDown(controller.dispose);
      addTearDown(status.dispose);

      Widget buildOverlay() => MaterialApp(
        home: Scaffold(
          body: ControlCenterOverlay(
            controller: controller,
            enhancementStatus: status,
            onClose: () {},
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnhancementEnabled: (_) async {},
            onSelectEnhancementPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      );

      // 1280x720 desktop: nav = 180px, right content card = exact 680px.
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      await tester.pumpWidget(buildOverlay());
      await tester.pumpAndSettle();
      expect(
        tester
            .getSize(
              find.byKey(const ValueKey<String>('control-center-nav-header-drag')),
            )
            .width,
        180.0,
      );
      expect(
        tester.getSize(find.byType(ControlCenterGroupedCard).first).width,
        680.0,
      );

      // Verify every section fits at 1280x720, 900x600, and narrow 600x600 without overflow.
      for (final size in const [
        Size(1280, 720),
        Size(900, 600),
        Size(600, 600),
      ]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpAndSettle();
        final expectedNavWidth = size.width < 760 ? 136.0 : 180.0;
        expect(
          tester
              .getSize(
                find.byKey(
                  const ValueKey<String>('control-center-nav-header-drag'),
                ),
              )
              .width,
          expectedNavWidth,
        );
        for (final section in ControlCenterSection.values) {
          await tester.tap(
            find.byKey(ValueKey<String>('control-center-nav-${section.name}')),
          );
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '${section.name} must not overflow at $size',
          );
        }
      }
    });

    testWidgets('Audio and Enhancement panes eliminate duplicate ControlCenterPaneHeader and align EQ sliders with 86px value column', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final controller = createControlCenterTestController();
      final status = ValueNotifier(testEnhancementStatus());
      addTearDown(controller.dispose);
      addTearDown(status.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              initialSection: ControlCenterSection.audio,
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

      // Audio pane has no duplicate ControlCenterPaneHeader.
      expect(find.byType(ControlCenterPaneHeader), findsNothing);

      // Expand 10-band EQ and confirm delay slider + EQ band sliders align.
      await tester.ensureVisible(
        find.byKey(const ValueKey<String>('audio-expand-eq')),
      );
      await tester.tap(find.byKey(const ValueKey<String>('audio-expand-eq')));
      await tester.pumpAndSettle();

      final sliders = tester.widgetList<Slider>(find.byType(Slider)).toList();
      expect(sliders.length, 11); // 1 delay slider + 10 EQ band sliders.
      final firstRect = tester.getRect(find.byWidget(sliders.first));
      final bandRect = tester.getRect(
        find.byKey(const ValueKey<String>('audio-eq-band-0')),
      );
      // Delay slider sits inside padding=14 rowPadding, EQ sits inside padding=14 card,
      // so both share identical left/right track bounds.
      expect((firstRect.left - bandRect.left).abs(), lessThanOrEqualTo(0.5));
      expect((firstRect.right - bandRect.right).abs(), lessThanOrEqualTo(0.5));

      // Switch to Enhancement pane: no duplicate ControlCenterPaneHeader.
      await tester.tap(
        find.byKey(const ValueKey<String>('control-center-nav-enhancement')),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ControlCenterPaneHeader), findsNothing);
    });

    testWidgets('Real-device fix #5: EnhancementCenterPane avoids duplicate GPU/path in active status card while preserving blocked & bypassed reasons', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // Active state: detail already joins GPU & path -> only 1 occurrence each.
      await tester.pumpWidget(
        _wrapWithTokens(
          EnhancementCenterPane(
            status: testEnhancementStatus(
              activation: EnhancementActivation.active,
              gpuLabel: 'NVIDIA GeForce RTX 4070 SUPER',
              runtimeRoot: '<自定义目录>',
            ),
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnabled: (_) async {},
            onSelectPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      );
      await tester.pump();
      expect(
        find.text('NVIDIA GeForce RTX 4070 SUPER · <自定义目录>'),
        findsOneWidget,
      );
      expect(find.text('NVIDIA GeForce RTX 4070 SUPER'), findsNothing);
      expect(find.textContaining('组件位置 '), findsNothing);

      // Blocked state: failure reason preserved.
      await tester.pumpWidget(
        _wrapWithTokens(
          EnhancementCenterPane(
            status: testEnhancementStatus(
              activation: EnhancementActivation.blocked,
              lastError: 'TensorRT 引擎初始化失败：显存不足',
            ),
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnabled: (_) async {},
            onSelectPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      );
      await tester.pump();
      expect(find.text('TensorRT 引擎初始化失败：显存不足'), findsOneWidget);

      // Bypassed state: bypass banner + reason + effective tier preserved.
      await tester.pumpWidget(
        _wrapWithTokens(
          EnhancementCenterPane(
            status: testEnhancementStatus(
              activation: EnhancementActivation.bypassed,
            ),
            onImportRuntime: () async {},
            onRemoveRuntime: () async {},
            onSetEnabled: (_) async {},
            onSelectPreset: (_) async {},
            onRefreshPreflight: () async {},
          ),
        ),
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey<String>('enhancement-bypass-banner')),
        findsOneWidget,
      );
      expect(
        find.text(EnhancementStatus.sourceOutOfRangeMessage),
        findsWidgets,
      );
      expect(find.text('当前生效 原画'), findsOneWidget);
    });

    testWidgets('All 6 accent palettes maintain >= 4.5:1 contrast with dynamic onAccentColor and 8px radii', (
      tester,
    ) async {
      for (final palette in VelaAccentPalette.values) {
        final onAccentArgb = computeAccessibleOnAccentArgb(palette.primaryArgb);
        expect(
          wcagContrastRatio(palette.primaryArgb, onAccentArgb),
          greaterThanOrEqualTo(4.5),
          reason: '${palette.displayLabel} must satisfy WCAG AA >= 4.5:1',
        );

        final tokens = VelaVisualTokens.fromPreferences(
          AppearancePreferences(accent: palette, reduceMotion: true),
        );
        final proxyController = TextEditingController();
        final proxyFocus = FocusNode();
        addTearDown(proxyController.dispose);
        addTearDown(proxyFocus.dispose);

        await tester.pumpWidget(
          _wrapWithTokens(
            Column(
              children: [
                ControlCenterActionButton(
                  variant: ControlCenterActionVariant.primary,
                  label: '确认',
                  onPressed: () {},
                ),
                ProxyOverrideCard(
                  controller: proxyController,
                  focusNode: proxyFocus,
                  collapsed: false,
                  busy: false,
                  onToggleCollapsed: () {},
                  onApply: () {},
                  onClear: () {},
                ),
              ],
            ),
            tokens: tokens,
          ),
        );
        final primaryButtons = tester
            .widgetList<FilledButton>(find.byType(FilledButton))
            .toList();
        expect(primaryButtons, hasLength(2));
        for (final btn in primaryButtons) {
          expect(
            btn.style!.foregroundColor!.resolve({}),
            Color(onAccentArgb),
          );
          expect(
            btn.style!.backgroundColor!.resolve({}),
            Color(palette.primaryArgb),
          );
          final shape =
              btn.style!.shape!.resolve({})! as RoundedRectangleBorder;
          expect(
            shape.borderRadius,
            BorderRadius.circular(VelaVisualTokens.radiusControl),
          );
        }
      }
    });

    testWidgets('AboutVelaPane keeps actions usable with large text at narrow width', (tester) async {
      await tester.binding.setSurfaceSize(const Size(300, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      var logs = 0;
      var reports = 0;
      await tester.pumpWidget(_wrapWithTokens(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: AboutVelaPane(
            onShowChangelog: () => logs++,
            onReportIssue: () async { reports++; },
            onOpenDiagnostics: () {},
            onOpenLink: (_) => fail('Unexpected external link'),
          ),
        ),
      ));
      for (final label in ['更新日志', '反馈问题']) {
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
      }
      expect(logs, 1);
      expect(reports, 1);
      expect(tester.takeException(), isNull);
    });

    testWidgets('AboutVelaPane moves section titles outside above cards with equal heights >= 600px', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(900, 640));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      Uri? issue;
      await tester.pumpWidget(
        _wrapWithTokens(
          AboutVelaPane(
            onShowChangelog: () {},
            onOpenDiagnostics: () {},
            onOpenLink: (uri) => issue = uri,
          ),
        ),
      );
      await tester.pump();

      expect(find.text('v$kAppVersion'), findsOneWidget);
      expect(find.text('检查更新'), findsNothing);
      expect(find.text('更新设置'), findsNothing);
      final messenger = tester.binding.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final copy = find.byKey(const ValueKey('about-copy-version'));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(copied, 'v$kAppVersion');
      expect(find.descendant(of: copy, matching: find.byIcon(Icons.check_rounded)), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.descendant(of: copy, matching: find.byIcon(Icons.content_copy_rounded)), findsOneWidget);
      await tester.tap(find.text('使用指南'));
      expect(issue?.path, '/Moonhan2025/Vela-player');
      expect(Uri.decodeComponent(issue!.fragment), '下载与上手');
      await tester.tap(find.byKey(const ValueKey('about-report-issue')));
      expect(issue?.path, '/Moonhan2025/Vela-player/issues/new');
      expect(issue?.queryParameters['version'], kAppVersion);
      final issues = find.text('浏览已有问题');
      await tester.tap(issues);
      expect(issue?.path, '/Moonhan2025/Vela-player/issues');
      final paneCenter = tester.getCenter(find.byType(AboutVelaPane)).dx;
      final logo = find.byType(VelaBrandMark);
      expect(tester.getCenter(logo).dx, closeTo(paneCenter, 1));
      expect(tester.getSize(logo).width, greaterThan(54));
      for (final label in ['Vela', 'v$kAppVersion', '片源无关 × 弹幕永存 × 画质越级']) {
        expect(tester.getCenter(find.text(label)).dx, closeTo(paneCenter, 1));
        expect(tester.widget<Text>(find.text(label)).textAlign, TextAlign.center);
      }
      final actions = find.descendant(
        of: find.byType(ControlCenterGroupedCard),
        matching: find.byType(TextButton),
      );
      expect(actions, findsNWidgets(8));
      final accent = VelaAppearanceScope.of(tester.element(actions.first)).accentColor;
      final divider = find.byType(VerticalDivider);
      expect(tester.getCenter(divider).dx, closeTo(paneCenter, 1));
      for (final key in ['about-show-changelog', 'about-report-issue']) {
        final entry = find.byKey(ValueKey(key));
        final button = tester.widget<TextButton>(entry);
        expect(button.style!.foregroundColor!.resolve({WidgetState.hovered}), accent);
        expect(find.descendant(of: entry, matching: find.byType(Icon)), findsOneWidget);
        expect(tester.getCenter(entry).dy, closeTo(tester.getCenter(divider).dy, 1));
      }
      for (final button in tester.widgetList<TextButton>(actions)) {
        final row = find.byWidget(button);
        expect(tester.getSize(row).height, inInclusiveRange(44, 48));
        final icons = find.descendant(of: row, matching: find.byType(Icon));
        expect(icons, findsNWidgets(2));
        expect(button.style!.foregroundColor!.resolve({}), Colors.white);
        expect(button.style!.iconColor!.resolve({}), Colors.white54);
        expect(button.style!.iconColor!.resolve({WidgetState.hovered}), accent);
      }
      final projectTitle = find.text('项目');
      final cards = find.descendant(
        of: find.byType(AboutVelaPane),
        matching: find.byType(ControlCenterCard),
      );
      expect(cards, findsNWidgets(2));
      // Title sits outside and above the card.
      expect(
        tester.getBottomLeft(projectTitle).dy,
        lessThanOrEqualTo(tester.getTopLeft(cards.first).dy),
      );
      expect(
        find.descendant(of: cards.first, matching: projectTitle),
        findsNothing,
      );
    });

    testWidgets('CustomSlotWorkshopDialog and CustomSlotRiskDialog preserve flow without 680 shell and apply 8px/onAccent', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(900, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tokens = VelaVisualTokens.fromPreferences(
        const AppearancePreferences(
          accent: VelaAccentPalette.emeraldMint,
          reduceMotion: true,
        ),
      );

      await tester.pumpWidget(
        _wrapWithTokens(
          const CustomSlotWorkshopDialog(
            slot: CustomEnhancementSlot(id: 's1', name: '测试方案'),
            globalOverrides: GlobalEngineOverrides.defaults,
            creating: true,
          ),
          tokens: tokens,
        ),
      );
      await tester.pump();
      expect(find.byType(ControlCenterPanelBody), findsNothing);
      final saveBtn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '保存'),
      );
      expect(saveBtn.style!.foregroundColor!.resolve({}), tokens.onAccentColor);
      expect(
        (saveBtn.style!.shape!.resolve({})! as RoundedRectangleBorder)
            .borderRadius,
        BorderRadius.circular(VelaVisualTokens.radiusControl),
      );

      await tester.pumpWidget(
        _wrapWithTokens(
          const CustomSlotRiskDialog(
            feature: EnhancementHighRiskFeature.rawSlotIni,
          ),
          tokens: tokens,
        ),
      );
      await tester.pump();
      expect(find.text('启用单槽 Raw INI'), findsOneWidget);
      final confirmBtn = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, '确认开启'),
      );
      expect(
        confirmBtn.style!.foregroundColor!.resolve({}),
        tokens.onAccentColor,
      );
    });

    testWidgets('Reduce Motion keeps matte switch transitions free of scheduled frames and diagnostics preserves redaction', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final settings = AppSettingsStore(persistToDisk: false);
      final controller = createControlCenterTestController(
        settingsStore: settings,
      );
      final status = ValueNotifier(testEnhancementStatus());
      final directory = Directory.systemTemp.createTempSync('vela-m3-cc-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final appearance = AppearanceStore(directory: directory);
      addTearDown(controller.dispose);
      addTearDown(settings.dispose);
      addTearDown(status.dispose);
      addTearDown(appearance.dispose);

      await tester.runAsync(() => controller.setLowMemoryMode(true));
      await tester.runAsync(
        () => appearance.update(
          const AppearancePreferences(oledPureBlack: true),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ControlCenterOverlay(
              controller: controller,
              enhancementStatus: status,
              appearanceStore: appearance,
              initialSection: ControlCenterSection.updatesAndDiagnostics,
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
      expect(tester.binding.transientCallbackCount, 0);

      // DiagnosticsPane renders inside 680px container in updatesAndDiagnostics.
      expect(
        tester.getSize(find.byType(DiagnosticsPane)).width,
        680.0,
      );

      // Toggle switch under Reduce Motion: uses static track (no SwitchListTile).
      expect(find.byType(SwitchListTile), findsNothing);
      final prerelease = find.byKey(
        const ValueKey<String>('general-prerelease-channel'),
      );
      await tester.tap(prerelease);
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);

      // Direct ControlCenterToggle state flip under Reduce Motion starts 0 tickers.
      Widget toggleHost(bool v) => _wrapWithTokens(
        ControlCenterToggle(
          value: v,
          title: const Text('Static matte'),
          onChanged: (_) {},
        ),
        tokens: VelaVisualTokens.fromPreferences(
          const AppearancePreferences(reduceMotion: true),
        ),
      );
      await tester.pumpWidget(toggleHost(false));
      await tester.pumpAndSettle();
      await tester.pumpWidget(toggleHost(true));
      expect(tester.binding.transientCallbackCount, 0);

      final events = <String>[];
      final clipboard = Completer<void>();
      String? copied;
      Uri? issue;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
          events.add('copy');
          await clipboard.future;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(
        _wrapWithTokens(
          DiagnosticsPane(
            controller: controller,
            enhancementStatus: status,
            onOpenLink: (uri) {
              issue = uri;
              events.add('open');
              return null;
            },
            snapshotLoader: () async => const StartupEnvironmentSnapshot(
              nativeError: 'https://alice:private@example.invalid token=secret',
              status: StartupStatus.ready,
            ),
          ),
        ),
      );
      await tester.pump();
      final feedback = find.byKey(const ValueKey('diagnostics-report-issue'));
      await tester.ensureVisible(feedback);
      await tester.tap(feedback);
      await tester.pump();
      expect(events, ['copy']);
      expect(issue, isNull);
      clipboard.complete();
      await tester.pumpAndSettle();
      expect(events, ['copy', 'open']);
      expect(copied, contains('检测结果: ready'));
      expect(copied, isNot(contains('alice')));
      expect(issue?.queryParameters['environment'], copied);
      expect(find.text('已复制脱敏诊断摘要，已尝试打开反馈页'), findsOneWidget);
      expect(issue.toString(), isNot(contains('secret')));
      expect(issue.toString(), isNot(contains('private')));
      expect(tester.takeException(), isNull);
    });

    for (final outcome in ['copy only', 'copy error', 'open error', 'confirmed', 'rejected']) {
      testWidgets('diagnostics feedback preserves clipboard outcome on $outcome', (tester) async {
        final controller = createControlCenterTestController();
        final status = ValueNotifier(testEnhancementStatus());
        addTearDown(controller.dispose);
        addTearDown(status.dispose);
        final events = <String>[];
        String? copied;
        Uri? issue;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            events.add('copy');
            if (outcome == 'copy error') throw PlatformException(code: 'denied');
            copied = (call.arguments as Map)['text'] as String;
          }
          return null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
        bool open(Uri uri) {
          events.add('open');
          issue = uri;
          if (outcome == 'open error') throw StateError('private-note');
          return outcome == 'confirmed';
        }
        await tester.pumpWidget(_wrapWithTokens(DiagnosticsPane(
          controller: controller,
          enhancementStatus: status,
          onOpenLink: open,
          snapshotLoader: () async => const StartupEnvironmentSnapshot(
            status: StartupStatus.ready, nativeError: 'token=private-note',
          ),
        )));
        await tester.pumpAndSettle();
        final button = find.byKey(ValueKey(outcome == 'copy only'
            ? 'diagnostics-copy-summary' : 'diagnostics-report-issue'));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        if (outcome == 'copy only') {
          expect(events, ['copy']);
          expect(issue, isNull);
          expect(copied, isNotEmpty);
          expect(copied, isNot(contains('private-note')));
          expect(find.text('已复制诊断摘要（本机路径与用户名已隐藏）'), findsOneWidget);
        } else if (outcome == 'copy error') {
          expect(events, ['copy']);
          expect(issue, isNull);
          expect(find.text('复制诊断摘要失败，未打开反馈页，请重试'), findsOneWidget);
        } else {
          expect(events, ['copy', 'open']);
          expect(copied, contains('检测结果: ready'));
          expect(copied, isNot(contains('private-note')));
          expect(issue?.queryParameters['environment'], copied);
          expect(find.text(outcome == 'confirmed'
              ? '已复制脱敏诊断摘要，已打开反馈页'
              : '已复制脱敏诊断摘要，反馈页打开失败，请重试'), findsOneWidget);
        }
        expect(find.textContaining('private-note'), findsNothing);
        expect(tester.takeException(), isNull);
      });
    }
  });
}
