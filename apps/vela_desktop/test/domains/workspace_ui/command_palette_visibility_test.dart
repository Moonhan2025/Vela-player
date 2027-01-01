// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/command_palette_overlay.dart';

final _entries = List.generate(
  40,
  (i) => CommandPaletteEntry(
    id: 'row-$i',
    kind: CommandPaletteEntryKind.recentWatch,
    title: 'Item $i',
  ),
);

Future<void> _show(
  WidgetTester tester, {
  List<CommandPaletteEntry>? entries,
  List<CommandPaletteEntry> extra = const [],
  double height = 550,
  ValueChanged<CommandPaletteEntry>? onSelected,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SizedBox(
        height: height,
        child: CommandPaletteOverlay(
          key: const ValueKey('floating'),
          entries: entries ?? _entries,
          extraEntries: extra,
          onSelected: onSelected ?? (_) {},
          onClose: () {},
        ),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _selectLast(WidgetTester tester) async {
  await _show(tester);
  await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
  await tester.pumpAndSettle();
  _expectVisible(tester, _entries.last);
}

void _expectVisible(WidgetTester tester, CommandPaletteEntry entry) {
  final row = find.byWidgetPredicate((w) => w is ListTile && w.selected);
  expect(find.descendant(of: row, matching: find.text(entry.title)), findsOneWidget);
  final selected = tester.getRect(row);
  final viewport = tester.getRect(find.byType(SingleChildScrollView));
  expect(selected.top, greaterThanOrEqualTo(viewport.top - 0.01));
  expect(selected.bottom, lessThanOrEqualTo(viewport.bottom + 0.01));
  expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
      isTrue);
}

void main() {
  testWidgets('same id moves back to the top before Enter', (tester) async {
    await _selectLast(tester);
    final selected = <CommandPaletteEntry>[];
    await _show(tester, entries: _entries.reversed.toList(), onSelected: selected.add);
    _expectVisible(tester, _entries.last);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, [_entries.last]);
  });

  testWidgets('removed selection reveals the fallback row', (tester) async {
    await _selectLast(tester);
    await _show(tester, entries: _entries.take(39).toList());
    _expectVisible(tester, _entries.first);
  });

  testWidgets('extra entries moved behind other rows remain selectable', (tester) async {
    await _show(tester, entries: const [], extra: [_entries.last]);
    await _show(tester, entries: _entries.take(39).toList(), extra: [_entries.last]);
    _expectVisible(tester, _entries.last);
  });

  testWidgets('shrinking a scrolled viewport reveals the last row', (tester) async {
    await _selectLast(tester);
    await _show(tester, height: 280);
    _expectVisible(tester, _entries.last);
  });

  testWidgets('same index remains visible when preceding rows gain subtitles',
      (tester) async {
    await _selectLast(tester);
    await _show(tester, entries: [
      for (final entry in _entries.take(39))
        CommandPaletteEntry(
          id: entry.id,
          kind: entry.kind,
          title: entry.title,
          subtitle: 'Details',
        ),
      _entries.last,
    ]);
    _expectVisible(tester, _entries.last);
  });

  testWidgets('equivalent telemetry rebuild leaves manual scroll alone', (tester) async {
    await _show(tester);
    final list = find.byType(SingleChildScrollView);
    final first = find.text(_entries.first.title);
    await tester.drag(list, const Offset(0, -300));
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(first);
    expect(before.dy, lessThan(tester.getTopLeft(list).dy));
    await _show(tester, entries: [..._entries]);
    expect(tester.getTopLeft(first), before);
  });

  testWidgets('latest direction wins and queued reveals survive disposal safely',
      (tester) async {
    await _show(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    _expectVisible(tester, _entries.first);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await _show(tester, entries: const []);
    expect(find.byType(ListTile), findsNothing);
    await _show(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
