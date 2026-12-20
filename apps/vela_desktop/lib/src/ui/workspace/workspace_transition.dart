import 'package:flutter/widgets.dart';

import '../appearance_tokens_ext.dart';
import 'workspace_models.dart';

bool workspaceMotionDisabled(BuildContext context) =>
    VelaAppearanceScope.of(context).reduceMotion ||
    MediaQuery.disableAnimationsOf(context) ||
    !TickerMode.valuesOf(context).enabled;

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
  late final _progress = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
  );
  bool? _visible;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (workspaceMotionDisabled(context) ||
        (_visible == null && widget.identity is WorkspaceTab)) {
      _progress.value = 1;
    } else if (_visible != true) {
      _progress.forward(from: 0);
    }
    _visible = visible;
  }

  @override
  void didUpdateWidget(WorkspaceEntrance oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identity != widget.identity &&
        !workspaceMotionDisabled(context)) {
      _progress.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _progress,
    child: widget.child,
    builder: (context, child) {
      final t = Curves.easeOutCubic.transform(_progress.value);
      return Transform.scale(
        scale: .985 + .015 * t,
        child: Opacity(opacity: t, child: child),
      );
    },
  );
}

/// The indicator alone is recreated when animations are disabled mid-slide.
class WorkspacePill extends StatelessWidget {
  const WorkspacePill({
    super.key,
    required this.index,
    required this.count,
    required this.vertical,
    required this.decoration,
    this.padding = EdgeInsets.zero,
  });
  final int index;
  final int count;
  final bool vertical;
  final Decoration decoration;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) {
    final disabled = workspaceMotionDisabled(context);
    final position = 2 * index / (count - 1) - 1;
    return TweenAnimationBuilder<double>(
      key: ValueKey(disabled),
      duration: disabled ? Duration.zero : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      tween: Tween(end: position),
      child: Padding(
        padding: padding,
        child: DecoratedBox(decoration: decoration),
      ),
      builder: (context, value, child) => FractionallySizedBox(
        widthFactor: vertical ? 1 : 1 / count,
        heightFactor: vertical ? 1 / count : 1,
        alignment: vertical
            ? Alignment(0, value)
            : AlignmentDirectional(value, 0),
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
    this.durationMs = 220,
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
  WorkspaceTransition? _previous;
  int _direction = 0;
  bool _reduced = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = workspaceMotionDisabled(context);
    if (_reduced) {
      _previous = null;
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
    _controller.duration = Duration(
      milliseconds: widget.durationMs + widget.delayMs,
    );
    _controller.forward(from: 0);
  }

  @override
  void dispose() {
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
        final delay = widget.delayMs / (widget.durationMs + widget.delayMs);
        final t = old == null
            ? 1.0
            : Interval(
                delay,
                1,
                curve: Curves.easeOutCubic,
              ).transform(_controller.value);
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
