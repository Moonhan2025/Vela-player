// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/main.dart' show velaDesktopTheme;
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';

void main() {
  const font = AppFontConfig(
    preset: AppFontPreset.custom,
    customFamilyName: 'Vela Test Family',
  );

  Future<void> mount(WidgetTester tester, Widget child) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: velaDesktopTheme(font),
        home: Builder(
          builder: (context) => Theme(
            data: controlCenterTheme(context, VelaAppearanceScope.of(context)),
            child: Material(
              child: Center(
                child: SizedBox(
                  width: 320,
                  child: MediaQuery.withClampedTextScaling(
                    minScaleFactor: 1.4,
                    child: SingleChildScrollView(child: child),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void check(TextStyle style, double size, [FontWeight? weight, double? line]) {
    expect(style.fontSize, size);
    expect(style.fontFamily, font.effectivePrimaryFamily);
    expect(style.fontFamilyFallback, font.fallbackChain);
    if (weight != null) expect(style.fontWeight, weight);
    if (line != null) expect(style.height! * size, closeTo(line, 0.01));
  }

  TextStyle rendered(WidgetTester tester, String label) => tester
      .widgetList<RichText>(find.byType(RichText))
      .singleWhere((widget) => widget.text.toPlainText() == label)
      .text
      .style!;

  testWidgets('homepage switch and setting use the same type ramp', (tester) async {
    await mount(
      tester,
      Column(
        children: [
          ControlCenterSwitchRow(
            label: '开关选项',
            description: '开关说明',
            value: true,
            onChanged: (_) {},
          ),
          VelaSettingRow(
            label: '普通选项',
            description: '普通说明',
            control: FilledButton(onPressed: () {}, child: const Text('操作')),
          ),
        ],
      ),
    );
    for (final label in ['开关选项', '普通选项']) {
      check(rendered(tester, label), 14, FontWeight.w500, 20);
    }
    for (final label in ['开关说明', '普通说明']) {
      check(rendered(tester, label), 12, FontWeight.w400, 18);
    }
    check(rendered(tester, '操作'), 13);
  });

  testWidgets('page and group have separate heading levels', (tester) async {
    await mount(
      tester,
      const Column(
        children: [
          ControlCenterPaneHeader(icon: Icons.home, title: '主页', subtitle: '介绍'),
          ControlCenterSectionTitle(title: '分组'),
        ],
      ),
    );
    check(rendered(tester, '主页'), 20, FontWeight.w600, 28);
    check(rendered(tester, '分组'), 16, FontWeight.w600, 24);
  });

  testWidgets('reduced motion tiles, sliders and dropdowns keep app fonts', (
    tester,
  ) async {
    await mount(
      tester,
      VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          const AppearancePreferences(reduceMotion: true),
        ),
        child: Column(
          children: [
            ControlCenterSwitchRow(
              label: '自适应',
              description: '模式说明',
              value: true,
              onChanged: (_) {},
            ),
            ControlCenterSliderRow(
              label: '强度',
              min: 0,
              max: 1,
              value: 0.5,
              displayValue: '50%',
              onChanged: (_) {},
            ),
            ControlCenterDropdown<int>(
              value: 1,
              items: const [ControlCenterOption(1, '默认选项')],
              onChanged: (_) {},
            ),
          ],
        ),
      ),
    );
    check(rendered(tester, '自适应'), 14, FontWeight.w500, 20);
    check(rendered(tester, '模式说明'), 12, FontWeight.w400, 18);
    check(rendered(tester, '强度'), 14, FontWeight.w500, 20);
    check(rendered(tester, '50%'), 12);
    check(rendered(tester, '默认选项'), 13, FontWeight.w500);
  });

  for (final outline in [true, false]) {
    testWidgets('HTTPS input and decoration inherit fonts (outline $outline)', (
      tester,
    ) async {
      const label = '自定义 HTTPS 镜像前缀（可选）';
      await mount(
        tester,
        ControlCenterTextField(
          outline: outline,
          labelText: label,
          hintText: 'https://',
          errorText: '格式错误',
        ),
      );
      check(rendered(tester, label), 13);
      check(tester.widget<EditableText>(find.byType(EditableText)).style, 13);
      check(rendered(tester, '格式错误'), 12);
      await tester.tap(find.byType(TextField));
      await tester.pumpAndSettle();
      check(rendered(tester, label), 13);
      check(rendered(tester, 'https://'), 13);
    });
  }
}
