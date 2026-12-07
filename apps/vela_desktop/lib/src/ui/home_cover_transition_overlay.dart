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
    if (identical(HomeCoverTransitionOverlay._activeHandle, this)) {
      HomeCoverTransitionOverlay._activeHandle = null;
    }
    if (_entry.mounted) {
      _entry.remove();
    }
  }
}

/// Non-blocking zoom + fade-out cover transition inserted into the root
/// [Overlay] when a home shelf card is clicked.
///
/// The playback open callback is dispatched synchronously at 0ms by the caller;
/// this layer wraps its GPU-friendly [FadeTransition] + [ScaleTransition] tree
/// in a [RepaintBoundary] (200ms, `Curves.easeOutQuart`), reuses an already
/// decoded [ImageProvider] when available, and removes its [OverlayEntry]
/// cleanly on completion, rapid replacement, or early host teardown.
class HomeCoverTransitionOverlay {
  const HomeCoverTransitionOverlay._();

  static const Duration defaultDuration = Duration(milliseconds: 200);
  static HomeCoverTransitionHandle? _activeHandle;

  /// Inserts a non-blocking cover zoom+fade transition into [overlay].
  /// Returns `null` if [overlay] is null/unmounted or [sourceRect] is empty.
  static HomeCoverTransitionHandle? show({
    required OverlayState? overlay,
    required Rect sourceRect,
    File? coverFile,
    ImageProvider? coverImageProvider,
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
    _activeHandle?.dismiss();
    _activeHandle = null;

    late final HomeCoverTransitionHandle handle;
    final entry = OverlayEntry(
      builder: (context) => _HomeCoverTransitionLayer(
        sourceRect: sourceRect,
        coverFile: coverFile,
        coverImageProvider: coverImageProvider,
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
    _activeHandle = handle;
    overlay.insert(entry);
    return handle;
  }
}

class _HomeCoverTransitionLayer extends StatefulWidget {
  const _HomeCoverTransitionLayer({
    required this.sourceRect,
    required this.coverFile,
    required this.coverImageProvider,
    required this.alignTopCenter,
    required this.accentColor,
    required this.borderRadius,
    required this.duration,
    required this.onFinished,
  });

  final Rect sourceRect;
  final File? coverFile;
  final ImageProvider? coverImageProvider;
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
    curve: Curves.easeOutQuart,
  );
  late final Animation<double> _cardScale = _curved.drive(
    Tween<double>(begin: 1.0, end: 1.12),
  );
  late final Animation<double> _cardOpacity = _curved.drive(
    Tween<double>(begin: 1.0, end: 0.0),
  );
  late final Animation<double> _scrimOpacity = _controller.drive(
    TweenSequence<double>(<TweenSequenceItem<double>>[
      TweenSequenceItem<double>(
        tween: Tween<double>(begin: 0.0, end: 0.42).chain(
          CurveTween(curve: Curves.easeOut),
        ),
        weight: 35,
      ),
      TweenSequenceItem<double>(
        tween: Tween<double>(begin: 0.42, end: 0.0).chain(
          CurveTween(curve: Curves.easeInOutCubic),
        ),
        weight: 65,
      ),
    ]),
  );
  bool _finished = false;

  @override
  void initState() {
    super.initState();
    _controller.addStatusListener(_handleStatus);
    _controller.forward();
  }

  void _handleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_finished && mounted) {
      _finished = true;
      widget.onFinished();
    }
  }

  @override
  void dispose() {
    _finished = true;
    _controller.removeStatusListener(_handleStatus);
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ImageProvider? imageProvider = widget.coverImageProvider ??
        (widget.coverFile != null ? FileImage(widget.coverFile!) : null);
    return Positioned.fill(
      child: RepaintBoundary(
        child: IgnorePointer(
          key: const ValueKey<String>('home-cover-transition-overlay'),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              FadeTransition(
                opacity: _scrimOpacity,
                child: const ColoredBox(color: Color(0xFF0A0B0F)),
              ),
              Positioned.fromRect(
                rect: widget.sourceRect,
                child: FadeTransition(
                  opacity: _cardOpacity,
                  child: ScaleTransition(
                    scale: _cardScale,
                    alignment: Alignment.center,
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
                        child: imageProvider == null
                            ? const ColoredBox(color: Color(0xFF1B1D23))
                            : Image(
                                image: imageProvider,
                                fit: BoxFit.cover,
                                alignment: widget.alignTopCenter
                                    ? Alignment.topCenter
                                    : Alignment.center,
                                gaplessPlayback: true,
                                errorBuilder: (_, _, _) =>
                                    const ColoredBox(color: Color(0xFF1B1D23)),
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
