import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';

SpringDescription toSpringDescription(VelaSpringSpec spec) =>
    SpringDescription(mass: spec.mass, stiffness: spec.stiffness, damping: spec.damping);

TickerFuture animateWithVelaSpring(
  AnimationController controller, {
  required double target,
  VelaSpringSpec spec = VelaMotionTokens.snappy,
  bool motionDisabled = false,
  double? velocity,
  Tolerance? tolerance,
}) {
  if (motionDisabled ||
      (controller.value == target && (velocity ?? controller.velocity) == 0)) {
    controller.value = target;
    return TickerFuture.complete();
  }
  return controller.animateWith(
    SpringSimulation(
      toSpringDescription(spec),
      controller.value,
      target,
      velocity ?? controller.velocity,
      tolerance: tolerance ?? const Tolerance(distance: .001, velocity: .03),
      snapToEnd: true,
    ),
  );
}

class VelaMotionPolicy {
  const VelaMotionPolicy._(this.reduced, this.isLite);
  factory VelaMotionPolicy.of(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return VelaMotionPolicy._(
      tokens.reduceMotion || (MediaQuery.maybeDisableAnimationsOf(context) ?? false),
      tokens.qualityTier == VisualQualityTier.lite,
    );
  }

  final bool reduced;
  final bool isLite;
  bool get allowBouncy => !reduced && !isLite;
  bool get allowShimmer => !reduced && !isLite;
  bool get allowFirstScreenStagger => !reduced && !isLite;
  bool get allowMatchedFlight => !reduced && !isLite;
  bool get allowSmoothWheel => !reduced && !isLite;
  VelaSpringSpec get microSpring => allowBouncy ? VelaMotionTokens.bouncy : controlSpring;
  VelaSpringSpec get controlSpring => VelaMotionTokens.snappy;
  VelaSpringSpec get transitionSpring => VelaMotionTokens.smooth;
  Duration _duration(int ms) => reduced ? Duration.zero : Duration(milliseconds: ms);
  Duration get themeDuration => _duration(VelaMotionTokens.themeTransitionMs);
  Duration get hoverDuration => _duration(VelaMotionTokens.hoverFeedbackMs);
  Duration get fadeInDuration => _duration(160);
}

class VelaTactilePress extends StatefulWidget {
  const VelaTactilePress({
    super.key,
    this.pressedScale = .965,
    this.hoverLift = -2,
    this.enabled = true,
    this.enableHoverLift = true,
    required this.child,
  });
  final double pressedScale;
  final double hoverLift;
  final bool enabled;
  final bool enableHoverLift;
  final Widget child;

  @override
  State<VelaTactilePress> createState() => _PressState();
}

class _PressState extends State<VelaTactilePress> with TickerProviderStateMixin {
  late final _press = AnimationController.unbounded(vsync: this);
  late final _hover = AnimationController(vsync: this);
  late VelaMotionPolicy _policy;
  int? _pointer;

  void _lift(bool inside) {
    if (widget.enableHoverLift && widget.enabled && !_policy.reduced) {
      _hover.animateTo(
        inside ? 1 : 0,
        duration: _policy.hoverDuration,
        curve: Curves.easeOut,
      );
    }
  }

  void _down(PointerDownEvent event) {
    if (_pointer != null ||
        !widget.enabled ||
        _policy.reduced ||
        event.buttons != kPrimaryButton) {
      return;
    }
    _pointer = event.pointer;
    final modality = event.kind == PointerDeviceKind.touch
        ? InputModality.touch
        : InputModality.pointer;
    if (modality == InputModality.touch) _lift(false);
    animateWithVelaSpring(_press, target: 1, spec: _policy.controlSpring);
  }

  void _up(PointerEvent event) {
    if (event.pointer != _pointer) return;
    _pointer = null;
    animateWithVelaSpring(_press, target: 0, spec: _policy.microSpring);
  }

  @override
  Widget build(BuildContext context) {
    _policy = VelaMotionPolicy.of(context);
    if (!widget.enabled || _policy.reduced || !TickerMode.valuesOf(context).enabled) {
      _pointer = null;
      _press.value = 0;
      _hover.value = 0;
    } else if (!widget.enableHoverLift) {
      _hover.value = 0;
    }
    return MouseRegion(
      opaque: false,
      onEnter: (e) {
        if (e.kind == PointerDeviceKind.mouse) _lift(true);
      },
      onExit: (_) => _lift(false),
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: _down,
        onPointerUp: _up,
        onPointerCancel: _up,
        child: AnimatedBuilder(
          animation: Listenable.merge([_press, _hover]),
          child: widget.child,
          builder: (_, child) => Transform.translate(
            offset: Offset(0, _hover.value * widget.hoverLift),
            child: Transform.scale(
              scale: 1 + _press.value * (widget.pressedScale - 1),
              child: child,
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _press.dispose();
    _hover.dispose();
    super.dispose();
  }
}

class VelaSpringSwitchThumb extends StatefulWidget {
  const VelaSpringSwitchThumb({
    super.key,
    required this.value,
    this.size = 16,
    this.child,
  });
  final bool value;
  final double size;
  final Widget? child;

  @override
  State<VelaSpringSwitchThumb> createState() => _ThumbState();
}

class _ThumbState extends State<VelaSpringSwitchThumb>
    with SingleTickerProviderStateMixin {
  double get _target => widget.value ? 1 : 0;
  late final _progress = AnimationController.unbounded(vsync: this, value: _target);

  @override
  void didUpdateWidget(VelaSpringSwitchThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      final policy = VelaMotionPolicy.of(context);
      animateWithVelaSpring(
        _progress,
        target: _target,
        spec: policy.microSpring,
        motionDisabled: policy.reduced,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (VelaMotionPolicy.of(context).reduced || !TickerMode.valuesOf(context).enabled) {
      _progress.value = _target;
    }
    return AnimatedBuilder(
      animation: _progress,
      builder: (_, child) => Align(
        alignment: AlignmentDirectional(2 * _progress.value - 1, 0),
        child: child,
      ),
      child:
          widget.child ??
          Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: VelaAppearanceScope.of(context).onAccentColor,
            ),
          ),
    );
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }
}

enum _Effect { chart, card, popover, image }

class VelaStaggeredBarReveal extends StatelessWidget {
  const VelaStaggeredBarReveal({super.key, required this.index, required this.child});
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) => _Entrance(_Effect.chart, child, index: index);
}

class VelaFirstScreenStagger extends StatelessWidget {
  const VelaFirstScreenStagger({
    super.key,
    required this.index,
    required this.itemKey,
    required this.child,
  });
  static const maxAnimatedIndex = 12;
  final int index;
  final Object itemKey;
  final Widget child;

  @override
  Widget build(BuildContext context) => _Entrance(
    _Effect.card,
    child,
    index: index,
    itemKey: itemKey,
    key: ValueKey(itemKey),
  );
}

class VelaAnchoredSpringPopover extends StatelessWidget {
  const VelaAnchoredSpringPopover({
    super.key,
    this.alignment = Alignment.topCenter,
    this.borderRadius = VelaVisualTokensFlutterX.dialogRadius,
    required this.child,
  });
  final Alignment alignment;
  final BorderRadius borderRadius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return _Entrance(
      _Effect.popover,
      Container(
        decoration: tokens
            .glassRimDecoration(borderRadius)
            .copyWith(
              color: tokens.elevatedSurfaceColor,
              boxShadow: [
                ...tokens.elevatedDropShadows,
                if (!tokens.oledPureBlack)
                  BoxShadow(
                    color: tokens.accentColor.withValues(alpha: .06),
                    blurRadius: 10,
                  ),
              ],
            ),
        child: child,
      ),
      alignment: alignment,
    );
  }
}

class VelaImageFadeIn extends StatelessWidget {
  const VelaImageFadeIn({
    super.key,
    required this.child,
    this.ready = true,
    this.wasSynchronouslyLoaded = false,
  });
  final Widget child;
  final bool ready;
  final bool wasSynchronouslyLoaded;

  static Widget frameBuilder(
    BuildContext context,
    Widget child,
    int? frame,
    bool wasSynchronouslyLoaded,
  ) => VelaImageFadeIn(
    ready: frame != null,
    wasSynchronouslyLoaded: wasSynchronouslyLoaded,
    child: child,
  );

  @override
  Widget build(BuildContext context) => ready
      ? _Entrance(_Effect.image, child, immediate: wasSynchronouslyLoaded)
      : Opacity(opacity: 0, child: child);
}

class _Entrance extends StatefulWidget {
  const _Entrance(
    this.effect,
    this.child, {
    super.key,
    this.index = 0,
    this.itemKey,
    this.immediate = false,
    this.alignment = Alignment.center,
  });
  final _Effect effect;
  final Widget child;
  final int index;
  final Object? itemKey;
  final bool immediate;
  final Alignment alignment;

  @override
  State<_Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<_Entrance> with SingleTickerProviderStateMixin {
  // A page owns at most its twelve opening slots. Neither recycled children
  // nor new page data replacing a slot should replay the entrance.
  static final _played = Expando<Map<int, Object?>>();
  late final _progress = AnimationController(vsync: this);
  Timer? _delay;
  bool _started = false;

  @override
  Widget build(BuildContext context) {
    final policy = VelaMotionPolicy.of(context);
    final card = widget.effect == _Effect.card;
    final chart = widget.effect == _Effect.chart;
    final index = widget.index;
    var immediate =
        widget.immediate ||
        policy.reduced ||
        !TickerMode.valuesOf(context).enabled ||
        ((card || chart) && !policy.allowFirstScreenStagger);
    if (card && !_started) {
      final owner =
          Scrollable.maybeOf(context) ?? PageStorage.maybeOf(context) ?? View.of(context);
      final slots = _played[owner] ??= <int, Object?>{};
      if (index < 0 ||
          index >= VelaFirstScreenStagger.maxAnimatedIndex ||
          slots.containsKey(index) ||
          slots.containsValue(widget.itemKey)) {
        immediate = true;
      } else {
        slots[index] = widget.itemKey;
      }
    }
    if (immediate) {
      _delay?.cancel();
      _progress.value = 1;
    } else if (!_started) {
      void start() {
        if (chart) {
          const duration = Duration(milliseconds: VelaMotionTokens.chartRevealMs);
          _progress.animateTo(1, duration: duration, curve: _chartCurve);
        } else if (widget.effect == _Effect.image) {
          _progress.animateTo(1, duration: policy.fadeInDuration, curve: Curves.easeOut);
        } else {
          animateWithVelaSpring(_progress, target: 1, spec: policy.controlSpring);
        }
      }

      if ((card || chart) && index > 0) {
        _delay = Timer(Duration(milliseconds: index * (card ? 20 : 12)), start);
      } else {
        start();
      }
    }
    _started = true;
    return AnimatedBuilder(
      animation: _progress,
      child: widget.child,
      builder: (_, child) {
        final t = _progress.value;
        if (chart) {
          return Transform.scale(
            scaleY: t,
            alignment: Alignment.bottomCenter,
            child: child,
          );
        }
        return Opacity(
          opacity: t,
          child: switch (widget.effect) {
            _Effect.popover => Transform.scale(
              scale: .94 + .06 * t,
              alignment: widget.alignment,
              child: child,
            ),
            _Effect.card => Transform.translate(
              offset: Offset(0, 8 * (1 - t)),
              child: child,
            ),
            _ => child,
          },
        );
      },
    );
  }

  @override
  void dispose() {
    _delay?.cancel();
    _progress.dispose();
    super.dispose();
  }
}

final _chartCurve = _ChartCurve();

class _ChartCurve extends Curve {
  final _spring = SpringSimulation(toSpringDescription(VelaMotionTokens.snappy), 0, 1, 0);
  @override
  double transformInternal(double t) =>
      _spring.x(t * VelaMotionTokens.chartRevealMs / 1000);
}

class VelaSkeletonShimmer extends StatefulWidget {
  const VelaSkeletonShimmer({
    super.key,
    required this.active,
    this.mediaVisible = false,
    this.borderRadius = VelaVisualTokensFlutterX.controlRadius,
    this.child,
  });
  final bool active;
  final bool mediaVisible;
  final BorderRadius borderRadius;
  final Widget? child;

  @override
  State<VelaSkeletonShimmer> createState() => _SkeletonState();
}

class _SkeletonState extends State<VelaSkeletonShimmer> with SingleTickerProviderStateMixin {
  late final _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));
  bool _enabled = false;

  @override
  void deactivate() {
    _enabled = false;
    _pulse.stop();
    super.deactivate();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _enabled = widget.active && !widget.mediaVisible &&
        VelaMotionPolicy.of(context).allowShimmer && TickerMode.valuesOf(context).enabled;
    if (!_enabled) _pulse.stop();
    if (!widget.active) return widget.child ?? const SizedBox.shrink();
    final tokens = VelaAppearanceScope.of(context);
    return _SkeletonBoundary(this, child: CustomPaint(
      painter: _SkeletonPaint(this, tokens.controlFillColor, tokens.accentSoftColor),
      child: widget.child,
    ));
  }
}

class _SkeletonBoundary extends RepaintBoundary {
  const _SkeletonBoundary(this.state, {super.child});
  final _SkeletonState state;
  @override
  RenderRepaintBoundary createRenderObject(BuildContext context) => _SkeletonBox(state);
}

class _SkeletonBox extends RenderRepaintBoundary {
  _SkeletonBox(this.state);
  final _SkeletonState state;
  @override
  OffsetLayer updateCompositedLayer({required OffsetLayer? oldLayer}) =>
      oldLayer ?? _SkeletonLayer(this);
}

// An outer repaint detaches this layer even when its picture is retained.
class _SkeletonLayer extends OffsetLayer {
  _SkeletonLayer(this.box);
  final _SkeletonBox box;
  final _changes = <bool Function()>[];
  Size? _size;
  bool _queued = false;
  @override
  void detach() {
    super.detach();
    _changes.clear();
    _size = null;
    if (box.state._enabled) _schedule();
  }

  @override
  void updateSubtreeNeedsAddToScene() {
    super.updateSubtreeNeedsAddToScene();
    // The framework already visits each layer here, even on retained frames.
    if (!box.state._enabled) {
      _size = null;
    } else if (!_queued && (_size != box.size || _changes.any((f) => f()))) {
      _schedule();
    }
  }

  void _schedule() {
    if (_queued) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      _changes.clear();
      final state = box.state;
      if (!state._enabled || !state.mounted) return;
      _size = attached ? box.size : null;
      final visible = _size != null && !box.size.isEmpty && _visible();
      if (visible && !state._pulse.isAnimating) state._pulse.repeat(reverse: true);
      if (!visible && state._pulse.isAnimating) state._pulse.stop();
    });
  }

  bool _visible() {
    var rect = offset & box.size;
    ContainerLayer child = this;
    while (child.parent?.parent != null) {
      final layer = child.parent!;
      if (layer is OpacityLayer && layer.alpha == 0) return false;
      final clip = layer.describeClipBounds();
      if (clip != null) {
        _changes.add(() => layer.describeClipBounds() != clip);
        rect = rect.intersect(clip);
      } else if (layer is OffsetLayer && layer is! TransformLayer) {
        rect = rect.shift(layer.offset);
      } else {
        if (layer is TransformLayer) {
          final previous = layer.transform;
          _changes.add(() => layer.transform != previous);
        }
        final matrix = Matrix4.identity();
        layer.applyTransform(child, matrix);
        rect = MatrixUtils.transformRect(matrix, rect);
      }
      if (rect.isEmpty) return false;
      child = layer;
    }
    final view = owner;
    return view is RenderView && rect.overlaps(Offset.zero & view.size);
  }
}

class _SkeletonPaint extends CustomPainter {
  _SkeletonPaint(this.state, this.base, this.tint) : super(repaint: state._pulse);
  final _SkeletonState state;
  final Color base, tint;
  @override
  void paint(Canvas canvas, Size size) {
    final t = state._enabled ? state._pulse.value * .08 : 0.0;
    canvas.drawRRect(
      state.widget.borderRadius.toRRect(Offset.zero & size),
      Paint()..color = Color.lerp(base, tint, t)!,
    );
  }

  @override
  bool shouldRepaint(_SkeletonPaint oldDelegate) => true;
}
