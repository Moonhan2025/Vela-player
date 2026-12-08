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
          final content = Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(height: 12),
                  Text(state.phaseLabel, textAlign: TextAlign.center),
                  if (state.displayTitle.isNotEmpty)
                    Text(
                      state.displayTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                    ),
                ],
              ),
            ),
          );
          if (!suppressed) return content;
          return Opacity(
            key: const ValueKey<String>('playback-loading-suppressed-opacity'),
            opacity: 0.0,
            child: content,
          );
        },
      ),
    );
  }
}
