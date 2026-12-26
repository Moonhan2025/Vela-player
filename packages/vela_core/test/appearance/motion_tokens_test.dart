import 'dart:math';

import 'package:test/test.dart';
import 'package:vela_core/vela_core.dart';

void main() {
  test('input modalities and timings are stable', () {
    expect(InputModality.values, [
      InputModality.pointer,
      InputModality.touch,
      InputModality.focusNav,
    ]);
    expect(VelaMotionTokens.themeTransitionMs, 280);
    expect(VelaMotionTokens.pageTransitionMs, 220);
    expect(VelaMotionTokens.hoverFeedbackMs, 140);
    expect(VelaMotionTokens.chartRevealMs, 360);
    expect(VelaMotionTokens.reduceMotionFadeMs, 110);
  });

  test('spring presets keep their physical parameters and damping ratios', () {
    for (final (spring, stiffness, damping, ratio) in const [
      (VelaMotionTokens.snappy, 460.0, 42.0, 0.979),
      (VelaMotionTokens.smooth, 280.0, 33.5, 1.001),
      (VelaMotionTokens.bouncy, 360.0, 28.0, 0.738),
    ]) {
      expect(spring.mass, 1.0);
      expect(spring.stiffness, stiffness);
      expect(spring.damping, damping);
      final critical = 2 * sqrt(spring.mass * spring.stiffness);
      expect(spring.damping / critical, closeTo(ratio, 0.001));
    }
  });
}
