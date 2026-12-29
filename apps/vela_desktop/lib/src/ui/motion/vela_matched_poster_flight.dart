import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart'
    show RenderFractionalTranslation, RenderOffstage, RenderOpacity, RenderTransform, RenderView;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../appearance_tokens_ext.dart';
import 'vela_spring_motion.dart';

// Smoothstep caps travel at 1.5 times the average velocity and reaches
// both ends at rest. The controller value is the actual travel fraction.
class _PosterTravel extends Curve {
  const _PosterTravel();

  @override
  double transformInternal(double t) => t * t * (3 - 2 * t);
}

class VelaPosterFlightScope
    extends InheritedNotifier<VelaPosterFlightController> {
  const VelaPosterFlightScope({
    super.key,
    required VelaPosterFlightController controller,
    required super.child,
  }) : super(notifier: controller);

  /// Non-subscribing lookup that reads the controller without registering an
  /// [InheritedWidget] dependency on the caller's [BuildContext].
  static VelaPosterFlightController? readOf(BuildContext context) => context
      .getInheritedWidgetOfExactType<VelaPosterFlightScope>()
      ?.notifier;

  static VelaPosterFlightController? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<VelaPosterFlightScope>()
      ?.notifier;

  static VelaPosterFlightController of(BuildContext context) =>
      maybeOf(context)!;
}

Rect? _globalRect(BuildContext context, {bool landing = false}) {
  if (!context.mounted) return null;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) {
    return null;
  }
  // The detail page may be scaled down on the first frame. Measure the
  // poster at rest, preserving scroll offsets and the outer window transform.
  Matrix4? resting;
  if (landing) {
    context.visitAncestorElements((element) {
      if (element.widget.key != VelaPosterFlightTarget.entranceScaleKey) {
        return true;
      }
      final scale = element.findRenderObject();
      if (scale is RenderTransform && scale.child != null) {
        resting = scale.getTransformTo(null)
          ..multiply(box.getTransformTo(scale.child));
      }
      return false;
    });
  }
  final rect = MatrixUtils.transformRect(
    resting ?? box.getTransformTo(null),
    Offset.zero & box.size,
  );
  if (!rect.isFinite || rect.isEmpty) return null;

  // The drawer wraps the target in opposite translations. The inner
  // transform moves its child, not its own bounds. Test viewport clips in
  // the moving drawer, then map the surviving area back to the anchor.
  var visible = rect;
  Offset? toAnchor;
  if (landing && box is RenderOpacity && box.parent is RenderTransform) {
    final inner = box.child;
    if (inner is RenderTransform && inner.child != null) {
      final poster = inner.child!;
      visible = MatrixUtils.transformRect(poster.getTransformTo(null), Offset.zero & poster.size);
      toAnchor = rect.topLeft - visible.topLeft;
    }
  }
  RenderObject child = box;
  for (var parent = child.parent; parent != null; parent = child.parent) {
    if (parent is RenderView) return rect.overlaps(Offset.zero & parent.size) ? rect : null;
    if (parent is RenderOffstage && parent.offstage) return null;
    if (parent is RenderFractionalTranslation && toAnchor != null) {
      visible = visible.shift(toAnchor);
      toAnchor = null;
    }
    final clip = parent.describeApproximatePaintClip(child);
    if (clip != null) {
      visible = visible.intersect(MatrixUtils.transformRect(parent.getTransformTo(null), clip));
      if (visible.isEmpty) return null;
    }
    child = parent;
  }
  return null;
}

class VelaPosterFlightController extends ChangeNotifier
    with WidgetsBindingObserver {

  final ValueNotifier<bool> _transitioning = ValueNotifier<bool>(false);
  final List<VoidCallback> _settledCallbacks = <VoidCallback>[];
  int _generation = 0;
  Timer? _deadline;
  OverlayEntry? _overlay;
  AnimationController? _progress;
  String? _key;
  late Rect _source;
  late BorderRadius _sourceRadius;
  ImageProvider? _image;
  late Color _color;
  bool _disposed = false;
  _VelaPosterFlightTargetState? _target;

  ValueListenable<bool> get transitioningListenable => _transitioning;
  bool get isTransitioning => !_disposed && _transitioning.value;
  int get generationId => _generation;
  bool get isFlying => _progress != null;
  bool get hasActiveOverlay => _overlay != null;
  String? get hiddenTargetWorkKey => _target == null ? null : _key;

  /// Runs [callback] immediately when idle, or once after the active transition
  /// finishes or cancels. Queued callbacks are discarded on [dispose].
  void whenSettled(VoidCallback callback) {
    if (_disposed) return;
    if (!isTransitioning) {
      callback();
      return;
    }
    _settledCallbacks.add(callback);
  }

  int captureSource({
    required String workKey,
    required BuildContext sourceContext,
    ImageProvider? imageProvider,
    BorderRadius borderRadius = VelaVisualTokensFlutterX.posterRadius,
    Color? placeholderColor,
  }) {
    // Keyboard activation still supersedes a pending pointer capture, but
    // has no pointer origin. Leave the page entrance to WorkspaceEntrance.
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    if (_disposed ||
        keys.contains(LogicalKeyboardKey.enter) ||
        keys.contains(LogicalKeyboardKey.numpadEnter) ||
        keys.contains(LogicalKeyboardKey.space) ||
        workKey.isEmpty ||
        !sourceContext.mounted ||
        !TickerMode.valuesOf(sourceContext).enabled ||
        !VelaMotionPolicy.of(sourceContext).allowMatchedFlight) {
      cancelActiveFlight();
      return 0;
    }
    final rect = _globalRect(sourceContext);
    if (rect == null) {
      cancelActiveFlight();
      return 0;
    }
    _clearFlight(settle: false);
    _source = rect;
    _sourceRadius = borderRadius;
    _key = workKey;
    _image = imageProvider;
    _color =
        placeholderColor ??
        VelaAppearanceScope.of(sourceContext).cardSurfaceColor;
    WidgetsBinding.instance.addObserver(this);
    _insertFrozenSourceOverlay(sourceContext);
    if (_overlay == null) {
      cancelActiveFlight();
      return 0;
    }
    if (!_transitioning.value) _transitioning.value = true;
    _deadline = Timer(const Duration(milliseconds: 420), cancelActiveFlight);
    notifyListeners();
    return _generation;
  }

  void _insertFrozenSourceOverlay(BuildContext sourceContext) {
    final overlay = Overlay.maybeOf(sourceContext, rootOverlay: true);
    final host = overlay?.context.findRenderObject();
    if (overlay == null || host is! RenderBox || !host.attached) return;
    final from = Rect.fromPoints(
      host.globalToLocal(_source.topLeft),
      host.globalToLocal(_source.bottomRight),
    );
    final provider = _image;
    final radius = _sourceRadius;
    final color = _color;
    final entry = _overlay = OverlayEntry(
      builder: (_) => Positioned(
        left: from.left,
        top: from.top,
        width: from.width,
        height: from.height,
        child: IgnorePointer(
          child: RepaintBoundary(
            child: ClipRRect(
              borderRadius: radius,
              child: ColoredBox(
                color: color,
                child: provider == null
                    ? null
                    : Image(
                        image: provider,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        gaplessPlayback: true,
                        filterQuality: FilterQuality.medium,
                        errorBuilder: (_, _, _) => const SizedBox.expand(),
                      ),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
  }

  void _landAt(_VelaPosterFlightTargetState target, int generation) {
    if (_generation != generation || _target != target || !target.mounted) {
      return;
    }
    final context = target.context;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final destination = _globalRect(context, landing: true);
    final host = overlay?.context.findRenderObject();
    if (overlay == null ||
        destination == null ||
        host is! RenderBox ||
        !host.attached ||
        !VelaMotionPolicy.of(context).allowMatchedFlight) {
      cancelActiveFlight();
      return;
    }
    Rect local(Rect rect) => Rect.fromPoints(
      host.globalToLocal(rect.topLeft),
      host.globalToLocal(rect.bottomRight),
    );
    final from = local(_source);
    final to = local(destination);
    final duration = target.widget.duration;
    final endRadius = target.widget.borderRadius;
    final provider = _image;
    final startX = from.width / to.width, startY = from.height / to.height;
    _deadline?.cancel();
    _deadline = Timer(const Duration(milliseconds: 650), cancelActiveFlight);
    // Replace the stationary Frame-1 source overlay with the animated flight
    // starting at t = 0 (exact same source rect) for zero blank frames.
    _overlay?.remove();
    _overlay?.dispose();
    _overlay = null;
    final progress = _progress = AnimationController(vsync: overlay);
    // Scrolling and ancestor clips can change without rebuilding the target.
    // Follow the flight's existing ticks only, after layout has committed.
    progress.addListener(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_generation != generation || _target != target || !target.mounted) return;
        if (_globalRect(target.context, landing: true) == null) cancelActiveFlight();
      });
    });
    final entry = _overlay = OverlayEntry(
      builder: (_) => Positioned(
        left: 0,
        top: 0,
        width: to.width,
        height: to.height,
        child: IgnorePointer(
          child: AnimatedBuilder(
            animation: progress,
            child: RepaintBoundary(
              child: ClipRRect(
                borderRadius: endRadius,
                child: ColoredBox(
                  color: _color,
                  child: provider == null
                      ? null
                      : Image(
                          image: provider,
                          fit: BoxFit.cover,
                          alignment: Alignment.topCenter,
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.medium,
                          errorBuilder: (_, _, _) => const SizedBox.expand(),
                        ),
                ),
              ),
            ),
            builder: (_, child) {
              final t = progress.value;
              final dx = from.left + (to.left - from.left) * t;
              final dy = from.top + (to.top - from.top) * t;
              final sx = startX + (1 - startX) * t;
              final sy = startY + (1 - startY) * t;
              return Transform(
                alignment: Alignment.topLeft,
                transform: Matrix4.translationValues(dx, dy, 0)
                  ..scaleByDouble(sx, sy, 1, 1),
                child: child,
              );
            },
          ),
        ),
      ),
    );
    overlay.insert(entry);
    // Flutter completes animateTo strictly after its duration. Include the
    // exact landing tick so the target and input unlock on that same frame.
    final travelTime = duration > Duration.zero
        ? duration - const Duration(microseconds: 1)
        : Duration.zero;
    progress
        .animateTo(1, duration: travelTime, curve: const _PosterTravel())
        .then<void>((_) {
          if (_generation == generation) cancelActiveFlight();
        });
    notifyListeners();
  }

  @override
  void didChangeMetrics() => cancelActiveFlight();

  void _flushSettledCallbacks() {
    if (_settledCallbacks.isEmpty) return;
    final pending = List<VoidCallback>.of(_settledCallbacks);
    _settledCallbacks.clear();
    for (final callback in pending) {
      if (_disposed) break;
      callback();
    }
  }

  void _clearFlight({required bool settle, bool fromDispose = false}) {
    _generation++;
    final hadActive =
        _key != null ||
        _overlay != null ||
        _progress != null ||
        _target != null;
    if (hadActive) {
      WidgetsBinding.instance.removeObserver(this);
      _deadline?.cancel();
      _deadline = null;
      _overlay?.remove();
      _overlay?.dispose();
      _overlay = null;
      _progress?.dispose();
      _progress = null;
      _key = null;
      _image = null;
      _target = null;
    }
    if (fromDispose) {
      _settledCallbacks.clear();
      if (_transitioning.value) _transitioning.value = false;
      if (hadActive &&
          SchedulerBinding.instance.schedulerPhase !=
              SchedulerPhase.persistentCallbacks) {
        notifyListeners();
      }
      return;
    }
    if (!settle || _disposed) return;
    if (!hadActive && !_transitioning.value && _settledCallbacks.isEmpty) {
      return;
    }
    void emit() {
      if (_disposed) return;
      final idle = _key == null;
      if (idle && _transitioning.value) _transitioning.value = false;
      if (hadActive) notifyListeners();
      if (idle) _flushSettledCallbacks();
    }
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) => emit());
    } else {
      emit();
    }
  }

  void cancelActiveFlight() => _clearFlight(settle: true);

  @override
  void dispose() {
    _clearFlight(settle: false, fromDispose: true);
    _disposed = true;
    _transitioning.dispose();
    super.dispose();
  }
}

class VelaPosterFlightTarget extends StatefulWidget {
  static const entranceScaleKey = ValueKey('workspace-entrance-scale');

  const VelaPosterFlightTarget({
    super.key,
    required this.workKey,
    required this.child,
    this.borderRadius = VelaVisualTokensFlutterX.posterRadius,
    this.duration = const Duration(milliseconds: 280),
  });

  final String workKey;
  final Widget child;
  final BorderRadius borderRadius;
  final Duration duration;

  @override
  State<VelaPosterFlightTarget> createState() => _VelaPosterFlightTargetState();
}

class _VelaPosterFlightTargetState extends State<VelaPosterFlightTarget> {
  VelaPosterFlightController? _controller;

  void _release() {
    final controller = _controller;
    if (controller != null && controller._target == this) {
      controller.cancelActiveFlight();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = VelaPosterFlightScope.maybeOf(context);
    if (controller != _controller) {
      _release();
      _controller = controller;
    }
    if (controller != null &&
        controller._key == widget.workKey &&
        VelaMotionPolicy.of(context).allowMatchedFlight &&
        TickerMode.valuesOf(context).enabled) {
      if (controller._target == null) {
        controller._target = this;
        final generation = controller.generationId;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          controller._landAt(this, generation);
        });
      }
    } else {
      _release();
    }
    return Opacity(
      opacity: controller?._target == this ? 0 : 1,
      child: widget.child,
    );
  }

  @override
  void deactivate() {
    _release();
    super.deactivate();
  }
}
