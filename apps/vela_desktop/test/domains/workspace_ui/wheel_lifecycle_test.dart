import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';

Widget host(Widget child) => MediaQuery(
  data: const MediaQueryData(),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(qualityTier: VisualQualityTier.balanced),
      ),
      child: child,
    ),
  ),
);

void main() {
  for (final count in [1, 12]) {
    testWidgets('one continuous wheel activity for $count signals', (tester) async {
      final controller = ScrollController(initialScrollOffset: 600);
      addTearDown(controller.dispose);
      int starts = 0, updates = 0, ends = 0;
      final order = StringBuffer();
      await tester.pumpWidget(host(NotificationListener<ScrollNotification>(
        onNotification: (event) {
          if (event.depth != 0) return false;
          if (event is ScrollStartNotification) {
            starts++;
            order.write('S');
          } else if (event is ScrollUpdateNotification) {
            updates++;
            order.write('U');
          } else if (event is ScrollEndNotification) {
            ends++;
            order.write('E');
          }
          return false;
        },
        child: VelaSmoothWheelScroll(
          controller: controller,
          child: ListView.builder(
            controller: controller,
            itemCount: 120,
            itemExtent: 50,
            itemBuilder: (_, _) => const SizedBox.expand(),
          ),
        ),
      )));
      const frame = Duration(microseconds: 8333);
      final trace = [controller.offset];
      for (var i = 0; i < count; i++) {
        tester.binding.handlePointerEvent(PointerScrollEvent(
          position: const Offset(60, 60),
          kind: PointerDeviceKind.mouse,
          scrollDelta: Offset(0, 480.0 / count),
        ));
        await tester.pump(frame);
        trace.add(controller.offset);
      }
      await tester.pumpAndSettle(frame);
      debugPrint('LIFECYCLE signals=$count starts=$starts updates=$updates ends=$ends '
          'offset=${controller.offset} trace=$trace order=$order', wrapWidth: 4096);
      expect(controller.offset, closeTo(1080, .001));
      expect(updates, greaterThan(1));
      expect(controller.position.isScrollingNotifier.value, isFalse);
      expect([starts, ends], [1, 1], reason: 'one uninterrupted wheel sequence');
      expect(order.toString(), matches(RegExp(r'^SU+E$')));
    });
  }
}
