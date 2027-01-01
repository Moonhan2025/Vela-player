// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/update_notice.dart';

void main() {
  testWidgets('notice slides horizontally, stays put for progress and exits right', (tester) async {
    var dismissed = 0;
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: UpdatePreview(
      onDismiss: () => dismissed++,
    ))));
    final heading = find.text('发现新版本');
    final first = tester.getTopLeft(heading);
    expect(first.dx, greaterThan(800));
    await tester.pump(const Duration(milliseconds: 160));
    final middle = tester.getTopLeft(heading);
    await tester.pump(const Duration(milliseconds: 160));
    final end = tester.getTopLeft(heading);
    expect(middle.dx, inExclusiveRange(end.dx, first.dx));
    expect(first.dy, end.dy);
    await tester.tap(find.text('立即更新'));
    await tester.pump();
    final downloading = find.text('正在下载更新');
    expect(tester.getTopLeft(downloading).dx, end.dx);
    await tester.pump(const Duration(milliseconds: 80));
    expect(heading, findsOneWidget);
    expect(find.text('立即更新').hitTestable(), findsNothing);
    expect(tester.getTopLeft(downloading).dx, end.dx);
    await tester.pumpAndSettle();
    expect(heading, findsNothing);
    expect(tester.widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator)).value, closeTo(.68, .001));
    await tester.tap(find.byTooltip('收起'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(tester.getTopLeft(downloading).dx, greaterThan(end.dx));
    await tester.pump(const Duration(milliseconds: 110));
    await tester.pump(const Duration(microseconds: 1));
    expect(dismissed, 1);
  });

  testWidgets('reduced notice fades in place', (tester) async {
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: UpdatePreview(onDismiss: () {}),
    ))));
    final heading = find.text('发现新版本');
    final origin = tester.getTopLeft(heading);
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.getTopLeft(heading), origin);
    expect(heading.hitTestable(), findsOneWidget);
  });
}
