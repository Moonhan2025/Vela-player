import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/motion/vela_smooth_wheel_scroll.dart';

Widget _host(
  Widget child, {
  bool lite = false,
  bool reduced = false,
  bool system = false,
}) => MediaQuery(
  data: MediaQueryData(disableAnimations: system),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: VelaAppearanceScope(
      tokens: VelaVisualTokens.fromPreferences(
        AppearancePreferences.defaults.copyWith(
          reduceMotion: reduced,
          qualityTier: lite
              ? VisualQualityTier.lite
              : VisualQualityTier.balanced,
        ),
      ),
      child: child,
    ),
  ),
);

void main() {
  for (final hz in [60, 120, 144]) {
    testWidgets('running wheel makes progress during repeated input at $hz Hz', (
      t,
    ) async {
      final controller = ScrollController(initialScrollOffset: 600);
      addTearDown(controller.dispose);
      await t.pumpWidget(
        _host(
          VelaSmoothWheelScroll(
            controller: controller,
            child: ListView.builder(
              controller: controller,
              itemCount: 120,
              itemExtent: 50,
              itemBuilder: (_, _) => const SizedBox.expand(),
            ),
          ),
        ),
      );
      final frame = Duration(microseconds: (1000000 / hz).round());
      void wheel(double step) => t.binding.handlePointerEvent(
        PointerScrollEvent(
          position: const Offset(60, 60),
          kind: PointerDeviceKind.mouse,
          scrollDelta: Offset(0, step),
        ),
      );
      Future<List<double>> burst(double step) async {
        final trace = [controller.offset];
        for (int i = 0; i < 12; i++) {
          wheel(step);
          await t.pump(frame);
          trace.add(controller.offset);
        }
        return trace;
      }

      final forward = await burst(40);
      await t.pumpAndSettle(frame);
      final settled = controller.offset;
      final again = await burst(40);
      final reverse = await burst(-40);
      await t.pumpAndSettle(frame);
      final end = controller.offset;
      debugPrint(
        'WHEEL hz=$hz forward=$forward settled=$settled again=$again reverse=$reverse end=$end',
        wrapWidth: 4096,
      );
      expect(settled, closeTo(1080, .001));
      expect(end, closeTo(reverse.first - 480, .001));
      for (final trace in [forward, again, reverse]) {
        final sign = identical(trace, reverse) ? -1 : 1;
        expect((trace[1] - trace[0]) * sign, greaterThanOrEqualTo(0));
        for (int i = 2; i < trace.length; i++) {
          expect(
            (trace[i] - trace[i - 1]) * sign,
            greaterThan(0),
            reason: 'frame $i stalled during burst',
          );
        }
      }
    });
  }
}
