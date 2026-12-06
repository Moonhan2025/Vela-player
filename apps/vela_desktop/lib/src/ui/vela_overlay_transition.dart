// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import 'appearance_tokens_ext.dart';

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
    this.enterDuration = const Duration(milliseconds: 160),
    this.exitDuration = const Duration(milliseconds: 120),
    this.reduceMotionDuration,
    this.enterCurve = Curves.easeOutCubic,
    this.exitCurve = Curves.easeInCubic,
    this.beginScale = 0.97,
    this.beginOffset = const Offset(0, 0.015),
    this.opacityOnly = false,
  });

  final Widget child;
  final bool visible;
  final bool animateOnMount;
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
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.enterDuration,
    reverseDuration: widget.exitDuration,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: widget.enterCurve,
    reverseCurve: widget.exitCurve,
  );
  bool _initialized = false;

  /// Exposed for tests verifying 0% idle wakeup.
  bool get isAnimating => _controller.isAnimating;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_handleStatus);
  }

  void _handleStatus(AnimationStatus status) {
    if ((status == AnimationStatus.dismissed ||
            status == AnimationStatus.completed) &&
        mounted) {
      setState(() {});
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final tokens = VelaAppearanceScope.of(context);
    final enter = widget.effectiveEnterDuration(tokens);
    final exit = widget.effectiveExitDuration(tokens);
    _controller.duration = enter;
    _controller.reverseDuration = exit;

    if (!_initialized) {
      _initialized = true;
      if (!widget.visible) {
        _controller.value = 0.0;
      } else if (!widget.animateOnMount || enter == Duration.zero) {
        _controller.value = 1.0;
      } else {
        _controller.forward(from: 0.0);
      }
      return;
    }

    if (tokens.reduceMotion && _controller.isAnimating) {
      final target = widget.visible ? 1.0 : 0.0;
      final activeDuration = widget.visible ? enter : exit;
      if (activeDuration == Duration.zero) {
        _controller.value = target;
      }
    }
  }

  @override
  void didUpdateWidget(VelaOverlayTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    final tokens = VelaAppearanceScope.of(context);
    final enter = widget.effectiveEnterDuration(tokens);
    final exit = widget.effectiveExitDuration(tokens);
    _controller.duration = enter;
    _controller.reverseDuration = exit;

    if (widget.visible != oldWidget.visible) {
      if (widget.visible) {
        if (enter == Duration.zero) {
          _controller.value = 1.0;
        } else {
          _controller.forward();
        }
      } else {
        if (exit == Duration.zero) {
          _controller.value = 0.0;
        } else {
          _controller.reverse();
        }
      }
    }
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_handleStatus);
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible && _controller.isDismissed) {
      return const SizedBox.shrink();
    }
    final tokens = VelaAppearanceScope.of(context);
    if (tokens.reduceMotion) {
      final enter = widget.effectiveEnterDuration(tokens);
      final exit = widget.effectiveExitDuration(tokens);
      final duration = widget.visible ? enter : exit;
      if (duration == Duration.zero && widget.visible) {
        return widget.child;
      }
      return IgnorePointer(
        ignoring: !widget.visible,
        child: FadeTransition(opacity: _controller, child: widget.child),
      );
    }

    Widget result = widget.child;
    if (!widget.opacityOnly && widget.beginOffset != Offset.zero) {
      result = SlideTransition(
        position: _curved.drive(
          Tween<Offset>(begin: widget.beginOffset, end: Offset.zero),
        ),
        child: result,
      );
    }
    if (!widget.opacityOnly && widget.beginScale != 1.0) {
      result = ScaleTransition(
        scale: _curved.drive(
          Tween<double>(begin: widget.beginScale, end: 1.0),
        ),
        child: result,
      );
    }
    return IgnorePointer(
      ignoring: !widget.visible,
      child: FadeTransition(opacity: _curved, child: result),
    );
  }
}
