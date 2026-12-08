// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'appearance_tokens_ext.dart';
import 'vela_overlay_transition.dart';

/// Lightweight Flutter-only end-of-episode page.
///
/// It is rendered by the shell as a transparent overlay above the video hole.
/// Building it never touches the playback backend: no `stop()`, no
/// `closeCurrentMedia()`, no host/painter rebuild. Every action is an explicit
/// user callback supplied by the shell.
class PlaybackEndOverlay extends StatelessWidget {
  const PlaybackEndOverlay({
    super.key,
    required this.currentTitle,
    required this.onReplay,
    required this.onOpenQueue,
    required this.onHome,
  });

  final String currentTitle;
  final VoidCallback onReplay;
  final VoidCallback onOpenQueue;
  final VoidCallback onHome;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    return Stack(
      key: const ValueKey<String>('playback-end-overlay'),
      fit: StackFit.expand,
      children: <Widget>[
        const AbsorbPointer(
          child: VelaOverlayTransition(
            opacityOnly: true,
            child: ColoredBox(color: Color(0xC2000000)),
          ),
        ),
        Align(
          alignment: Alignment.center,
          child: VelaOverlayTransition(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
                  decoration: BoxDecoration(
                    color: tokens.surfaceColor.withValues(alpha: 0.94),
                    borderRadius: VelaVisualTokensFlutterX.cardRadius,
                    border: Border.all(color: tokens.hairlineBorderColor),
                    boxShadow: const <BoxShadow>[
                      BoxShadow(
                        color: Color(0x99000000),
                        blurRadius: 28,
                        offset: Offset(0, 10),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.14),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              Icons.flag_rounded,
                              size: 18,
                              color: accent,
                            ),
                          ),
                          const SizedBox(width: 10),
                          const Text(
                            '本集播放结束',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        currentTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12.5,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        '重播本集，或从右侧选集继续观看。',
                        style: TextStyle(color: Colors.white38, fontSize: 11.5),
                      ),
                      const SizedBox(height: 20),
                      Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          FilledButton.icon(
                            key: const ValueKey<String>('end-replay'),
                            style: FilledButton.styleFrom(
                              backgroundColor: accent,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 11,
                              ),
                              shape: const RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                              ),
                            ),
                            onPressed: onReplay,
                            icon: const Icon(Icons.replay_rounded, size: 16),
                            label: const Text('重播本集'),
                          ),
                          OutlinedButton.icon(
                            key: const ValueKey<String>('end-queue'),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: BorderSide(
                                color: tokens.hairlineBorderColor,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              shape: const RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                              ),
                            ),
                            onPressed: onOpenQueue,
                            icon: const Icon(
                              Icons.playlist_play_rounded,
                              size: 16,
                            ),
                            label: const Text('选集'),
                          ),
                          TextButton.icon(
                            key: const ValueKey<String>('end-home'),
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.white60,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 11,
                              ),
                              shape: const RoundedRectangleBorder(
                                borderRadius:
                                    VelaVisualTokensFlutterX.controlRadius,
                              ),
                            ),
                            onPressed: onHome,
                            icon: const Icon(Icons.home_outlined, size: 16),
                            label: const Text('回主页'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}