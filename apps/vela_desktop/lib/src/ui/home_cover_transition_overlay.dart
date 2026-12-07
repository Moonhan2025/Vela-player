import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// Handle returned by [HomeCoverTransitionOverlay.show] so callers or tests can
/// inspect or cancel the transition cleanly.
class HomeCoverTransitionHandle {
  HomeCoverTransitionHandle._(this._entry);

  final OverlayEntry _entry;
  bool _dismissed = false;

  /// Whether the overlay entry is still mounted in its host [Overlay].
  bool get isActive => !_dismissed && _entry.mounted;

  /// Removes the overlay entry safely (idempotent).
  void dismiss() {
    if (_dismissed) return;
    _dismissed = true;
    if (_entry.mounted) {
      _entry.remove();
    }
  }
}

/// Experimental non-blocking zoom + fade-out cover transition inserted into the
/// root [Overlay] when a home shelf card is clicked.
///
/// The playback open callback is dispatched synchronously at 0ms by the caller;
/// this layer only renders a brief pure-[IgnorePointer] visual bridge (~220ms)
/// and removes its [OverlayEntry] and disposes its controller upon completion
/// or early teardown.
class HomeCoverTransitionOverlay {
  const HomeCoverTransitionOverlay._();

  static const Duration defaultDuration = Duration(milliseconds: 220);

  /// Inserts a non-blocking cover zoom+fade transition into [overlay].
  /// Returns `null` if [overlay] is null/unmounted or [sourceRect] is empty.
  static HomeCoverTransitionHandle? show({
    required OverlayState? overlay,
    required Rect sourceRect,
    File? coverFile,
    bool alignTopCenter = false,
    Color accentColor = const Color(0xFFFB7299),
    BorderRadiusGeometry borderRadius = const BorderRadius.all(
      Radius.circular(6),
    ),
    Duration duration = defaultDuration,
    VoidCallback? onCompleted,
  }) {
    if (overlay == null || !overlay.mounted || sourceRect.isEmpty) {
      return null;
    }
    late final HomeCoverTransitionHandle handle;
    final entry = OverlayEntry(
      builder: (context) => _HomeCoverTransitionLayer(
        sourceRect: sourceRect,
        coverFile: coverFile,
        alignTopCenter: alignTopCenter,
        accentColor: accentColor,
        borderRadius: borderRadius,
        duration: duration,
        onFinished: () {
          handle.dismiss();
          onCompleted?.call();
        },
      ),
    );
    handle = HomeCoverTransitionHandle._(entry);
    overlay.insert(entry);
    return handle;
  }
}

class _HomeCoverTransitionLayer extends StatefulWidget {
  const _HomeCoverTransitionLayer({
    required this.sourceRect,
    required this.coverFile,
    required this.alignTopCenter,
    required this.accentColor,
    required this.borderRadius,
    required this.duration,
    required this.onFinished,
  });

  final Rect sourceRect;
  final File? coverFile;
  final bool alignTopCenter;
  final Color accentColor;
  final BorderRadiusGeometry borderRadius;
  final Duration duration;
  final VoidCallback onFinished;

  @override
  State<_HomeCoverTransitionLayer> createState() =>
      _HomeCoverTransitionLayerState();
}

class _HomeCoverTransitionLayerState extends State<_HomeCoverTransitionLayer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: widget.duration,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_handleStatus);
    _controller.forward();
  }

  void _handleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_finished) {
      _finished = true;
      widget.onFinished();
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
    final coverFile = widget.coverFile;
    return Positioned.fill(
      child: IgnorePointer(
        key: const ValueKey<String>('home-cover-transition-overlay'),
        child: Stack(
          children: <Widget>[
            Positioned.fromRect(
              rect: widget.sourceRect,
              child: AnimatedBuilder(
                animation: _curved,
                builder: (context, child) {
                  final t = _curved.value;
                  final scale = 1.0 + 0.16 * t;
                  final opacity = (1.0 - t).clamp(0.0, 1.0);
                  return Opacity(
                    opacity: opacity,
                    child: Transform.scale(
                      scale: scale,
                      alignment: Alignment.center,
                      child: child,
                    ),
                  );
                },
                child: ClipRRect(
                  borderRadius: widget.borderRadius,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: const Color(0xFF1B1D23),
                      borderRadius: widget.borderRadius,
                      border: Border.all(
                        color: widget.accentColor.withValues(alpha: 0.45),
                      ),
                    ),
                    child: coverFile == null
                        ? const ColoredBox(color: Color(0xFF1B1D23))
                        : Image.file(
                            coverFile,
                            fit: BoxFit.cover,
                            alignment: widget.alignTopCenter
                                ? Alignment.topCenter
                                : Alignment.center,
                            errorBuilder: (_, _, _) =>
                                const ColoredBox(color: Color(0xFF1B1D23)),
                          ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
