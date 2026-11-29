import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';
import 'vela_micro_widgets.dart';

/// Bilibili-style right-hand semi-transparent episode drawer.
///
/// It is a pure Flutter overlay: it only reads the controller's existing
/// same-folder natural-order queue snapshot (`PlaybackQueue`) plus
/// `RecentWatchEntry.progress`. Opening a row goes through the existing
/// `playLocalQueueIndex` -> `openMediaItem` path, so the Plan B native host,
/// the danmaku painter, and the mpv VO are never rebuilt by this widget.
class EpisodeQueueDrawer extends StatelessWidget {
  const EpisodeQueueDrawer({
    super.key,
    required this.controller,
    required this.onClose,
  });

  final VelaPlayerController controller;
  final VoidCallback onClose;

  static const double _panelWidth = 348;

  @override
  Widget build(BuildContext context) {
    final queue = controller.localQueueSnapshot();
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        GestureDetector(
          key: const ValueKey<String>('episode-queue-scrim'),
          behavior: HitTestBehavior.opaque,
          onTap: onClose,
          child: const ColoredBox(color: Color(0x73000000)),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = math.min(_panelWidth, constraints.maxWidth * 0.86);
              return TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 1.0, end: 0.0),
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOutCubic,
                builder: (context, t, child) {
                  return Transform.translate(
                    offset: Offset(width * t, 0),
                    child: child,
                  );
                },
                child: Focus(
                  autofocus: true,
                  onKeyEvent: (node, event) {
                    if (event is KeyDownEvent &&
                        event.logicalKey == LogicalKeyboardKey.escape) {
                      onClose();
                      return KeyEventResult.handled;
                    }
                    return KeyEventResult.ignored;
                  },
                  child: Container(
                    key: const ValueKey<String>('episode-queue-drawer'),
                    width: width,
                    height: double.infinity,
                    decoration: const BoxDecoration(
                      color: Color(0xE814161D),
                      border: Border(
                        left: BorderSide(color: Color(0x26FFFFFF)),
                      ),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: Color(0x66000000),
                          blurRadius: 24,
                          offset: Offset(-8, 0),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _buildHeader(queue),
                        const Divider(height: 1, color: Color(0x1AFFFFFF)),
                        Expanded(
                          child: queue.isEmpty
                              ? const _EmptyQueueHint()
                              : ListView.builder(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 10,
                                  ),
                                  itemCount: queue.length,
                                  itemBuilder: (context, index) {
                                    final entry = queue.entries[index];
                                    return _EpisodeQueueTile(
                                      key: ValueKey<String>(
                                        'queue-entry-$index',
                                      ),
                                      index: index,
                                      entry: entry,
                                      isCurrent: index == queue.currentIndex,
                                      recent: controller.recentEntryForLocator(
                                        entry.item.locator,
                                      ),
                                      onTap: () {
                                        if (index == queue.currentIndex) {
                                          onClose();
                                          return;
                                        }
                                        onClose();
                                        unawaited(
                                          controller.playLocalQueueIndex(index),
                                        );
                                      },
                                    );
                                  },
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(PlaybackQueue queue) {
    final subtitle = queue.isEmpty
        ? '同目录自然排序'
        : '同目录自然排序 · 共 ${queue.length} 个视频';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 12),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.playlist_play_rounded,
            size: 20,
            color: Color(0xFFFB7299),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '选集',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              ],
            ),
          ),
          VelaTooltip(
            message: '关闭选集 (Esc)',
            child: GestureDetector(
              key: const ValueKey<String>('episode-queue-close'),
              behavior: HitTestBehavior.opaque,
              onTap: onClose,
              child: const Padding(
                padding: EdgeInsets.all(8),
                child: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: Colors.white60,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EpisodeQueueTile extends StatefulWidget {
  const _EpisodeQueueTile({
    super.key,
    required this.index,
    required this.entry,
    required this.isCurrent,
    required this.recent,
    required this.onTap,
  });

  final int index;
  final PlaybackQueueEntry entry;
  final bool isCurrent;
  final RecentWatchEntry? recent;
  final VoidCallback onTap;

  @override
  State<_EpisodeQueueTile> createState() => _EpisodeQueueTileState();
}

class _EpisodeQueueTileState extends State<_EpisodeQueueTile> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final recent = widget.recent;
    final progress = recent?.progress ?? 0.0;
    final percent = (progress * 100).round();
    final title = p.basenameWithoutExtension(
      entry.localPath ?? entry.item.locator,
    );
    final current = widget.isCurrent;

    final status = current
        ? (percent > 0 ? '正在播放 · 已看 $percent%' : '正在播放')
        : progress >= 0.98
        ? '已看完 · $percent%'
        : percent > 0
        ? '续播 ${_formatClock(recent!.lastPosition)} · $percent%'
        : '未观看';

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: current
                ? const Color(0x24FB7299)
                : (_hovered ? const Color(0x14FFFFFF) : Colors.transparent),
            borderRadius: BorderRadius.circular(9),
            border: Border.all(
              color: current
                  ? const Color(0x88FB7299)
                  : (_hovered ? const Color(0x28FFFFFF) : Colors.transparent),
            ),
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                padding: const EdgeInsets.symmetric(vertical: 3),
                decoration: BoxDecoration(
                  color: current
                      ? const Color(0xFFFB7299)
                      : const Color(0x1FFFFFFF),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  (widget.index + 1).toString().padLeft(2, '0'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: current ? Colors.white : Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: current ? const Color(0xFFFB7299) : Colors.white,
                        fontSize: 12.5,
                        fontWeight: current ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      status,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: current
                            ? const Color(0xCCFB7299)
                            : (progress >= 0.98
                                  ? Colors.white38
                                  : Colors.white54),
                        fontSize: 10.5,
                      ),
                    ),
                    if (progress > 0.005) ...<Widget>[
                      const SizedBox(height: 5),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: progress,
                          minHeight: 2,
                          backgroundColor: Colors.white12,
                          valueColor: AlwaysStoppedAnimation<Color>(
                            current
                                ? const Color(0xFFFB7299)
                                : const Color(0xFF00AEEC),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _formatClock(Duration d) {
    final totalSec = d.inSeconds;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
    }
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

class _EmptyQueueHint extends StatelessWidget {
  const _EmptyQueueHint();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 24),
        child: Text(
          '当前片源同目录下没有可连播的剧集',
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white38, fontSize: 12),
        ),
      ),
    );
  }
}
