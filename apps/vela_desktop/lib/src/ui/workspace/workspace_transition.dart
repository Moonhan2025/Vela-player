import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../motion/vela_matched_poster_flight.dart';
import '../motion/vela_spring_motion.dart';
import 'workspace_models.dart';

bool workspaceMotionDisabled(BuildContext context) =>
    VelaMotionPolicy.of(context).reduced ||
    !TickerMode.valuesOf(context).enabled;

// Rescale physical time while retaining the damping ratio and page budget.
VelaSpringSpec _timed(VelaSpringSpec spring, double rate) => VelaSpringSpec(
  spring.mass,
  spring.stiffness * rate * rate,
  spring.damping * rate,
);

void _enter(AnimationController progress, int durationMs) {
  progress.value = 0;
  animateWithVelaSpring(
    progress,
    target: 1,
    velocity: 0,
    spec: _timed(
      VelaMotionTokens.smooth,
      durationMs > 0 ? 480 / durationMs : 1,
    ),
    motionDisabled: durationMs <= 0,
    tolerance: const Tolerance(distance: .004, velocity: .25),
  );
}

/// Retained panes restart on activation without replacing their state.
class WorkspaceEntrance extends StatefulWidget {
  const WorkspaceEntrance({
    super.key,
    required this.identity,
    required this.child,
  });
  final Object identity;
  final Widget child;

  @override
  State<WorkspaceEntrance> createState() => _WorkspaceEntranceState();
}

class _WorkspaceEntranceState extends State<WorkspaceEntrance>
    with SingleTickerProviderStateMixin {
  static const int _flightSyncedFadeMs = 300;

  late final _progress = AnimationController(vsync: this);
  late final _scale = Tween<double>(begin: .985, end: 1).animate(_progress);
  late final _flightFade = _progress.drive(CurveTween(curve: Curves.easeIn));
  bool? _visible;
  bool _skipScale = false;

  void _startEntrance() {
    final flightActive =
        VelaPosterFlightScope.readOf(context)?.isTransitioning ?? false;
    // One main-stage tree: retire the previous page immediately. On a quick
    // reversal keep the live spring instead of flashing back to transparent.
    if (_progress.isAnimating && !_skipScale && !flightActive) return;
    _skipScale = flightActive;
    _enter(
      _progress,
      flightActive ? _flightSyncedFadeMs : VelaMotionTokens.pageTransitionMs,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (workspaceMotionDisabled(context) ||
        (_visible == null && widget.identity is WorkspaceTab)) {
      _skipScale = false;
      _progress.value = 1;
    } else if (_visible != true) {
      _startEntrance();
    }
    _visible = visible;
  }

  @override
  void didUpdateWidget(WorkspaceEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != widget.identity &&
        !workspaceMotionDisabled(context)) {
      _startEntrance();
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: _skipScale ? _flightFade : _progress,
    child: ScaleTransition(
      key: VelaPosterFlightTarget.entranceScaleKey,
      scale: _skipScale ? kAlwaysCompleteAnimation : _scale,
      child: RepaintBoundary(child: widget.child),
    ),
  );
}

/// Interruptible selection indicator shared by the rail and the top capsule.
class WorkspacePill extends StatelessWidget {
  const WorkspacePill({
    super.key,
    required this.index,
    required this.count,
    required this.vertical,
    required this.decoration,
    this.padding = EdgeInsets.zero,
  }) : _builder = null, _child = null;

  /// Let unequal-width segments interpolate their actual button bounds.
  const WorkspacePill.measured({
    super.key,
    required this.index,
    required this.count,
    required Widget Function(double, Widget) this._builder,
    required Widget this._child,
  }) : vertical = false,
       padding = EdgeInsets.zero,
       decoration = const BoxDecoration();

  final Widget Function(double, Widget)? _builder;
  final Widget? _child;
  final int index;
  final int count;
  final bool vertical;
  final Decoration decoration;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => _PillSlide(
    position: count <= 1 ? 0 : 2 * index / (count - 1) - 1,
    disabled: workspaceMotionDisabled(context),
    pill: this,
  );
}

class _PillSlide extends StatefulWidget {
  const _PillSlide({
    required this.position,
    required this.disabled,
    required this.pill,
  });
  final double position;
  final bool disabled;
  final WorkspacePill pill;
  @override
  State<_PillSlide> createState() => _PillSlideState();
}

class _PillSlideState extends State<_PillSlide>
    with SingleTickerProviderStateMixin {
  late final _position = AnimationController.unbounded(
    vsync: this,
    value: widget.position,
  );
  @override
  void didUpdateWidget(_PillSlide oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.position != oldWidget.position ||
        widget.disabled != oldWidget.disabled) {
      animateWithVelaSpring(
        _position,
        target: widget.position,
        motionDisabled: widget.disabled,
        spec: _timed(VelaMotionTokens.snappy, 400 / 180),
        tolerance: const Tolerance(distance: .004, velocity: .25),
      );
    }
  }

  @override
  void dispose() {
    _position.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pill = widget.pill;
    final measured = pill._builder;
    if (measured != null) {
      return AnimatedBuilder(
        animation: _position,
        child: pill._child,
        builder: (_, child) => measured(
          (_position.value + 1) * (pill.count - 1) / 2,
          child!,
        ),
      );
    }
    return AnimatedBuilder(
      animation: _position,
      child: Padding(
        padding: pill.padding,
        child: DecoratedBox(decoration: pill.decoration),
      ),
      builder: (context, child) => FractionallySizedBox(
        widthFactor: pill.vertical ? 1 : 1 / pill.count,
        heightFactor: pill.vertical ? 1 / pill.count : 1,
        alignment: pill.vertical
            ? Alignment(0, _position.value)
            : AlignmentDirectional(_position.value, 0),
        child: child,
      ),
    );
  }
}

/// One interrupted transition keeps at most two trees. The outgoing one
/// cannot handle input, gain focus, or duplicate screen reader announcements.
class WorkspaceTransition extends StatefulWidget {
  const WorkspaceTransition({
    super.key,
    required this.identity,
    required this.index,
    required this.child,
    this.distance = 24,
    this.durationMs = VelaMotionTokens.pageTransitionMs,
    this.delayMs = 0,
    this.incomingKey,
    this.expand = true,
    this.alwaysFromRight = false,
    this.exitDistance,
    this.sizeToIncoming = false,
  });

  final Object identity;
  final int index;
  final Widget child;
  final double distance;
  final int durationMs;
  final int delayMs;
  final Key? incomingKey;
  final bool expand;
  final bool alwaysFromRight;
  final double? exitDistance;

  /// Let AnimatedSize follow the new content while the old layer fades out.
  final bool sizeToIncoming;

  @override
  State<WorkspaceTransition> createState() => _WorkspaceTransitionState();
}

class _WorkspaceTransitionState extends State<WorkspaceTransition>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this, value: 1)
    ..addStatusListener((status) {
      if (status == AnimationStatus.completed && _previous != null) {
        setState(() => _previous = null);
      }
    });
  Timer? _delay;
  WorkspaceTransition? _previous;
  int _direction = 0;
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = workspaceMotionDisabled(context);
    if (_reduced) {
      _previous = null;
      _delay?.cancel();
      _controller.stop();
    }
  }

  @override
  void didUpdateWidget(WorkspaceTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.identity == oldWidget.identity) return;
    if (_reduced || widget.identity is WorkspaceTab) return;
    _previous = oldWidget;
    _direction = widget.alwaysFromRight
        ? 1
        : (widget.index - oldWidget.index).sign;
    _delay?.cancel();
    if (widget.delayMs <= 0) {
      _enter(_controller, widget.durationMs);
    } else {
      _controller.value = 0;
      _delay = Timer(
        Duration(milliseconds: widget.delayMs),
        () => _enter(_controller, widget.durationMs),
      );
    }
  }

  @override
  void dispose() {
    _delay?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.identity is WorkspaceTab) {
      return WorkspaceEntrance(identity: widget.identity, child: widget.child);
    }
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final old = _previous;
        final t = old == null ? 1.0 : _controller.value;
        Widget layer(WorkspaceTransition view, bool outgoing) => KeyedSubtree(
          key: ValueKey(view.identity),
          child: ExcludeFocus(
            excluding: outgoing,
            child: ExcludeSemantics(
              excluding: outgoing,
              child: IgnorePointer(
                ignoring: outgoing,
                child: Transform.translate(
                  key: outgoing ? null : widget.incomingKey,
                  offset: Offset(
                    _direction *
                        (outgoing
                            ? -t * (widget.exitDistance ?? widget.distance)
                            : (1 - t) * widget.distance),
                    0,
                  ),
                  child: Opacity(
                    opacity: outgoing ? 1 - t : t,
                    child: TickerMode(enabled: !outgoing, child: view.child),
                  ),
                ),
              ),
            ),
          ),
        );
        return Stack(
          fit: widget.expand ? StackFit.expand : StackFit.loose,
          alignment: Alignment.bottomLeft,
          children: [
            if (old != null)
              if (widget.sizeToIncoming)
                Positioned(top: 0, left: 0, right: 0, child: layer(old, true))
              else
                layer(old, true),
            layer(widget, false),
          ],
        );
      },
    );
  }
}
