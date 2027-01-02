import 'package:flutter/widgets.dart';

import '../motion/vela_spring_motion.dart';

/// Positions the existing ShellPausedBadge. Hiding the OSD moves the badge;
/// only the shell decides whether the badge itself is present.
class PauseBadgePosition extends StatefulWidget {
  const PauseBadgePosition({
    super.key,
    required this.osdVisible,
    required this.child,
  });

  final bool osdVisible;
  final Widget child;

  @override
  State<PauseBadgePosition> createState() => _PauseBadgePositionState();
}

class _PauseBadgePositionState extends State<PauseBadgePosition>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 200);
  late final _ticker = createTicker(_tick);
  double _from = 0, _bottom = 0, _target = 0;
  bool _active = false, _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(PauseBadgePosition oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _sync() {
    final active = TickerMode.valuesOf(context).enabled;
    final reduced = VelaMotionPolicy.of(context).reduced;
    final target = widget.osdVisible ? 94.0 : 12.0;
    if (!active || reduced || !_active) {
      _ticker.stop();
      _from = _bottom = _target = target;
      _ready = active && reduced;
      // Normal badge entry starts at opacity zero. Wait for the first
      // advancing frame before allowing a tap, even on a paused clock.
      if (active && !reduced) _ticker.start();
    } else if (target != _target) {
      _from = _bottom;
      _target = target;
      _ticker.stop();
      if (_from != _target || !_ready) _ticker.start();
    }
    _active = active;
  }

  void _tick(Duration elapsed) {
    if (elapsed == Duration.zero) return;
    final done = _from == _target || elapsed >= _duration;
    if (done) _ticker.stop();
    setState(() {
      _ready = true;
      _bottom = done
          ? _target
          : _from +
                (_target - _from) *
                    Curves.easeOutCubic.transform(
                      elapsed.inMicroseconds / _duration.inMicroseconds,
                    );
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Positioned(
    right: 25,
    bottom: _bottom,
    child: !_active
        ? const SizedBox.shrink()
        : ExcludeFocus(
            excluding: !_ready,
            child: IgnorePointer(ignoring: !_ready, child: widget.child),
          ),
  );
}
