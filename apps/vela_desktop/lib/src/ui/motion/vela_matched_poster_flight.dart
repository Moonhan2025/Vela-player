import 'dart:async';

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

Rect? _globalRect(BuildContext context) {
  if (!context.mounted) return null;
  final box = context.findRenderObject();
  if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) {
    return null;
  }
  final rect = MatrixUtils.transformRect(
    box.getTransformTo(null),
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
  late BorderRadius _radius;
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
    _radius = borderRadius;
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
    final destination = _globalRect(context);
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
    final radius = _radius;
    final endRadius = target.widget.borderRadius;
    final provider = _image;
    final progress = _progress = AnimationController(vsync: overlay);
    final entry = _overlay = OverlayEntry(
      builder: (_) => AnimatedBuilder(
        animation: progress,
        child: ColoredBox(
          color: _color,
          child: provider == null
              ? null
              : Image(
                  image: provider,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const SizedBox.expand(),
                ),
        ),
        builder: (_, child) => Positioned.fromRect(
          rect: Rect.lerp(from, to, progress.value)!,
          child: IgnorePointer(
            child: ClipRRect(
              borderRadius: BorderRadius.lerp(
                radius,
                endRadius,
                progress.value,
              )!,
              child: child,
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    animateWithVelaSpring(
      progress,
      target: 1,
      spec: VelaMotionTokens.smooth,
      tolerance: const Tolerance(distance: .02, velocity: .3),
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
