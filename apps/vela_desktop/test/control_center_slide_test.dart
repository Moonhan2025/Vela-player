// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/control_center/control_center.dart';

import 'control_center_ui_test.dart'
    show createControlCenterTestController, testEnhancementStatus;

Finder _nav(String name) => find.byKey(ValueKey('control-center-nav-$name'));
Finder _pane(String name) => find.byKey(ValueKey('control-center-content-$name'));

Future<void> _open(WidgetTester tester, {bool reduced = false}) async {
  final controller = createControlCenterTestController();
  final status = ValueNotifier(testEnhancementStatus());
  addTearDown(controller.dispose);
  addTearDown(status.dispose);
  await tester.pumpWidget(MaterialApp(theme: ThemeData(visualDensity: VisualDensity.compact), home: Scaffold(body: MediaQuery(
    data: MediaQueryData(size: const Size(800, 600), disableAnimations: reduced),
    child: ControlCenterOverlay(
      controller: controller,
      enhancementStatus: status,
      onClose: () {},
      onImportRuntime: () async {},
      onRemoveRuntime: () async {},
      onSetEnhancementEnabled: (_) async {},
      onSelectEnhancementPreset: (_) async {},
      onRefreshPreflight: () async {},
    ),
  ))));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('title finishes before content and rail keeps its typography', (tester) async {
    await _open(tester);
    final stride = tester.getCenter(_nav('startup')).dy - tester.getCenter(_nav('playback')).dy;
    expect(stride, inInclusiveRange(34, 38));
    final header = find.byKey(const ValueKey('control-center-header-drag'));
    Finder title(String text) => find.descendant(of: header, matching: find.text(text));
    final heading = tester.widget<Text>(title('播放')).style!;
    expect(heading.fontSize, 20);
    expect(heading.fontWeight, FontWeight.w600);
    expect(heading.height, 28 / 20);
    expect(tester.widget<Text>(find.text('控制中心')).style!.fontSize, 16);
    final button = tester.widget<OutlinedButton>(find.descendant(
      of: _nav('startup'), matching: find.byType(OutlinedButton),
    ));
    expect(button.style!.animationDuration, const Duration(milliseconds: 160));
    await tester.tap(_nav('startup'));
    await tester.pump();
    final start = tester.getTopLeft(title('启动与窗口'));
    await tester.pump(const Duration(milliseconds: 180));
    // Flutter reports AnimationStatus.completed on the first tick after
    // the endpoint, even though the final frame is painted at the endpoint.
    await tester.pump(const Duration(microseconds: 1));
    expect(title('播放'), findsNothing);
    expect(tester.getTopLeft(title('启动与窗口')).dx, lessThan(start.dx));
    expect(_pane('playback'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('only content moves, always from right, with interruptible exit', (tester) async {
    await _open(tester);
    final nav = tester.getCenter(_nav('startup'));
    final close = tester.getCenter(find.bySemanticsLabel('关闭'));
    final origin = tester.getTopLeft(_pane('playback'));
    final width = tester.getSize(_pane('playback')).width;
    await tester.tap(_nav('startup'));
    await tester.pump();
    expect(tester.getTopLeft(_pane('startup')).dx - origin.dx, closeTo(width * .08, .1));
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.getTopLeft(_pane('playback')).dx, inExclusiveRange(origin.dx - 16, origin.dx));
    expect(_pane('playback').hitTestable(), findsNothing);
    expect(tester.getCenter(_nav('startup')), nav);
    expect(tester.getCenter(find.bySemanticsLabel('关闭')), close);
    await tester.tap(_nav('video'));
    await tester.pump();
    expect(_pane('playback'), findsNothing);
    await tester.tap(_nav('playback'));
    await tester.pump();
    expect(tester.getTopLeft(_pane('playback')).dx, greaterThan(origin.dx));
    expect(_pane('startup'), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(_pane('video'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(microseconds: 1));
    expect(_pane('video'), findsNothing);
    expect(tester.getTopLeft(_pane('playback')), origin);
  });

  testWidgets('reduced motion has no translation and finishes by 80ms', (tester) async {
    await _open(tester, reduced: true);
    final origin = tester.getTopLeft(_pane('playback'));
    await tester.tap(_nav('startup'));
    await tester.pump();
    expect(tester.getTopLeft(_pane('startup')), origin);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(microseconds: 1));
    expect(_pane('playback'), findsNothing);
    expect(tester.getTopLeft(_pane('startup')), origin);
  });

  testWidgets('switching sections keeps an unapplied subtitle language draft', (tester) async {
    await _open(tester);
    await tester.tap(_nav('subtitles'));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byKey(const ValueKey('playback-subtitle-languages')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(field, 'ja, en');
    await tester.tap(_nav('startup'));
    await tester.pumpAndSettle();
    await tester.tap(_nav('subtitles'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(field).controller.text, 'ja, en');
  });
}
