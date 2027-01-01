// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_desktop/src/ui/vela_toast.dart';

VelaToastMessage _message(
  VoidCallback action, {
  int id = 1,
  bool multiple = false,
  Duration duration = const Duration(seconds: 10),
}) => VelaToastMessage(
  id: id,
  title: '在线播放失败',
  kind: VelaToastKind.error,
  duration: duration,
  actionLabel: multiple ? null : 'Retry',
  onAction: multiple ? null : action,
  actions: multiple
      ? [(label: 'Retry', onPressed: action), (label: 'Other', onPressed: () {})]
      : const [],
);

Future<void> _render(
  WidgetTester tester,
  VelaToastMessage? message,
  VoidCallback below, {
  bool reduced = false,
}) => tester.pumpWidget(
  MaterialApp(
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(800, 600),
        disableAnimations: reduced,
      ),
      child: Scaffold(
        body: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: below,
              ),
            ),
            VelaLeftSlideToast(toast: message, positionInShell: true),
          ],
        ),
      ),
    ),
  ),
);

void main() {
  for (final multiple in [false, true]) {
    testWidgets('new pointer after dismissal reaches underlying view, multi=$multiple',
        (tester) async {
      var actions = 0;
      var taps = 0;
      void below() => taps++;
      await _render(tester, _message(() => actions++, multiple: multiple), below);
      await tester.pumpAndSettle();
      final point = tester.getCenter(find.text('Retry'));
      await _render(tester, null, below);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('Retry'), findsOneWidget);
      await tester.tapAt(point);
      expect(actions, 0);
      expect(taps, 1);
      await tester.pumpAndSettle();
      expect(find.text('Retry'), findsNothing);
    });
  }

  testWidgets('expired actions leave accessibility before the exit frame ends',
      (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      final notice = _message(() {}, duration: const Duration(seconds: 2));
      await _render(tester, notice, () {});
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.semantics.byLabel('Retry').evaluate(), hasLength(1));
      expect(find.bySemanticsLabel('Retry'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('Retry'), findsOneWidget);
      expect(find.semantics.byLabel('Retry').evaluate(), isEmpty);
      expect(find.bySemanticsLabel('Retry'), findsNothing);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('Tab skips dismissed action while its label still fades', (tester) async {
    await _render(tester, _message(() {}), () {});
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    bool ownsFocus() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<VelaLeftSlideToast>() != null;
    expect(ownsFocus(), isTrue);
    await _render(tester, null, () {});
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.text('Retry'), findsOneWidget);
    expect(ownsFocus(), isFalse);
  });

  testWidgets('dismissal during a gesture does not redirect its release', (tester) async {
    var calls = 0;
    await _render(tester, _message(() => calls++), () => calls++);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(find.text('Retry')));
    await _render(tester, null, () => calls++);
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(calls, 0);
  });

  testWidgets('a press cannot transfer to a replacement with the same label',
      (tester) async {
    var old = 0;
    var current = 0;
    var underlay = 0;
    void below() => underlay++;
    await _render(tester, _message(() => old++), below);
    await tester.pumpAndSettle();
    final gesture = await tester.startGesture(tester.getCenter(find.text('Retry')));
    await _render(tester, _message(() => current++, id: 2), below);
    await tester.pump(const Duration(milliseconds: 16));
    await gesture.up();
    await tester.pump();
    expect(old, 0);
    expect(current, 0);
    expect(underlay, 0);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(current, 1);
  });

  for (final reduced in [false, true]) {
    testWidgets('active and replacement actions run once, reduced=$reduced',
        (tester) async {
      var old = 0;
      var current = 0;
      var taps = 0;
      void below() => taps++;
      await _render(tester, _message(() => old++), below, reduced: reduced);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pump();
      if (reduced) expect(find.text('Retry'), findsNothing);
      await _render(tester, _message(() => current++, id: 2), below, reduced: reduced);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(old, 1);
      expect(current, 1);
      expect(taps, 0);
      expect(find.text('Retry'), findsNothing);
    });
  }
}
