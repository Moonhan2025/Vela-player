import 'package:flutter/foundation.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../app/vela_player_controller.dart';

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
          if (!state.isOpening) return const SizedBox.shrink();
          final spinner = Center(
            child: Semantics(
              label: '加载中',
              child: SizedBox(
                key: const ValueKey<String>('playback-loading-spinner'),
                width: 28,
                height: 28,
                child: TickerMode(
                  enabled: !suppressed,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: Colors.white.withValues(alpha: 0.82),
                  ),
                ),
              ),
            ),
          );
          if (suppressed) {
            return Opacity(
              key: const ValueKey<String>('playback-loading-suppressed-opacity'),
              opacity: 0.0,
              child: spinner,
            );
          }
          return AnimatedOpacity(
            opacity: 1.0,
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOut,
            child: spinner,
          );
        },
      ),
    );
  }
}
