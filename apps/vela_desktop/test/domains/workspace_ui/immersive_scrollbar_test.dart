import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_desktop/src/ui/workspace/immersive_scrollbar.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final ratio in [1.0, 1.25, 1.5, 2.0]) {
    testWidgets('desktop track insets and content padding at $ratio', (
      t,
    ) async {
      final c = ScrollController();
      addTearDown(c.dispose);
      final orig = MediaQueryData(
        devicePixelRatio: ratio,
        padding: const EdgeInsets.only(top: 2, bottom: 3),
      );
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(platform: TargetPlatform.windows),
          home: MediaQuery(
            data: orig,
            child: ImmersiveScrollbar(
              controller: c,
              child: SingleChildScrollView(
                controller: c,
                child: const SizedBox(height: 2000),
              ),
            ),
          ),
        ),
      );
      final bar = find.byType(Scrollbar);
      expect(bar, findsOneWidget);
      final padding = MediaQuery.paddingOf(t.element(bar));
      expect(padding.top, 44);
      expect(padding.bottom, 8);
      expect(
        MediaQuery.paddingOf(t.element(find.byType(SingleChildScrollView))),
        orig.padding,
      );
      expect(c.positions.length, 1);
      c.jumpTo(c.position.maxScrollExtent);
      await t.pump();
      expect(c.position.extentAfter, 0);
    });
  }

  test('workspace/work_detail/view', () {
    final source = File('lib/src/ui/workspace/work_detail/view.dart')
        .readAsStringSync();
    expect(source, contains('ImmersiveScrollbar'));
    expect(source, contains('work-detail-scroll'));
  });
  test('workspace/workspace_home_view', () {
    final source = File('lib/src/ui/workspace/workspace_home_view.dart')
        .readAsStringSync();
    expect(source, contains('ImmersiveScrollbar'));
    expect(source, contains('primary: false'));
  });
}
