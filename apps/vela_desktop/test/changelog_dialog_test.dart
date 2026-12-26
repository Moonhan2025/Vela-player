import 'dart:io';

import 'package:flutter/gestures.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/app/app_version.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/control_center/changelog_data.dart';
import 'package:vela_desktop/src/ui/control_center/changelog_dialog.dart';
import 'package:vela_desktop/src/ui/control_center/control_center_widgets.dart';

import '../tool/generate_changelog.dart' as generator;

void main() {
  test('offline releases match every published CHANGELOG section', () {
    final source = File('../../CHANGELOG.md').readAsStringSync();
    final generated = File('lib/src/ui/control_center/changelog_data.dart');
    expect(generated.readAsStringSync().replaceAll('\r\n', '\n'),
        generator.generate(source),
        reason: 'Run dart tool/generate_changelog.dart before building');
    expect(changelog.map((e) => e.version),
        RegExp(r'^## \[([0-9][^\]]*)\]', multiLine: true)
            .allMatches(source).map((m) => m[1]));
    expect(changelog.any((e) => e.version == kAppVersion), isTrue);
    expect(changelog.last.groups.values.expand((items) => items).join(),
        contains('无缝自动连播'));
    expect(changelog.every((e) => e.groups.isNotEmpty), isTrue);
    expect(generator.generate('## [1.2.3] - 2026-01-02\n'
        '### 新增\n- **弹幕侧车**\n  支持搜索。\n- 验收：内部测试'),
        allOf(contains('弹幕服务 支持搜索'), isNot(contains('内部测试'))));
  });

  testWidgets('reduced motion disables release transitions', (tester) async {
    final tokens = VelaVisualTokens.fromPreferences(
      AppearancePreferences.defaults,
      effectiveReduceMotion: true,
    );
    await tester.pumpWidget(MaterialApp(
      home: VelaAppearanceScope(
        tokens: tokens,
        child: Builder(builder: (context) => TextButton(
          onPressed: () => showControlCenterDialog<void>(
            context: context,
            builder: (_) => ChangelogDialog(onOpenGitHub: () {}),
          ),
          child: const Text('Open'),
        )),
      ),
    ));
    await tester.tap(find.text('Open'));
    await tester.pump();
    final context = tester.element(find.byType(ChangelogDialog));
    expect(VelaAppearanceScope.of(context), same(tokens));
    expect(Theme.of(context).colorScheme.primary, tokens.accentColor);
    final timeline = find.byType(SingleChildScrollView);
    final line = find.descendant(of: timeline, matching: find.byWidgetPredicate(
      (w) => w is ColoredBox && w.color == tokens.hairlineBorderColor,
    )).last;
    final dot = find.descendant(of: timeline, matching: find.byIcon(Icons.circle)).last;
    expect(tester.getBottomLeft(line).dy, closeTo(tester.getCenter(dot).dy, 1));
    for (final type in [AnimatedSize, AnimatedRotation]) {
      expect(find.descendant(of: timeline, matching: find.byType(type)), findsNothing);
    }
    final current = changelog.singleWhere((e) => e.version == kAppVersion);
    final detail = find.text(current.groups.values.first.first);
    expect(detail, findsOneWidget);
    await tester.tap(find.text('v$kAppVersion'));
    await tester.pump();
    expect(detail, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('v$kAppVersion'));
    await tester.pump();
    expect(detail, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('fixed actions, independent releases and narrow scrolling',
      (tester) async {
    var opened = false;
    await tester.pumpWidget(MaterialApp(
      home: Builder(builder: (context) => TextButton(
        onPressed: () => showControlCenterDialog<void>(
          context: context,
          builder: (_) => ChangelogDialog(onOpenGitHub: () => opened = true),
        ),
        child: const Text('Open'),
      )),
    ));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final current = changelog.singleWhere((e) => e.version == kAppVersion);
    final previous = changelog.firstWhere((e) => e.version != kAppVersion);
    final first = find.text(current.groups.values.first.first);
    final second = find.text(previous.groups.values.first.first);
    expect(first, findsOneWidget);
    expect(second, findsNothing);
    expect(find.text('当前版本'), findsOneWidget);
    final header = find.text('v${previous.version}');
    await tester.ensureVisible(header);
    await tester.tap(header);
    await tester.pumpAndSettle();
    expect(first, findsOneWidget);
    expect(second, findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(320, 320));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpAndSettle();
    final scrollbar = tester.widget<Scrollbar>(find.byType(Scrollbar));
    expect(scrollbar.thumbVisibility, isTrue);
    expect(scrollbar.interactive, isTrue);
    final scroll = scrollbar.controller!;
    final before = scroll.offset;
    tester.binding.handlePointerEvent(PointerScrollEvent(
      kind: PointerDeviceKind.mouse,
      position: tester.getCenter(find.byType(Scrollbar)),
      scrollDelta: const Offset(0, 48),
    ));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(before));
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('v${changelog.last.version}').hitTestable(), findsOneWidget);
    expect(find.text('更新日志').hitTestable(), findsOneWidget);
    await tester.tap(find.text('在 GitHub 查看'));
    expect(opened, isTrue);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(find.text('更新日志'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
