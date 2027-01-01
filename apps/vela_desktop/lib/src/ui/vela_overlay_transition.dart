// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'motion/vela_spring_motion.dart';

/// Lightweight on-demand enter/exit transition wrapper for Vela overlays.
///
/// Uses a single non-repeating [AnimationController] so idle overlays cause
/// zero ticker wakeups (0% idle wakeup). Under `tokens.reduceMotion`, scale
/// and translation are disabled and transitions collapse to either an instant
/// switch or a <=80ms opacity-only fade.
class VelaOverlayTransition extends StatefulWidget {
  const VelaOverlayTransition({
    super.key,
    required this.child,
    this.visible = true,
    this.animateOnMount = true,
    this.followRoute = false,
    this.enterDuration = const Duration(milliseconds: 160),
    this.exitDuration = const Duration(milliseconds: 120),
    this.reduceMotionDuration,
    this.enterCurve = Curves.easeOutCubic,
    this.exitCurve = Curves.easeInCubic,
    this.beginScale = 0.955,
    this.beginOffset = const Offset(0, 0.015),
    this.opacityOnly = false,
  });

  final Widget child;
  final bool visible;
  final bool animateOnMount;
  final bool followRoute;
  final Duration enterDuration;
  final Duration exitDuration;

  /// Duration used when `tokens.reduceMotion` is true. Defaults to
  /// `Duration(milliseconds: 80)` when [opacityOnly] is true and
  /// `Duration.zero` otherwise, capped at 80ms.
  final Duration? reduceMotionDuration;
  final Curve enterCurve;
  final Curve exitCurve;
  final double beginScale;
  final Offset beginOffset;
  final bool opacityOnly;

  static const Duration maxReduceMotionDuration = Duration(milliseconds: 80);

  Duration effectiveEnterDuration(VelaVisualTokens tokens) {
    if (!tokens.reduceMotion) return enterDuration;
    final reduced =
        reduceMotionDuration ??
        (opacityOnly ? maxReduceMotionDuration : Duration.zero);
    return reduced > maxReduceMotionDuration
        ? maxReduceMotionDuration
        : reduced;
  }

  Duration effectiveExitDuration(VelaVisualTokens tokens) {
    if (!tokens.reduceMotion) return exitDuration;
    final reduced =
        reduceMotionDuration ??
        (opacityOnly ? maxReduceMotionDuration : Duration.zero);
    return reduced > maxReduceMotionDuration
        ? maxReduceMotionDuration
        : reduced;
  }

  @override
  State<VelaOverlayTransition> createState() => VelaOverlayTransitionState();
}

class VelaOverlayTransitionState extends State<VelaOverlayTransition>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this)
    ..addStatusListener(_settled);
  Animation<double>? _route;
  bool? _reduced;
  bool _show = false;

  bool get isAnimating => _controller.isAnimating;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(VelaOverlayTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final route = widget.followRoute ? ModalRoute.of(context)?.animation : null;
    if (_route != route) {
      _route?.removeStatusListener(_onRouteStatus);
      _route = route?..addStatusListener(_onRouteStatus);
    }
    final first = _reduced == null;
    final reduced = VelaMotionPolicy.of(context).reduced;
    final changed = _reduced != reduced;
    _reduced = reduced;
    final visible = widget.visible && _route?.status != AnimationStatus.reverse;
    if (first && (!visible || !widget.animateOnMount)) {
      _show = visible;
      _controller.value = visible ? 1 : 0;
    } else if (visible != _show || changed && isAnimating) {
      _move(visible);
    }
  }

  void _onRouteStatus(AnimationStatus status) {
    final visible = widget.visible && status.isForwardOrCompleted;
    if (_show != visible) setState(() => _move(visible));
  }

  void _move(bool visible) {
    _show = visible;
    final target = visible ? 1.0 : 0.0;
    if (_reduced!) {
      final fade =
          widget.reduceMotionDuration ??
          (widget.opacityOnly
              ? VelaOverlayTransition.maxReduceMotionDuration
              : Duration.zero);
      final limit = VelaOverlayTransition.maxReduceMotionDuration;
      // AnimationController completes strictly after its duration. Include
      // the boundary tick in the 80 ms budget.
      final capped = fade >= limit ? limit - const Duration(microseconds: 1) : fade;
      _controller.animateTo(target, duration: capped);
      return;
    }
    final duration = visible ? widget.enterDuration : widget.exitDuration;
    if (duration <= Duration.zero) {
      _controller.value = target;
      return;
    }
    // Scale physical time without changing damping ratio. The snappy
    // spring reaches rest within 480 ms at its native speed.
    const spring = VelaMotionTokens.snappy;
    final rate = 480000 / duration.inMicroseconds;
    animateWithVelaSpring(
      _controller,
      target: target,
      spec: VelaSpringSpec(
        spring.mass,
        spring.stiffness * rate * rate,
        spring.damping * rate,
      ),
    );
  }

  void _settled(AnimationStatus status) {
    if (mounted && !_show && !isAnimating) setState(() {});
  }

  @override
  void dispose() {
    _route?.removeStatusListener(_onRouteStatus);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_show && !isAnimating) return const SizedBox.shrink();
    Widget result = widget.child;
    if (!_reduced! && !widget.opacityOnly) {
      if (widget.beginOffset != Offset.zero) {
        result = SlideTransition(
          position: _controller.drive(
            Tween<Offset>(begin: widget.beginOffset, end: Offset.zero),
          ),
          child: result,
        );
      }
      if (widget.beginScale != 1.0) {
        result = ScaleTransition(
          scale: _controller.drive(
            Tween<double>(begin: widget.beginScale, end: 1),
          ),
          child: result,
        );
      }
    }
    return IgnorePointer(
      ignoring: !_show,
      child: FadeTransition(opacity: _controller, child: result),
    );
  }
}
