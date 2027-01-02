import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/widgets.dart';
import 'workspace/workspace_transition.dart' show workspaceMotionDisabled;

typedef DanmakuHoverTarget = ({String id, Rect bounds});

/// Animates only the danmaku hover border: 140 ms easeOutCubic inward from
/// +3 px on enter/switch (keyed by comment id), 90 ms fade-out on leave.
class DanmakuHoverHighlight extends StatefulWidget {
  const DanmakuHoverHighlight({
    super.key, required this.hoverPoint, required this.canvasRepaint,
    required this.hitTest, required this.accent,
  });
  static const Duration enterDuration = Duration(milliseconds: 140);
  static const Duration exitDuration = Duration(milliseconds: 90);
  static const double enterExtraSpread = 3.0;
  static const double restingInflate = 1.5;
  final ValueListenable<Offset?> hoverPoint;
  final Listenable canvasRepaint;
  final DanmakuHoverTarget? Function(double x, double y) hitTest;
  final Color accent;
  @override
  State<DanmakuHoverHighlight> createState() => _DanmakuHoverHighlightState();
}

class _DanmakuHoverHighlightState extends State<DanmakuHoverHighlight>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this)..addStatusListener((status) {
    if (status == AnimationStatus.dismissed && _exiting && mounted) {
      setState(() { _exiting = false; _lastBounds = null; });
    }
  });
  final _paintRevision = ValueNotifier<int>(0);
  String? _activeId;
  Rect? _lastBounds;
  bool _exiting = false, _reduced = false, _syncQueued = false;
  bool get _shouldPaint => _activeId != null || (_exiting && _lastBounds != null);

  void _scheduleSync() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks || phase == SchedulerPhase.midFrameMicrotasks) {
      if (_syncQueued) return;
      _syncQueued = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _syncQueued = false;
        if (mounted) _syncHit(allowSetState: true);
      });
      return;
    }
    _syncHit(allowSetState: true);
  }

  void _syncHit({required bool allowSetState}) {
    final wasPainting = _shouldPaint;
    final point = widget.hoverPoint.value;
    final hit = point == null ? null : widget.hitTest(point.dx, point.dy);
    if (hit != null) {
      _lastBounds = hit.bounds;
      if (hit.id != _activeId || _exiting) {
        final isSwitch = hit.id != _activeId;
        _activeId = hit.id;
        _exiting = false;
        _controller.duration = _reduced ? Duration.zero : DanmakuHoverHighlight.enterDuration;
        if (_reduced) { _controller.value = 1.0; } else { _controller.forward(from: isSwitch ? 0.0 : _controller.value); }
      }
      _paintRevision.value++;
    } else if (_activeId != null && !_exiting) {
      _activeId = null;
      if (_reduced || _lastBounds == null) {
        _exiting = false; _lastBounds = null; _controller.value = 0.0;
      } else {
        _exiting = true;
        _controller.duration = DanmakuHoverHighlight.exitDuration;
        _controller.reverse(from: _controller.value);
      }
      _paintRevision.value++;
    }
    if (allowSetState && wasPainting != _shouldPaint && mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    widget.hoverPoint.addListener(_scheduleSync);
    widget.canvasRepaint.addListener(_scheduleSync);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduced = workspaceMotionDisabled(context);
    _syncHit(allowSetState: false);
  }

  @override
  void didUpdateWidget(covariant DanmakuHoverHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hoverPoint, widget.hoverPoint)) {
      oldWidget.hoverPoint.removeListener(_scheduleSync);
      widget.hoverPoint.addListener(_scheduleSync);
    }
    if (!identical(oldWidget.canvasRepaint, widget.canvasRepaint)) {
      oldWidget.canvasRepaint.removeListener(_scheduleSync);
      widget.canvasRepaint.addListener(_scheduleSync);
    }
    _syncHit(allowSetState: false);
  }

  @override
  void dispose() {
    widget.hoverPoint.removeListener(_scheduleSync);
    widget.canvasRepaint.removeListener(_scheduleSync);
    _controller.dispose();
    _paintRevision.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_shouldPaint) return const SizedBox.shrink();
    return CustomPaint(
      key: const ValueKey('danmaku-inline-hover-box'),
      painter: _HoverHighlightPainter(
        this, Listenable.merge([_controller, _paintRevision, widget.canvasRepaint]), widget.accent,
      ),
    );
  }
}

class _HoverHighlightPainter extends CustomPainter {
  _HoverHighlightPainter(this.state, Listenable repaint, this.accent) : super(repaint: repaint);
  final _DanmakuHoverHighlightState state;
  final Color accent;
  @override
  void paint(Canvas canvas, Size size) {
    Rect? rect = state._lastBounds;
    final point = state.widget.hoverPoint.value;
    if (!state._exiting && state._activeId != null && point != null) {
      final hit = state.widget.hitTest(point.dx, point.dy);
      if (hit != null && hit.id == state._activeId) rect = state._lastBounds = hit.bounds;
    }
    if (rect == null) return;
    final rawT = state._controller.value.clamp(0.0, 1.0);
    final t = state._exiting ? rawT : Curves.easeOutCubic.transform(rawT);
    final extra = state._exiting ? 0.0 : DanmakuHoverHighlight.enterExtraSpread * (1.0 - t);
    final rrect = RRect.fromRectAndRadius(
      rect.inflate(DanmakuHoverHighlight.restingInflate + extra), const Radius.circular(4),
    );
    final paint = Paint()..color = accent.withValues(alpha: 0.06 * t);
    canvas.drawRRect(rrect, paint);
    paint..color = accent.withValues(alpha: 0.55 * t)..style = PaintingStyle.stroke..strokeWidth = 1;
    canvas.drawRRect(rrect.deflate(0.5), paint);
  }
  @override
  bool shouldRepaint(_HoverHighlightPainter old) => old.accent != accent || old.state != state;
}
