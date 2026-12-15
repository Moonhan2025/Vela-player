// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';
import 'package:vela_desktop/src/ui/control_center/managed_enhancement_widgets.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

final _oled = VelaVisualTokens.fromPreferences(
  const AppearancePreferences(oledPureBlack: true, reduceMotion: true),
);

Widget _host(Widget child, {VelaVisualTokens? tokens}) => MaterialApp(
  home: VelaAppearanceScope(
    tokens: tokens ?? _oled,
    child: Scaffold(body: child),
  ),
);

Widget _overlay() {
  final controller = createControlCenterTestController();
  final status = ValueNotifier(testEnhancementStatus());
  addTearDown(controller.dispose);
  addTearDown(status.dispose);
  return ControlCenterOverlay(
    controller: controller,
    enhancementStatus: status,
    onClose: () {},
    onImportRuntime: () async {},
    onRemoveRuntime: () async {},
    onSetEnhancementEnabled: (_) async {},
    onSelectEnhancementPreset: (_) async {},
    onRefreshPreflight: () async {},
  );
}

Finder _nav(ControlCenterSection section) =>
    find.byKey(ValueKey('control-center-nav-${section.name}'));

double _contrast(Color foreground, Color background) =>
    (Color.alphaBlend(foreground, background).computeLuminance() + .05) /
    (background.computeLuminance() + .05);

void main() {
  testWidgets('Tab focuses the rail and Enter switches panes', (tester) async {
    await tester.pumpWidget(_host(_overlay()));
    await tester.pumpAndSettle();
    Future<void> tabTo(ControlCenterSection section) async {
      final target = _nav(section);
      for (var attempt = 0; attempt < 24; attempt++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        final focused = FocusManager.instance.primaryFocus?.context?.widget;
        if (focused != null &&
            find
                .ancestor(of: find.byWidget(focused), matching: target)
                .evaluate()
                .isNotEmpty) {
          return;
        }
      }
      fail('Tab did not reach ${section.name}');
    }

    await tabTo(ControlCenterSection.playback);
    final button = tester.widget<OutlinedButton>(
      find.descendant(
        of: _nav(ControlCenterSection.playback),
        matching: find.byType(OutlinedButton),
      ),
    );
    expect(
      button.style!.side!.resolve({WidgetState.focused})!.color,
      _oled.accentColor,
    );
    await tabTo(ControlCenterSection.audio);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('control-center-audio-pane')),
      findsOneWidget,
    );
  });

  testWidgets('diagnostic path wraps when narrower than the label column', (
    tester,
  ) async {
    final path = List.filled(8, '目录/مجلد/episode_long_component').join('/');
    await tester.pumpWidget(
      _host(
        Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 80),
            child: SingleChildScrollView(
              child: ControlCenterKeyValue(
                label: '运行时路径',
                value: path,
                monospace: true,
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.text(path)).height, greaterThan(28));
    expect(tester.getSize(find.text(path)).width, lessThanOrEqualTo(80));
  });

  testWidgets('unavailable selected device remains distinguishable on OLED', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const Column(
          children: [
            ControlCenterDropdown<String>(
              value: 'missing',
              items: [
                ControlCenterOption(
                  'missing',
                  'Unavailable device',
                  enabled: false,
                ),
                ControlCenterOption('available', 'Available device'),
              ],
              onChanged: _ignoreSelection,
            ),
            ControlCenterDropdown<String>(
              value: 'available',
              items: [ControlCenterOption('available', 'Available device')],
              onChanged: _ignoreSelection,
            ),
          ],
        ),
      ),
    );
    Color textColor(String text) => tester
        .widget<RichText>(
          find.descendant(of: find.text(text), matching: find.byType(RichText)),
        )
        .text
        .style!
        .color!;
    final unavailable = textColor('Unavailable device');
    final available = textColor('Available device');
    expect(unavailable, isNot(available));
    expect(
      _contrast(unavailable, _oled.surfaceColor),
      greaterThanOrEqualTo(4.5),
    );
    expect(
      tester
          .widgetList<OutlinedButton>(find.byType(OutlinedButton))
          .every((button) => button.onPressed != null),
      isTrue,
    );
  });

  testWidgets(
    'unknown managed download progress stops moving in Reduce Motion',
    (tester) async {
      const card = DownloadProgressCard(
        downloadState: EnhancementDownloadTaskState(
          phase: EnhancementDownloadPhase.verifying,
        ),
        onPause: null,
        onResume: null,
        onCancel: null,
        onRetry: null,
      );
      await tester.pumpWidget(
        _host(
          card,
          tokens: VelaVisualTokens.fromPreferences(
            AppearancePreferences.defaults,
          ),
        ),
      );
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        isNull,
      );
      await tester.pumpWidget(_host(card));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(tester.binding.hasScheduledFrame, isFalse);
    },
  );

  testWidgets('each palette reaches every pane over the pure black stage', (
    tester,
  ) async {
    final overlay = _overlay();
    for (final palette in VelaAccentPalette.values) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(
          accent: palette,
          oledPureBlack: true,
          reduceMotion: true,
        ),
      );
      await tester.pumpWidget(_host(overlay, tokens: tokens));
      await tester.pumpAndSettle();
      final shell = tester.widget<Material>(
        find.byWidgetPredicate(
          (widget) => widget is Material && widget.elevation == 24,
        ),
      );
      expect(shell.color, const Color(0xFF000000));
      expect(tokens.insetSurfaceColor, isNot(shell.color));
      expect(tokens.surfaceColor, isNot(tokens.insetSurfaceColor));
      expect(
        _contrast(tokens.accentColor, tokens.surfaceColor),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        _contrast(controlCenterSecondaryText.color!, tokens.insetSurfaceColor),
        greaterThanOrEqualTo(4.5),
      );

      for (final section in ControlCenterSection.values) {
        await tester.tap(_nav(section));
        await tester.pumpAndSettle();
        final pane = find.byKey(
          ValueKey('control-center-content-${section.name}'),
        );
        expect(pane, findsOneWidget);
        expect(
          Theme.of(tester.element(pane)).colorScheme.primary,
          tokens.accentColor,
        );
        final colors = tester
            .widgetList<Icon>(
              find.descendant(of: pane, matching: find.byType(Icon)),
            )
            .map((icon) => icon.color);
        if (palette != VelaAccentPalette.skyCyan) {
          expect(
            colors,
            isNot(contains(Color(VelaAccentPalette.skyCyan.primaryArgb))),
          );
        }
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets(
    'switch state changes do not animate the thumb in Reduce Motion',
    (tester) async {
      Widget host(bool enabled) => _host(
        ControlCenterSwitchRow(
          label: 'Test toggle',
          value: enabled,
          onChanged: _ignoreSelection<bool>,
        ),
      );
      await tester.pumpWidget(host(false));
      await tester.pumpAndSettle();
      await tester.pumpWidget(host(true));
      expect(tester.binding.transientCallbackCount, 0);
    },
  );

  testWidgets(
    'Reduce Motion toggle keeps SwitchListTile height and a static capsule',
    (tester) async {
      Widget host({required bool reduceMotion, required bool value}) => _host(
        ControlCenterToggle(
          title: const Text('Reduced motion toggle'),
          subtitle: const Text('Secondary line'),
          value: value,
          onChanged: _ignoreSelection<bool>,
        ),
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences(reduceMotion: reduceMotion),
        ),
      );

      await tester.pumpWidget(host(reduceMotion: false, value: false));
      await tester.pumpAndSettle();
      final animatedHeight = tester.getSize(find.byType(ListTile)).height;
      expect(find.byType(SwitchListTile), findsOneWidget);

      await tester.pumpWidget(host(reduceMotion: true, value: false));
      await tester.pumpAndSettle();
      final staticHeight = tester.getSize(find.byType(ListTile)).height;
      expect((staticHeight - animatedHeight).abs(), lessThanOrEqualTo(1.0));
      expect(find.byType(SwitchListTile), findsNothing);
      expect(find.byIcon(Icons.toggle_on_rounded), findsNothing);
      expect(find.byIcon(Icons.toggle_off_rounded), findsNothing);

      await tester.pumpWidget(host(reduceMotion: true, value: true));
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.byType(ListTile), findsOneWidget);
      expect(find.byIcon(Icons.toggle_on_rounded), findsNothing);

      await tester.pumpWidget(host(reduceMotion: true, value: false));
      expect(tester.binding.transientCallbackCount, 0);
    },
  );

  test('motion policy caps only opacity and preserves ordinary timing', () {
    const normal = Duration(milliseconds: 180);
    expect(controlCenterDuration(_oled, normal), Duration.zero);
    expect(
      controlCenterDuration(_oled, normal, opacityOnly: true),
      const Duration(milliseconds: 80),
    );
    expect(controlCenterAnimation(_oled, normal), AnimationStyle.noAnimation);
    final standard = VelaVisualTokens.fromPreferences(
      AppearancePreferences.defaults,
    );
    expect(controlCenterDuration(standard, normal), normal);
    expect(controlCenterDuration(standard, normal, opacityOnly: true), normal);
    expect(
      controlCenterAnimation(standard, normal).curve,
      controlCenterMotionCurve,
    );
  });

  testWidgets('selector and confirmation routes use the configured motion', (
    tester,
  ) async {
    final observer = _RouteObserver();
    String? selected;
    for (final reduceMotion in [false, true]) {
      final tokens = VelaVisualTokens.fromPreferences(
        AppearancePreferences(
          accent: VelaAccentPalette.indigoViolet,
          oledPureBlack: true,
          reduceMotion: reduceMotion,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [observer],
          home: Scaffold(
            body: VelaAppearanceScope(
              tokens: tokens,
              child: Column(
                children: [
                  ControlCenterDropdown(
                    value: 'first',
                    items: const [
                      ControlCenterOption('first', 'Current'),
                      ControlCenterOption('next', 'Next output'),
                    ],
                    onChanged: (value) => selected = value,
                  ),
                  Builder(
                    builder: (context) => TextButton(
                      onPressed: () => showControlCenterDialog<void>(
                        context: context,
                        builder: (context) => AlertDialog(
                          title: const Text('Confirmation'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(context),
                              child: const Text('Dismiss'),
                            ),
                          ],
                        ),
                      ),
                      child: const Text('Open confirmation'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final trigger = find.widgetWithText(OutlinedButton, 'Current');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      final button = tester.widget<OutlinedButton>(trigger);
      final border = button.style!.side!.resolve({WidgetState.focused})!;
      expect(border.color, tokens.accentColor);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      final menu = observer.last!;
      expect(
        menu.transitionDuration,
        reduceMotion ? Duration.zero : const Duration(milliseconds: 180),
      );
      expect(menu.reverseTransitionDuration, menu.transitionDuration);
      await tester.tap(find.text('Next output'));
      await tester.pumpAndSettle();
      expect(selected, 'next');
      selected = null;

      await tester.tap(find.text('Open confirmation'));
      await tester.pumpAndSettle();
      final dialog = observer.last!;
      expect(
        dialog.transitionDuration,
        reduceMotion ? Duration.zero : const Duration(milliseconds: 150),
      );
      expect(dialog.reverseTransitionDuration, dialog.transitionDuration);
      expect(
        VelaAppearanceScope.of(tester.element(find.byType(AlertDialog))),
        tokens,
      );
      await tester.tap(find.text('Dismiss'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  testWidgets(
    'setting rows align shared triggers and truncate at narrow widths',
    (tester) async {
      const label = 'A multilingual output / 长设备名称 / جهاز الصوت';
      for (final width in [480.0, 210.0]) {
        await tester.pumpWidget(
          _host(
            Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: width),
                child: const Column(
                  children: [
                    VelaSettingRow(
                      label: 'Output',
                      description: label,
                      control: ControlCenterDropdown<int>(
                        value: 1,
                        items: [ControlCenterOption(1, label)],
                        onChanged: _ignoreSelection,
                      ),
                    ),
                    VelaSettingRow(
                      label: 'Layout',
                      control: ControlCenterDropdown<int>(
                        value: 2,
                        items: [ControlCenterOption(2, 'Stereo')],
                        onChanged: _ignoreSelection,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        final triggers = find.byType(OutlinedButton);
        expect(
          tester.getTopLeft(triggers.first).dx,
          tester.getTopLeft(triggers.last).dx,
        );
        expect(tester.getSize(triggers.first), tester.getSize(triggers.last));
        expect(tester.getSize(triggers.first).height, 32);
        final selected = tester.widget<Text>(
          find.descendant(of: triggers.first, matching: find.text(label)),
        );
        expect(selected.maxLines, 1);
        expect(selected.overflow, TextOverflow.ellipsis);
        expect(selected.style?.fontWeight, FontWeight.w500);
        expect(selected.style?.letterSpacing, 0.0);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('dropdown trigger and popup menu items share medium typography', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const ControlCenterDropdown<String>(
          value: 'auto',
          items: [
            ControlCenterOption('auto', '系统默认设备（自动）'),
            ControlCenterOption('usb', '扬声器 (USB)'),
          ],
          onChanged: _ignoreSelection,
        ),
      ),
    );
    final triggerText = tester.widget<Text>(
      find.descendant(
        of: find.byType(OutlinedButton),
        matching: find.text('系统默认设备（自动）'),
      ),
    );
    expect(triggerText.style?.fontWeight, FontWeight.w500);

    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();

    final menuTexts = tester.widgetList<Text>(
      find.descendant(
        of: find.byType(PopupMenuItem<ControlCenterOption<String>>),
        matching: find.byType(Text),
      ),
    );
    expect(menuTexts, hasLength(2));
    for (final itemText in menuTexts) {
      expect(itemText.style?.fontWeight, triggerText.style?.fontWeight);
      expect(itemText.style?.fontSize, triggerText.style?.fontSize);
      expect(itemText.style?.letterSpacing, triggerText.style?.letterSpacing);
      expect(itemText.style?.height, triggerText.style?.height);
    }
  });

  testWidgets('M3 frozen widgets enforce 680px body, 1px grouped dividers, 86px slider column, 8px radius, and matte switches', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      _host(
        ControlCenterPanelBody(
          children: [
            const ControlCenterSectionTitle(title: 'Group'),
            ControlCenterGroupedCard(
              children: [
                ControlCenterSwitchRow(
                  label: 'Matte switch',
                  value: true,
                  card: false,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                  onChanged: _ignoreSelection<bool>,
                ),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: ControlCenterSliderRow(
                    label: 'Gain',
                    value: 0.5,
                    min: 0,
                    max: 1,
                    displayValue: '50%',
                    onChanged: _ignoreSelection<double>,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  child: Row(
                    children: [
                      ControlCenterActionButton(
                        variant: ControlCenterActionVariant.primary,
                        label: 'Apply',
                        onPressed: () {},
                      ),
                      const SizedBox(width: 8),
                      const Expanded(
                        child: ControlCenterTextField(hintText: 'Input'),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 680px effective content width (not subtracting 44px padding from 680).
    expect(tester.getSize(find.byType(ControlCenterGroupedCard)).width, 680.0);

    // Edge-to-edge 1px hairline dividers inside grouped card.
    final dividers = tester.widgetList<Divider>(
      find.descendant(
        of: find.byType(ControlCenterGroupedCard),
        matching: find.byType(Divider),
      ),
    );
    expect(dividers, hasLength(2));
    for (final divider in dividers) {
      expect(divider.thickness, 1);
      expect(divider.height, 1);
      expect(divider.color, _oled.hairlineBorderColor);
    }

    // Matte switch has zero BoxShadow glow.
    for (final box in tester.widgetList<DecoratedBox>(
      find.descendant(
        of: find.byType(ControlCenterToggle),
        matching: find.byType(DecoratedBox),
      ),
    )) {
      if (box.decoration case final BoxDecoration deco) {
        expect(deco.boxShadow ?? const [], isEmpty);
      }
    }

    // Slider value column is 86px with tabular figures.
    final valueBox = find.ancestor(
      of: find.text('50%'),
      matching: find.byType(SizedBox),
    ).first;
    expect(tester.getSize(valueBox).width, 86.0);

    // 8px radius on primary button.
    final filled = tester.widget<FilledButton>(find.byType(FilledButton));
    final shape = filled.style!.shape!.resolve({})! as RoundedRectangleBorder;
    expect(shape.borderRadius, BorderRadius.circular(VelaVisualTokens.radiusControl));
  });
}

void _ignoreSelection<T>(T _) {}

class _RouteObserver extends NavigatorObserver {
  TransitionRoute<dynamic>? last;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is TransitionRoute<dynamic>) last = route;
  }
}
