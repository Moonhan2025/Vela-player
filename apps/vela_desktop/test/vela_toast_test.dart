// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

void main() {
  Future<void> show(WidgetTester tester, VelaToastMessage toast, {VoidCallback? onUnderlay}) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(children: [
          Positioned.fill(child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onUnderlay,
          )),
          Positioned(top: 0, left: 0, child: VelaLeftSlideToast(toast: toast)),
        ]),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 240));
  }

  testWidgets('no-action and partial-action messages pass pointer events through', (tester) async {
    var underlay = 0;
    final messages = [
      const VelaToastMessage(id: 1, title: '已暂停'),
      const VelaToastMessage(id: 2, title: '已暂停', actionLabel: '打开目录'),
      VelaToastMessage(id: 3, title: '已暂停', onAction: () => fail('No action label')),
    ];
    for (final message in messages) {
      await show(tester, message, onUnderlay: () => underlay++);
      final pointer = find.descendant(of: find.byType(VelaLeftSlideToast),
        matching: find.byType(IgnorePointer)).first;
      expect(tester.widget<IgnorePointer>(pointer).ignoring, isTrue);
      expect(find.byType(TextButton), findsNothing);
      await tester.tapAt(tester.getCenter(find.text('已暂停')));
    }
    expect(underlay, 3);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('load warning exposes all choices and consumes only the first tap', (tester) async {
    final calls = <String>[];
    await show(tester, VelaToastMessage(
      id: 10,
      title: '画质增强持续掉帧',
      subtitle: '选择较低负载的画质，或保持当前设置',
      actions: [
        for (final label in ['仅超分', '仅补帧', '保持当前'])
          (label: label, onPressed: () => calls.add(label)),
      ],
    ));
    expect(find.byType(TextButton), findsNWidgets(3));
    await tester.tap(find.text('仅补帧'));
    await tester.tap(find.text('仅超分'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(calls, ['仅补帧']);
    expect(find.byType(TextButton), findsNothing);
  });

  testWidgets('rapid action taps fire once and immediately reverse the toast', (tester) async {
    var calls = 0;
    await show(tester, VelaToastMessage(id: 1, title: '截图已保存',
      actionLabel: '打开目录', onAction: () => calls++));
    await tester.tap(find.text('打开目录'));
    await tester.tap(find.text('打开目录'), warnIfMissed: false);
    expect(calls, 1);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text('截图已保存'), findsNothing);
  });
}
