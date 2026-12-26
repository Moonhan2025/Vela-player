import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart' show VelaMotionTokens;

import 'vela_spring_motion.dart';

class VelaSmoothWheelScroll extends StatefulWidget {
  const VelaSmoothWheelScroll({
    super.key,
    required this.controller,
    required this.child,
    this.scrollDirection = Axis.vertical,
    this.enabled = true,
  });

  final ScrollController controller;
  final Widget child;
  final Axis scrollDirection;
  final bool enabled;

  @override
  State<VelaSmoothWheelScroll> createState() => _VelaSmoothWheelScrollState();
}

class _VelaSmoothWheelScrollState extends State<VelaSmoothWheelScroll>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController.unbounded(vsync: this)
    ..addListener(_advance);
  ScrollPosition? _position;
  double _target = 0;
  double _last = 0;
  bool _jumping = false;
  bool _enabled = false;

  ScrollPosition? get _attached {
    final positions = widget.controller.positions;
    return positions.length == 1 ? positions.single : null;
  }

  void _cancel() {
    _motion.stop();
    _position = null;
  }

  @override
  void didUpdateWidget(VelaSmoothWheelScroll oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.enabled && !widget.enabled) ||
        oldWidget.controller != widget.controller ||
        oldWidget.scrollDirection != widget.scrollDirection) {
      _cancel();
    }
  }

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.kind != PointerDeviceKind.mouse) {
      _cancel();
      return;
    }
    final position = _attached;
    if (position == null ||
        !position.hasContentDimensions ||
        position.axis != widget.scrollDirection ||
        !position.physics.shouldAcceptUserOffset(position)) {
      return;
    }
    final offset = event.scrollDelta;
    final delta = widget.scrollDirection == Axis.vertical
        ? offset.dy
        : offset.dx != 0
        ? offset.dx
        : offset.dy;
    if (delta == 0) return;
    final step = axisDirectionIsReversed(position.axisDirection)
        ? -delta
        : delta;
    final current = position.pixels;
    final continuing =
        _position == position &&
        _motion.isAnimating &&
        _last == current &&
        (_target - current) * step > 0;
    final target = ((continuing ? _target : current) + step)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (target == current) {
      _cancel();
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      final velocity = continuing ? _motion.velocity : 0.0;
      _position = position;
      _last = current;
      _target = target;
      _motion.animateWith(
        SpringSimulation(
          SpringDescription.withDampingRatio(
            mass: VelaMotionTokens.snappy.mass,
            stiffness: VelaMotionTokens.snappy.stiffness,
          ),
          current,
          target,
          velocity,
          tolerance: const Tolerance(distance: .1, velocity: 4),
          snapToEnd: true,
        ),
      );
      event.respond(allowPlatformDefault: false);
    });
  }

  void _advance() {
    final position = _position;
    if (position == null ||
        position != _attached ||
        position.pixels != _last ||
        !position.hasContentDimensions) {
      _cancel();
      return;
    }
    final next = _motion.value
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (next != _last) {
      _jumping = true;
      try {
        widget.controller.jumpTo(next);
        _last = next;
      } finally {
        _jumping = false;
      }
    }
    if (next == _target || next != _motion.value) _cancel();
  }

  @override
  Widget build(BuildContext context) {
    _enabled =
        widget.enabled &&
        VelaMotionPolicy.of(context).allowSmoothWheel &&
        TickerMode.valuesOf(context).enabled;
    if (!_enabled) _cancel();
    // Hit-test before the Scrollable so the resolver sees our registration
    // first. A translucent leaf still lets the list receive all pointer hits.
    return Stack(
      fit: StackFit.passthrough,
      children: [
        NotificationListener<ScrollStartNotification>(
          onNotification: (notification) {
            if (!_jumping && notification.depth == 0 && _position != null) {
              _cancel();
            }
            return false;
          },
          child: widget.child,
        ),
        if (_enabled)
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerSignal: _signal,
              onPointerDown: (_) => _cancel(),
              onPointerPanZoomStart: (_) => _cancel(),
            ),
          ),
      ],
    );
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }
}
