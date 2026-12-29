// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import '../../control_center_ui_test.dart' show createControlCenterTestController;

Widget _host(Widget child, {bool reduced = false, double scale = 1}) =>
    MaterialApp(
      home: VelaAppearanceScope(
        tokens: VelaVisualTokens.fromPreferences(
          AppearancePreferences(reduceMotion: reduced),
        ),
        child: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
            ),
            child: Scaffold(
              body: Center(child: SizedBox(width: 260, child: child)),
            ),
          ),
        ),
      ),
    );

void main() {
  for (final change in ['removed', 'disabled', 'blocked', 'rebound', 'cancelled']) {
    testWidgets('open dropdown checks the current owner when $change', (tester) async {
      final calls = <String>[];
      final update = ValueNotifier(false);
      addTearDown(update.dispose);
      await tester.pumpWidget(_host(
        ValueListenableBuilder<bool>(
          valueListenable: update,
          builder: (_, changed, _) => ControlCenterDropdown<int>(
            value: 1,
            items: [
              const ControlCenterOption(1, 'Current'),
              if (!changed || change != 'removed')
                ControlCenterOption(2, 'Next', enabled: !changed || change != 'disabled'),
            ],
            onChanged: changed && change == 'blocked'
                ? null
                : (value) => calls.add('$changed/$value'),
          ),
        ),
      ));
      await tester.tap(find.text('Current'));
      await tester.pumpAndSettle();
      update.value = true;
      await tester.pumpAndSettle();
      expect(find.text('Next'), findsOneWidget);
      if (change == 'cancelled') {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await tester.tap(find.text('Next'));
      }
      await tester.pumpAndSettle();
      expect(find.text('Next'), findsNothing);
      expect(calls, change == 'rebound' ? ['true/2'] : isEmpty);
    });
  }

  for (final reduced in [true, false]) {
    testWidgets('one activation per switch gesture at 175% reduced=$reduced', (tester) async {
      final calls = <bool>[];
      final enabled = ValueNotifier(true);
      addTearDown(enabled.dispose);
      await tester.pumpWidget(_host(
        ValueListenableBuilder<bool>(
          valueListenable: enabled,
          builder: (_, active, _) => ControlCenterSwitchRow(
            label: '开播时匹配弹幕',
            description: '这是一条很长的帮助说明，在窄窗口和较大字体下仍然需要保留完整内容。',
            value: false,
            enabled: active,
            onChanged: calls.add,
          ),
        ),
        reduced: reduced,
        scale: 1.75,
      ));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(calls, [true]);
      await tester.tap(find.text('开播时匹配弹幕'));
      await tester.pumpAndSettle();
      final row = tester.getRect(find.byType(ControlCenterToggle));
      final thumb = row.centerRight - const Offset(45, 0);
      await tester.tapAt(thumb);
      await tester.pumpAndSettle();
      expect(calls, [true, true, true]);
      enabled.value = false;
      await tester.pumpAndSettle();
      await tester.tapAt(thumb);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pumpAndSettle();
      expect(calls, hasLength(3));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('danger focus beats hover and disabled clears the danger border', (tester) async {
    const key = ValueKey('remove');
    final calls = <int>[];
    Future<void> render(bool enabled) => tester.pumpWidget(_host(
      ControlCenterActionButton(
        buttonKey: key,
        variant: ControlCenterActionVariant.danger,
        label: '移除绑定',
        onPressed: enabled ? () => calls.add(1) : null,
      ),
    ));
    await render(true);
    final finder = find.byKey(key);
    final tokens = VelaAppearanceScope.of(tester.element(finder));
    ButtonStyle style() => tester.widget<OutlinedButton>(finder).style!;
    const focus = {WidgetState.hovered, WidgetState.focused};
    expect(style().side!.resolve({})!.color, tokens.statusBorder(kControlCenterDanger));
    expect(style().side!.resolve(focus)!.color, tokens.focusRingColor);
    expect(style().side!.resolve(focus)!.width, 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    await render(false);
    await tester.pumpAndSettle();
    const off = {WidgetState.disabled};
    expect(style().side!.resolve(off)!.color, tokens.hairlineBorderColor);
    expect(style().foregroundColor!.resolve(off), tokens.textDisabledColor);
    await tester.tapAt(tester.getCenter(finder));
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(calls, [1]);
  });

  testWidgets('keyboard EQ step retains units in a narrow row', (tester) async {
    final commits = <double>[];
    final gain = ValueNotifier(0.0);
    addTearDown(gain.dispose);
    await tester.pumpWidget(_host(
      ValueListenableBuilder<double>(
        valueListenable: gain,
        builder: (_, value, _) => ControlCenterSliderRow(
          label: '31 Hz',
          value: value,
          min: -12,
          max: 12,
          divisions: 48,
          displayValue: '${value.toStringAsFixed(1)} dB',
          onChanged: (v) => gain.value = v,
          onChangeEnd: commits.add,
        ),
      ),
      scale: 1.75,
    ));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.text('0.5 dB'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(commits, [0.5, 0.0]);
    expect(find.text('0.0 dB'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('decoder selector explains the disabled prerequisite', (tester) async {
    final controller = createControlCenterTestController();
    addTearDown(controller.dispose);
    await tester.runAsync(() => controller.setPlaybackPreferences(
      PlaybackPreferences.defaults.copyWith(hwdecEnabled: false),
    ));
    await tester.pumpWidget(_host(PlaybackSettingsPane(
      controller: controller,
      page: PlaybackPage.video,
      detectInstallMode: () async => null,
    )));
    await tester.pumpAndSettle();
    expect(find.text('开启硬件解码后可选择解码器'), findsOneWidget);
    final picker = find.byType(ControlCenterDropdown<PlanBHwdecMode>);
    expect(tester.widget<ControlCenterDropdown<PlanBHwdecMode>>(picker).onChanged, isNull);
    await tester.runAsync(() => controller.setPlaybackPreferences(
      PlaybackPreferences.defaults.copyWith(hwdecEnabled: true),
    ));
    await tester.pumpAndSettle();
    expect(find.text('开启硬件解码后可选择解码器'), findsNothing);
    expect(tester.widget<ControlCenterDropdown<PlanBHwdecMode>>(picker).onChanged, isNotNull);
  });
}
