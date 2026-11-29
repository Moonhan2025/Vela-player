import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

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
          child: ColoredBox(color: Color(0xB3000000)),
        ),
        Align(
          alignment: Alignment.center,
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
      ],
    );
  }
}

/// Floating "next episode" countdown card shown when the active episode
/// finished and the same-folder queue still has a next entry.
///
/// The countdown only runs while [autoNextEnabled] is on. Cancel just hides
/// the card through [onCancel]; nothing here stops playback or touches the
/// native host.
class AutoNextEpisodeCard extends StatefulWidget {
  const AutoNextEpisodeCard({
    super.key,
    required this.nextTitle,
    required this.autoNextEnabled,
    required this.onToggleAutoNext,
    required this.onPlayNext,
    required this.onCancel,
    this.countdownSeconds = 5,
  });

  final String nextTitle;
  final bool autoNextEnabled;
  final ValueChanged<bool> onToggleAutoNext;
  final VoidCallback onPlayNext;
  final VoidCallback onCancel;
  final int countdownSeconds;

  @override
  State<AutoNextEpisodeCard> createState() => _AutoNextEpisodeCardState();
}

class _AutoNextEpisodeCardState extends State<AutoNextEpisodeCard> {
  Timer? _timer;
  int _remaining = 5;
  bool _advancing = false;

  @override
  void initState() {
    super.initState();
    _remaining = widget.countdownSeconds;
    _startCountdown();
  }

  @override
  void didUpdateWidget(covariant AutoNextEpisodeCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nextTitle != widget.nextTitle ||
        oldWidget.countdownSeconds != widget.countdownSeconds) {
      _advancing = false;
      _remaining = widget.countdownSeconds;
      _startCountdown();
      return;
    }
    if (oldWidget.autoNextEnabled != widget.autoNextEnabled) {
      _startCountdown();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _startCountdown() {
    _timer?.cancel();
    _remaining = widget.countdownSeconds;
    if (!widget.autoNextEnabled || _advancing) return;
    _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_remaining <= 1) {
        timer.cancel();
        setState(() => _remaining = 0);
        _advance();
        return;
      }
      setState(() => _remaining--);
    });
  }

  void _advance() {
    if (_advancing) return;
    _advancing = true;
    widget.onPlayNext();
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.autoNextEnabled;
    final total = widget.countdownSeconds == 0 ? 1 : widget.countdownSeconds;
    return Container(
      key: const ValueKey<String>('auto-next-card'),
      width: 318,
      padding: const EdgeInsets.fromLTRB(16, 14, 14, 12),
      decoration: BoxDecoration(
        color: const Color(0xF014161D),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0x2EFFFFFF)),
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x8C000000),
            blurRadius: 26,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                Icons.skip_next_rounded,
                size: 17,
                color: Color(0xFFFB7299),
              ),
              const SizedBox(width: 6),
              const Text(
                '即将播放下一集',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (enabled)
                SizedBox(
                  width: 34,
                  height: 34,
                  child: Stack(
                    fit: StackFit.expand,
                    children: <Widget>[
                      CircularProgressIndicator(
                        value: _remaining / total,
                        strokeWidth: 2.5,
                        backgroundColor: Colors.white12,
                        valueColor: const AlwaysStoppedAnimation<Color>(
                          Color(0xFFFB7299),
                        ),
                      ),
                      Center(
                        child: Text(
                          '$_remaining',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            widget.nextTitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              height: 1.3,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            enabled ? '$_remaining 秒后自动播放' : '自动下一集已关闭，等待手动操作',
            key: const ValueKey<String>('auto-next-countdown'),
            style: const TextStyle(color: Colors.white54, fontSize: 11),
          ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              Transform.scale(
                scale: 0.78,
                child: Switch(
                  key: const ValueKey<String>('auto-next-switch'),
                  value: enabled,
                  activeThumbColor: const Color(0xFFFB7299),
                  activeTrackColor: const Color(0x66FB7299),
                  onChanged: widget.onToggleAutoNext,
                ),
              ),
              const SizedBox(width: 2),
              const Text(
                '自动下一集',
                style: TextStyle(color: Colors.white60, fontSize: 11.5),
              ),
              const Spacer(),
              TextButton(
                key: const ValueKey<String>('auto-next-cancel'),
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white54,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 32),
                ),
                onPressed: widget.onCancel,
                child: const Text('取消'),
              ),
              const SizedBox(width: 4),
              FilledButton(
                key: const ValueKey<String>('auto-next-play'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFFB7299),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  minimumSize: const Size(0, 32),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                onPressed: _advancing ? null : _advance,
                child: const Text('立即播放', style: TextStyle(fontSize: 12)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
