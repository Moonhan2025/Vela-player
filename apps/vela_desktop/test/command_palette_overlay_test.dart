// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';

const _entries = [
  CommandPaletteEntry(
    id: 'recent', kind: CommandPaletteEntryKind.recentWatch, title: '继续观看',
  ),
  CommandPaletteEntry(
    id: 'slot-5', kind: CommandPaletteEntryKind.qualitySlot, title: '扩展槽 5',
    keywords: ['custom five'],
  ),
  CommandPaletteEntry(
    id: 'appearance', kind: CommandPaletteEntryKind.controlCenterSection,
    title: '外观设置',
  ),
];

Future<void> _open(
  WidgetTester tester, {
  List<CommandPaletteEntry> entries = _entries,
  required ValueChanged<CommandPaletteEntry> onSelected,
  required VoidCallback onClose,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: CommandPaletteOverlay(
      entries: entries, onSelected: onSelected, onClose: onClose,
    )),
  ));
  await tester.pump();
}

String _selection(WidgetTester tester) =>
    (tester.widgetList<ListTile>(find.byType(ListTile))
        .singleWhere((tile) => tile.selected).title! as Text).data!;

void main() {
  testWidgets('autofocus, empty query order and cyclic arrows', (tester) async {
    await _open(tester, onSelected: (_) {}, onClose: () {});
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
        isTrue);
    expect(tester.widgetList<ListTile>(find.byType(ListTile))
        .map((tile) => (tile.title! as Text).data), _entries.map((e) => e.title));
    expect(_selection(tester), '继续观看');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(_selection(tester), '外观设置');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(_selection(tester), '继续观看');
    await tester.enterText(find.byType(TextField), 'cstm fve');
    await tester.pump();
    expect(_selection(tester), '扩展槽 5');
  });

  testWidgets('empty results and empty entries ignore Enter and arrows', (tester) async {
    var closes = 0;
    final selected = <CommandPaletteEntry>[];
    await _open(tester, onSelected: selected.add, onClose: () => closes++);
    await tester.enterText(find.byType(TextField), 'absent');
    await tester.pump();
    for (final entries in [_entries, const <CommandPaletteEntry>[]]) {
      await _open(tester, entries: entries, onSelected: selected.add,
          onClose: () => closes++);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(find.text('没有匹配的命令'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(selected, isEmpty);
      expect(closes, 0);
    }
  });

  for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.escape]) {
    testWidgets('${key.keyLabel} closes only once before parent unmount', (tester) async {
      var closes = 0;
      final selected = <CommandPaletteEntry>[];
      await _open(tester, onSelected: selected.add, onClose: () => closes++);
      await tester.sendKeyDownEvent(key);
      await tester.sendKeyRepeatEvent(key);
      await tester.sendKeyUpEvent(key);
      await tester.sendKeyEvent(key);
      await tester.tapAt(const Offset(4, 4));
      expect(closes, 1);
      expect(selected, key == LogicalKeyboardKey.enter ? [_entries.first] : isEmpty);
    });
  }

  testWidgets('backdrop dismisses and a row selects', (tester) async {
    var closes = 0;
    final selected = <CommandPaletteEntry>[];
    await _open(tester, onSelected: selected.add, onClose: () => closes++);
    await tester.tapAt(const Offset(4, 4));
    expect(closes, 1);
    expect(selected, isEmpty);
    await tester.pumpWidget(const SizedBox());
    await _open(tester, onSelected: selected.add, onClose: () => closes++);
    await tester.tap(find.text('外观设置'));
    expect(selected, [_entries.last]);
    expect(closes, 2);
  });
}
