import 'package:meta/meta.dart';

enum InputModality { pointer, touch, focusNav }

@immutable
final class VelaSpringSpec {
  const VelaSpringSpec(this.mass, this.stiffness, this.damping);

  final double mass;
  final double stiffness;
  final double damping;
}

abstract final class VelaMotionTokens {
  static const snappy = VelaSpringSpec(1.0, 460.0, 42.0);
  static const smooth = VelaSpringSpec(1.0, 280.0, 33.5);
  static const bouncy = VelaSpringSpec(1.0, 360.0, 28.0);

  static const int themeTransitionMs = 280;
  static const int pageTransitionMs = 220;
  static const int hoverFeedbackMs = 140;
  static const int chartRevealMs = 360;
  static const int reduceMotionFadeMs = 110;
}
