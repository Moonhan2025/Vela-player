// Match the desktop shell's Material focus traversal and shortcuts.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/vela_poster_card.dart';
import 'package:vela_desktop/src/ui/workspace/workspace.dart';

void main() {
  testWidgets(
    'Tab reaches each workspace action once, Space and Enter activate it',
    (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WorkspaceTopBar(
              activeTab: WorkspaceTab.home,
              onTabSelected: (tab) => calls.add(tab.label),
              onSearchTap: () => calls.add('搜索番剧、片源或命令'),
              onImportTap: () => calls.add('导入'),
              onOpenSettings: () => calls.add('设置与控制中心'),
              onMinimizeWindow: () => calls.add('最小化'),
              onToggleMaximize: () => calls.add('还原'),
              isMaximized: true,
              onCloseWindow: () => calls.add('关闭'),
            ),
          ),
        ),
      );
      for (final label in [
        ...WorkspaceTab.values.map((tab) => tab.label),
        '搜索番剧、片源或命令',
        '导入',
        '设置与控制中心',
        '最小化',
        '还原',
        '关闭',
      ]) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        for (final key in [
          LogicalKeyboardKey.space,
          LogicalKeyboardKey.enter,
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(calls, [label], reason: '$label via $key');
          calls.clear();
        }
        expect(
          tester.getSemantics(find.bySemanticsLabel(label)),
          isSemantics(
            isButton: true,
            isFocused: true,
            hasTapAction: true,
          ),
        );
      }
    },
  );

  testWidgets('Tab reveals poster removal and Space removes without opening', (
    tester,
  ) async {
    final calls = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 180,
            child: VelaPosterCard(
              title: 'Poster',
              homeShelf: true,
              onTap: () => calls.add('open'),
              onDelete: () => calls.add('remove'),
            ),
          ),
        ),
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('移除'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pump();
    expect(calls, ['remove']);
  });
}
