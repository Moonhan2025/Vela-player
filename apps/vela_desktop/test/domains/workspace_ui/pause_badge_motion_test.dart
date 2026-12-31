import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/shell/shell_stage_badges.dart';

Widget _host(VoidCallback tap, {bool reduced = false, bool system = false}) =>
    MediaQuery(
      data: MediaQueryData(disableAnimations: system),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: VelaAppearanceScope(
          tokens: VelaVisualTokens.fromPreferences(
            AppearancePreferences.defaults.copyWith(reduceMotion: reduced),
          ),
          child: Center(child: ShellPausedBadge(onTap: tap)),
        ),
      ),
    );

double _entryOpacity(WidgetTester t) {
  final outer = find.byWidgetPredicate((w) => w is Opacity || w is FadeTransition).first;
  final layer = t.widget(outer);
  return layer is Opacity ? layer.opacity : (layer as FadeTransition).opacity.value;
}

void main() {
  for (final system in [false, true]) {
    testWidgets('pause badge visible on first reduced frame, system=$system', (t) async {
      var taps = 0;
      await t.pumpWidget(_host(() => taps++, reduced: !system, system: system));
      final opacity = _entryOpacity(t);
      debugPrint('pause reduced first-frame alpha=$opacity');
      expect(opacity, 1);
      final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      addTearDown(mouse.removePointer);
      await mouse.moveTo(t.getCenter(find.byType(ShellPausedBadge)));
      await t.pump();
      expect(t.binding.transientCallbackCount, 0);
      expect(t.getSize(find.byType(CustomPaint)), const Size(58, 56));
      for (final transform in t.widgetList<Transform>(find.byType(Transform))) {
        expect(transform.transform.entry(0, 0), 1);
      }
      await t.tap(find.byType(ShellPausedBadge));
      expect(taps, 1);
    });
  }

  testWidgets('switching to reduced motion settles a running entry', (t) async {
    await t.pumpWidget(_host(() {}));
    await t.pump(const Duration(milliseconds: 60));
    expect(_entryOpacity(t), inExclusiveRange(0, 1));
    await t.pumpWidget(_host(() {}, reduced: true));
    expect(_entryOpacity(t), 1);
    expect(t.binding.transientCallbackCount, 0);
    await t.pumpWidget(_host(() {}));
    expect(_entryOpacity(t), 1);
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
  });

  testWidgets('hover releases on exit and switching policy settles the scale', (t) async {
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    await t.pumpWidget(_host(() {}));
    await t.pumpAndSettle();
    final badge = find.byType(ShellPausedBadge);
    double scale() => t.renderObject<RenderBox>(find.byType(CustomPaint))
        .getTransformTo(t.renderObject(badge)).entry(0, 0);
    await mouse.moveTo(t.getCenter(badge));
    await t.pumpAndSettle();
    expect(scale(), closeTo(1.05, .001));
    await mouse.moveTo(Offset.zero);
    await t.pumpAndSettle();
    expect(scale(), 1);
    await mouse.moveTo(t.getCenter(badge));
    await t.pump();
    await t.pump(const Duration(milliseconds: 45));
    expect(scale(), inExclusiveRange(1, 1.05));
    await t.pumpWidget(_host(() {}, reduced: true));
    expect(scale(), 1);
    await t.pumpAndSettle();
    expect(t.binding.transientCallbackCount, 0);
  });
}
