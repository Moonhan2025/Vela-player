// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/playback_orchestrator/index.dart' show formatWorkTime;
import '../vela_poster_card.dart';
import 'stream_cover_image.dart';
import 'workspace_models.dart';

/// Adapts playback state to the shared portrait shelf.
class WorkspaceContinueCard extends StatelessWidget {
  const WorkspaceContinueCard({
    super.key,
    required this.model,
    required this.onTap,
    required this.onOpenDrawer,
    this.onQuickPlay,
  });

  final WorkspaceContinueCardModel model;
  final VoidCallback onTap;
  final VoidCallback onOpenDrawer;
  final VoidCallback? onQuickPlay;

  @override
  Widget build(BuildContext context) {
    final action = model.action;
    final gap = action.skippedGapFromEpisode;
    final summary = gap == null ? action.label : '缺少第 $gap 集，请选集';
    final play = gap == null ? onQuickPlay : onOpenDrawer;
    final hint = [
      model.title, ?summary, ?model.sourceLabel,
      if (gap == null && action.startPositionMs > 0) '上次看到 ${formatWorkTime(action.startPositionMs)}',
    ].join(' · ');
    final card = VelaPosterCard(
      homeShelf: true,
      workKey: model.discoverySubject == null
          ? model.seriesCanonicalId
          : StreamCoverImage.workKeyFor(model.discoverySubject!),
      title: model.title,
      subtitle: summary, quickPlayHint: hint,
      posterFile: model.posterFile,
      remoteCoverUrl: model.remoteCoverUrl,
      gradientPlaceholder: model.gradientPlaceholder,
      progress: action.state == SeriesPlaybackState.upNext ? null : action.progress,
      badgeText: model.originalResolutionLabel?.trim(),
      topRightBadge: model.enhancementStatusLabel?.trim(),
      persistentBadgeText: model.isOnlineOnly ? '在线' : null,
      onTap: onTap,
      onSecondaryTapUp: (_) => onOpenDrawer(),
      onQuickPlay: play,
    );
    if (play == null) return card;
    return GestureDetector(onLongPress: play, child: card);
  }
}
