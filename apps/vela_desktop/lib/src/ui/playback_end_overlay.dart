// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'vela_overlay_transition.dart';

/// Lightweight Flutter-only end-of-episode page.
///
/// It is rendered by the shell as a transparent overlay above the Plan B video
/// hole. Building it never touches the playback backend: no `stop()`, no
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
    return Stack(
      key: const ValueKey<String>('playback-end-overlay'),
      fit: StackFit.expand,
      children: <Widget>[
        const AbsorbPointer(
          child: VelaOverlayTransition(
            opacityOnly: true,
            child: ColoredBox(color: Color(0xB3000000)),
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
                  padding: const EdgeInsets.fromLTRB(24, 22, 24, 18),
                  decoration: BoxDecoration(
                    color: const Color(0xF014161D),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0x2EFFFFFF)),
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
                            decoration: const BoxDecoration(
                              color: Color(0x24FB7299),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.flag_rounded,
                              size: 18,
                              color: Color(0xFFFB7299),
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
                      const SizedBox(height: 18),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: <Widget>[
                          FilledButton.icon(
                            key: const ValueKey<String>('end-replay'),
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFFFB7299),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 11,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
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
                              side: const BorderSide(color: Color(0x38FFFFFF)),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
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
                              foregroundColor: Colors.white54,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 11,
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