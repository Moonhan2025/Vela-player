import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import '../media/bangumi/index.dart';
import 'appearance_tokens_ext.dart';
import 'episode_groups.dart';
import 'vela_poster_card.dart' show watchProgressLabel;
import 'workspace/workspace_models.dart';
import 'vela_micro_widgets.dart';

/// Bilibili-style right-hand semi-transparent episode drawer.
///
/// Reads the controller's queue snapshot and `RecentWatchEntry.progress`.
/// Row selection uses `playLocalQueueIndex` to retain the active queue.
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
  Widget build(BuildContext context) => VelaDarkroomOverride(
    active: true,
    child: Builder(builder: _buildDrawer),
  );

  Widget _buildDrawer(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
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
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.only(top: 52, right: 10, bottom: 12),
            child: Align(
              alignment: Alignment.centerRight,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width =
                      math.min(_panelWidth, constraints.maxWidth * 0.86);
                  return TweenAnimationBuilder<double>(
                    tween: Tween<double>(begin: 1.0, end: 0.0),
                    duration: tokens.effectiveDuration(const Duration(milliseconds: 200)),
                    curve: Curves.easeOutCubic,
                    builder: (context, t, child) {
                      return Transform.translate(
                        offset: Offset((width + 10) * t, 0),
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
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          color: tokens.overlaySurfaceColor,
                          borderRadius: BorderRadius.circular(8),
                          border: tokens.overlayBorder,
                          boxShadow: tokens.elevatedDropShadows,
                        ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _buildHeader(context, queue),
                        Divider(height: 1, color: tokens.hairlineBorderColor),
                        Expanded(
                          child: queue.isEmpty
                              ? const _EmptyQueueHint()
                              : EpisodeGroups(
                                  current: queue.currentIndex,
                                  labels: [for (final e in queue.entries)
                                    EpisodeGroups.label(
                                      '${e.episodeDisplayTitle ?? e.item.displayTitle} ${p.basename(e.localPath ?? '')}',
                                      season: e.seasonNumber, special: e.isNonMainFeature)],
                                  builder: (rows) => ListView.builder(
                                  padding: const EdgeInsets.all(10),
                                  itemCount: rows.length,
                                  itemBuilder: (context, rowIndex) {
                                    final index = rows[rowIndex];
                                    final entry = queue.entries[index];
                                    return _EpisodeQueueTile(
                                      key: ValueKey<String>('queue-entry-$index'),
                                      controller: controller,
                                      index: index,
                                      entry: entry,
                                      isCurrent: index == queue.currentIndex,
                                      recent: controller.recentEntryForLocator(entry.item.locator),
                                      onTap: () {
                                        final change = index != queue.currentIndex;
                                        onClose();
                                        if (change) unawaited(controller.playLocalQueueIndex(index));
                                      },
                                    );
                                  },
                                )),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
          ),
        ),
      ],
    );
  }


  Widget _buildHeader(BuildContext context, PlaybackQueue queue) {
    final library = queue.current?.logicalEpisodeKey != null;
    final series = WorkspaceMediaType.seriesName(
      queue.current?.seriesDisplayTitle?.trim() ?? '',
      queue.entries.where((e) => !e.isNonMainFeature)
          .map((e) => e.seasonNumber).whereType<int>().where((n) => n > 0).toSet().length,
    );
    final subtitle = library
        ? '选集队列 · 共 ${queue.length} 集'
        : queue.isEmpty
        ? '本地播放队列'
        : '本地播放队列 · 共 ${queue.length} 个视频';
    final tokens = VelaAppearanceScope.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 12),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.playlist_play_rounded,
            size: 20,
            color: tokens.focusRingColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  library && series.isNotEmpty ? series : '选集',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: TextStyle(color: tokens.textSecondaryColor, fontSize: 11),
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
              child: Padding(
                padding: const EdgeInsets.all(8),
                child: Icon(
                  Icons.close_rounded,
                  size: 18,
                  color: tokens.textSecondaryColor,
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
    required this.controller,
    required this.index,
    required this.entry,
    required this.isCurrent,
    required this.recent,
    required this.onTap,
  });

  final VelaPlayerController controller;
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

  String get _rawPath =>
      widget.entry.localPath ?? widget.entry.item.locator;

  String get _rawFileName {
    final base = p.basename(_rawPath).trim();
    return base.isNotEmpty ? base : _rawPath.trim();
  }

  String get _fallbackTitle {
    final stem = p.basenameWithoutExtension(_rawPath).trim();
    if (stem.isNotEmpty) return stem;
    final base = _rawFileName;
    return base.isNotEmpty ? base : '未命名视频';
  }

  String _episodeBadge(MediaDisplayInfo? info) {
    final entry = widget.entry;
    if (entry.logicalEpisodeKey != null) {
      if (entry.isNonMainFeature) return '特典';
      final number = entry.episodeNumber;
      if (number == null || number <= 0) return '正片';
      return '第 $number 集';
    }
    final number = info?.episodeNumber ?? entry.item.episodeIdentity?.episodeNumber;
    final index = number != null && number > 0 ? number : widget.index + 1;
    return index.toString().padLeft(2, '0');
  }

  @override
  void initState() {
    super.initState();
    if (widget.entry.logicalEpisodeKey != null) return;
    // Only tiles actually built by the lazy ListView (i.e. visible to the
    // user) prime their display info, once per media session. Deferred to
    // post-frame so the ValueNotifier write never lands mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        widget.controller.requestDisplayInfoForPaths(<String>[_rawPath]);
      }
    });
  }

  Future<void> _openRenameDialog() async {
    final controller = widget.controller;
    final identityKey = controller.displayIdentityKeyFor(_rawPath);
    final current = controller.displayInfoListenable.value[identityKey];
    final resolvedInitial = current?.primaryTitle.trim();
    await showDialog<void>(
      context: context,
      builder: (ctx) => _RenameDisplayTitleDialog(
        controller: controller,
        identityKey: identityKey,
        initialTitle: (resolvedInitial != null && resolvedInitial.isNotEmpty)
            ? resolvedInitial
            : _fallbackTitle,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final recent = widget.recent;
    final current = widget.isCurrent;
    final state = current ? widget.controller.playbackState : null;
    final completed = state?.status == PlaybackStatus.completed;
    final item = widget.entry.item;
    final active = state != null && state.hasMedia && state.currentUri == item.locator &&
        (state.status == PlaybackStatus.playing || state.status == PlaybackStatus.paused)
        ? widget.controller.currentItem
        : null;
    final logical = widget.entry.logicalEpisodeKey;
    final episode = active?.episodeIdentity;
    final live = active != null && state != null &&
        active.locator == item.locator && active.providerId == item.providerId && active.id == item.id &&
        active.metadata['localFileRevision'] == item.metadata['localFileRevision'] &&
        (logical == null || (episode?.episodeKey == logical.episodeKey &&
            episode?.series.canonicalId == logical.resolvedSeriesId)) &&
        state.duration > Duration.zero && state.position >= Duration.zero && state.position <= state.duration;
    final progress = completed ? 1.0 : live
        ? state.position.inMicroseconds / state.duration.inMicroseconds : recent?.progress ?? 0.0;
    final percent = (progress * 100).round();
    final tokens = VelaAppearanceScope.of(context);

    final badge = tokens.statusColors(tokens.accentColor);
    final status = current && !completed
        ? ((live ? progress >= .01 : percent > 0) && progress < .98
            ? '正在播放 · 已看 ${live ? watchProgressLabel(progress) : '$percent%'}' : '正在播放')
        : progress >= 0.98
        ? '已看完'
        : percent > 0
        ? '续播 ${_formatClock(recent!.lastPosition)} · $percent%'
        : '未观看';

    final target = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onLongPress: () => unawaited(_openRenameDialog()),
        child: AnimatedContainer(
          duration: tokens.effectiveDuration(const Duration(milliseconds: 140)),
          margin: const EdgeInsets.only(bottom: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: current
                ? badge.bg
                : (_hovered ? tokens.controlHoverFillColor : Colors.transparent),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: current
                  ? badge.border
                  : (_hovered ? tokens.hairlineBorderColor : Colors.transparent),
            ),
          ),
          child: ValueListenableBuilder<Map<String, MediaDisplayInfo>>(
            valueListenable: widget.controller.displayInfoListenable,
            builder: (context, infos, _) {
              final identityKey = widget.controller.displayIdentityKeyFor(_rawPath);
              final info = infos[identityKey];
              final resolved = info != null &&
                  info.source != DisplayTitleSource.filenameFallback &&
                  info.primaryTitle.trim().isNotEmpty;
              final entry = widget.entry;
              final library = entry.logicalEpisodeKey != null;
              final title = entry.episodeDisplayTitle?.trim() ?? '';
              final useDisplayInfo = resolved &&
                  (!library || info.source == DisplayTitleSource.manualOverride);
              final episodeTitle = useDisplayInfo
                  ? info.primaryTitle.trim()
                  : library ? (title.isNotEmpty ? title : entry.item.displayTitle) : _fallbackTitle;
              final rawFileName =
                  (!library && info != null && info.originalFileName.trim().isNotEmpty)
                  ? info.originalFileName.trim()
                  : _rawFileName;
              final compact = library && !useDisplayInfo &&
                  EpisodeGroups.episodeName(episodeTitle, rawFileName, entry.episodeNumber,
                      series: entry.seriesDisplayTitle) == null;
              return Row(
                children: <Widget>[
                  Container(
                    width: library ? null : 34,
                    padding: EdgeInsets.symmetric(vertical: 3, horizontal: library ? 6 : 0),
                    decoration: BoxDecoration(
                      color: current
                          ? tokens.accentColor
                          : tokens.controlFillColor,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _episodeBadge(info),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: current ? tokens.onAccentColor : tokens.textSecondaryColor,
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
                    child: compact ? VelaTooltip(
                      message: rawFileName,
                      child: Text(status, textAlign: TextAlign.end,
                        style: TextStyle(fontSize: 12,
                          color: current ? badge.fg : tokens.textSecondaryColor)),
                    ) : Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        VelaTooltip(
                          message: rawFileName,
                          child: Text(
                            episodeTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: current ? badge.fg : tokens.textPrimaryColor,
                              fontSize: 12.5,
                              fontWeight: current
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          status,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: current ? badge.fg : tokens.textSecondaryColor,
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
                              backgroundColor: tokens.hairlineBorderColor,
                              valueColor: AlwaysStoppedAnimation<Color>(tokens.focusRingColor),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
    return VelaFocusableButton(onActivate: widget.onTap, selected: current, child: target);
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
    final tokens = VelaAppearanceScope.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Text(
          '当前播放队列没有可连播的剧集',
          textAlign: TextAlign.center,
          style: TextStyle(color: tokens.textMutedColor, fontSize: 12),
        ),
      ),
    );
  }
}

/// Lightweight "rename display title" dialog (episode tile long-press).
/// Presentation-only: saves through `setManualMediaDisplayTitle`, which
/// refreshes `displayInfoListenable` without notifying the controller.
/// While its TextField has focus the shell's generic `_isTextInputFocused`
/// guard shields the i/T shortcuts.
class _RenameDisplayTitleDialog extends StatefulWidget {
  const _RenameDisplayTitleDialog({
    required this.controller,
    required this.identityKey,
    required this.initialTitle,
  });

  final VelaPlayerController controller;
  final String identityKey;
  final String initialTitle;

  @override
  State<_RenameDisplayTitleDialog> createState() =>
      _RenameDisplayTitleDialogState();
}

class _RenameDisplayTitleDialogState extends State<_RenameDisplayTitleDialog> {
  late final TextEditingController _textController =
      TextEditingController(text: widget.initialTitle);

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  void _save(String? customTitle) {
    unawaited(
      widget.controller.setManualMediaDisplayTitle(
        widget.identityKey,
        customTitle,
      ),
    );
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return AlertDialog(
      backgroundColor: tokens.overlaySurfaceColor,
      title: Text(
        '重命名显示标题',
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: 15,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              key: const ValueKey<String>('display-rename-field'),
              controller: _textController,
              autofocus: true,
              style: TextStyle(color: tokens.textPrimaryColor, fontSize: 13),
              decoration: InputDecoration(
                hintText: '留空保存即恢复默认',
                hintStyle: TextStyle(color: tokens.textMutedColor, fontSize: 12),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: tokens.hairlineBorderColor),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: tokens.focusRingColor),
                ),
              ),
              onSubmitted: (value) => _save(value.trim()),
            ),
            const SizedBox(height: 8),
            Text(
              '仅修改显示名，不影响播放记录、队列与弹幕绑定',
              style: TextStyle(color: tokens.textMutedColor, fontSize: 11),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          key: const ValueKey<String>('display-rename-reset'),
          onPressed: () => _save(null),
          child: Text(
            '恢复默认',
            style: TextStyle(color: tokens.textSecondaryColor, fontSize: 12.5),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(
            '取消',
            style: TextStyle(color: tokens.textSecondaryColor, fontSize: 12.5),
          ),
        ),
        FilledButton(
          key: const ValueKey<String>('display-rename-save'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.onAccentColor,
          ),
          onPressed: () => _save(_textController.text.trim()),
          child: const Text('保存', style: TextStyle(fontSize: 12.5)),
        ),
      ],
    );
  }
}
