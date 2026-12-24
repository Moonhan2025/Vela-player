import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/playback_orchestrator/index.dart';
import 'workspace/workspace_transition.dart';

/// Stage loading state. Safe to place above the native video cutout.
class PlaybackLoadingOverlay extends StatelessWidget {
  const PlaybackLoadingOverlay({
    super.key,
    required this.openingMediaNotifier,
    this.suppressed = false,
  });

  final ValueListenable<MediaOpeningState> openingMediaNotifier;
  final bool suppressed;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ValueListenableBuilder<MediaOpeningState>(
        valueListenable: openingMediaNotifier,
        builder: (context, state, _) {
          return _LoadingFade(opening: state.isOpening, suppressed: suppressed);
        },
      ),
    );
  }
}

class _LoadingFade extends StatefulWidget {
  const _LoadingFade({required this.opening, required this.suppressed});
  final bool opening;
  final bool suppressed;

  @override
  State<_LoadingFade> createState() => _LoadingFadeState();
}

class _LoadingFadeState extends State<_LoadingFade>
    with SingleTickerProviderStateMixin {
  late final _opacity = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 160),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_LoadingFade oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.opening != oldWidget.opening ||
        widget.suppressed != oldWidget.suppressed) {
      _sync();
    }
  }

  void _sync() {
    if (widget.suppressed || workspaceMotionDisabled(context)) {
      _opacity.value = widget.opening && !widget.suppressed ? 1 : 0;
    } else if (widget.opening) {
      _opacity.forward();
    } else {
      _opacity.reverse();
    }
  }

  @override
  void dispose() {
    _opacity.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _opacity,
    builder: (context, child) {
      if (!widget.opening && _opacity.isDismissed) {
        return const SizedBox.shrink();
      }
      return Opacity(
        key: widget.suppressed
            ? const ValueKey('playback-loading-suppressed-opacity')
            : const ValueKey('playback-loading-opacity'),
        opacity: Curves.easeOutCubic.transform(_opacity.value),
        child: child,
      );
    },
    child: Center(
      child: Semantics(
        label: '加载中',
        excludeSemantics: true,
        child: SizedBox(
          key: const ValueKey<String>('playback-loading-spinner'),
          width: 28,
          height: 28,
          child: CircularProgressIndicator(
            value: .75,

            strokeWidth: 2.2,
            color: Colors.white.withValues(alpha: 0.82),
          ),
        ),
      ),
    ),
  );
}
