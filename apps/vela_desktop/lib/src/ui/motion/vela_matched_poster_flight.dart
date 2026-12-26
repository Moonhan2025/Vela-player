import 'dart:async';

import 'package:flutter/rendering.dart' show RenderTransform;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'vela_spring_motion.dart';

class VelaPosterFlightScope
    extends InheritedNotifier<VelaPosterFlightController> {
  const VelaPosterFlightScope({
    super.key,
    required VelaPosterFlightController controller,
    required super.child,
  }) : super(notifier: controller);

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
  // The detail page is still scaled down on the first frame. Measure the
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
  return rect.isFinite && !rect.isEmpty ? rect : null;
}

class VelaPosterFlightController extends ChangeNotifier
    with WidgetsBindingObserver {
  int _generation = 0;
  Timer? _deadline;
  OverlayEntry? _overlay;
  AnimationController? _progress;
  String? _key;
  late Rect _source;
  ImageProvider? _image;
  late Color _color;
  bool _disposed = false;
  _VelaPosterFlightTargetState? _target;

  int get generationId => _generation;
  bool get isFlying => _progress != null;
  bool get hasActiveOverlay => _overlay != null;
  String? get hiddenTargetWorkKey => _target == null ? null : _key;

  int captureSource({
    required String workKey,
    required BuildContext sourceContext,
    ImageProvider? imageProvider,
    // Kept for existing callers. The flight uses the target's static clip.
    BorderRadius borderRadius = VelaVisualTokensFlutterX.posterRadius,
    Color? placeholderColor,
  }) {
    cancelActiveFlight();
    // Keyboard activation still supersedes a pending pointer capture, but
    // has no pointer origin. Leave the page entrance to WorkspaceEntrance.
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    if (_disposed ||
        keys.contains(LogicalKeyboardKey.enter) ||
        keys.contains(LogicalKeyboardKey.numpadEnter) ||
        keys.contains(LogicalKeyboardKey.space) ||
        workKey.isEmpty ||
        !sourceContext.mounted ||
        !VelaMotionPolicy.of(sourceContext).allowMatchedFlight) {
      return 0;
    }
    final rect = _globalRect(sourceContext);
    if (rect == null) return 0;
    _source = rect;
    _key = workKey;
    _image = imageProvider;
    _color =
        placeholderColor ??
        VelaAppearanceScope.of(sourceContext).cardSurfaceColor;
    WidgetsBinding.instance.addObserver(this);
    _deadline = Timer(const Duration(milliseconds: 420), cancelActiveFlight);
    notifyListeners();
    return _generation;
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
    final endRadius = target.widget.borderRadius;
    final provider = _image;
    final startX = from.width / to.width, startY = from.height / to.height;
    _deadline?.cancel();
    _deadline = Timer(const Duration(milliseconds: 650), cancelActiveFlight);
    final progress = _progress = AnimationController(vsync: overlay);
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
                          gaplessPlayback: true,
                          filterQuality: FilterQuality.low,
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
    // Keep the 400 ms landing budget with the tighter handoff tolerance.
    const spring = VelaMotionTokens.smooth;
    const rate = 480 / 400;
    animateWithVelaSpring(
      progress,
      target: 1,
      spec: VelaSpringSpec(
        spring.mass,
        spring.stiffness * rate * rate,
        spring.damping * rate,
      ),
      tolerance: const Tolerance(distance: .005, velocity: .08),
    ).then<void>((_) {
      if (_generation == generation) cancelActiveFlight();
    });
    notifyListeners();
  }

  @override
  void didChangeMetrics() => cancelActiveFlight();

  void cancelActiveFlight() {
    _generation++;
    if (_key == null) return;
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
    if (_disposed) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed) notifyListeners();
      });
    } else {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    cancelActiveFlight();
    _disposed = true;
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
  });

  final String workKey;
  final Widget child;
  final BorderRadius borderRadius;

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
