import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import '../media/bangumi/index.dart';
import 'appearance_tokens_ext.dart';
import 'bangumi_rebind_dialog.dart';
import 'chromatic_mist_background.dart';
import 'home_matrix_background.dart';
import 'motion/vela_spring_motion.dart';
import 'vela_brand_mark.dart';
import 'vela_poster_card.dart';
import 'workspace/workspace_home_view.dart' show HomeFeed, workspaceHomeLibraryColumns;

const String kEmptyStageHomeSubtitle = '拖放本地番剧、字幕或弹幕开始播放';

/// Responsive poster grid dimensions for [EmptyStageHome].
@immutable
class HomePosterGridLayout {
  const HomePosterGridLayout({
    required this.contentMaxWidth,
    required this.columns,
    required this.rows,
    required this.cardWidth,
    required this.gap,
    required this.posterAspectRatio,
    required this.centered,
  });

  final double contentMaxWidth;
  final int columns;
  final int rows;
  final double cardWidth;
  final double gap;
  final double posterAspectRatio;
  final bool centered;

  double get posterHeight => cardWidth / posterAspectRatio;
  double get gridWidth => columns <= 0 ? 0.0 : columns * cardWidth + gap * math.max(0, columns - 1);
}

/// Constrain expanded rows by both height and width to keep the hero visible.
HomePosterGridLayout computeHomePosterGridLayout({
  required double viewportWidth,
  required double viewportHeight,
  required bool isExpanded,
  required int itemCount,
  double posterAspectRatio = 0.72,
  int maxColumns = 5,
  double gap = 14.0,
  double horizontalPadding = 72.0,
  double verticalPadding = 64.0,
  double heroAndHeaderHeight = 228.0,
  double cardFooterHeight = 74.0,
}) {
  final contentMaxWidth = isExpanded ? 1320.0 : 1040.0;
  final availableWidth = math.min(
    math.max(0.0, viewportWidth - horizontalPadding),
    contentMaxWidth,
  );
  if (itemCount <= 0) {
    final columns = ((availableWidth + gap) ~/ (176 + gap)).clamp(1, 4);
    final widthCardWidth = math.max(0.0, (availableWidth - gap * (columns - 1)) / columns);
    return HomePosterGridLayout(
      contentMaxWidth: contentMaxWidth,
      columns: columns,
      rows: 0,
      cardWidth: widthCardWidth,
      gap: gap,
      posterAspectRatio: posterAspectRatio,
      centered: false,
    );
  }

  if (!isExpanded || itemCount <= 4) {
    final columns = ((availableWidth + gap) ~/ (176 + gap)).clamp(1, 4);
    final widthCardWidth = math.max(0.0, (availableWidth - gap * (columns - 1)) / columns);
    final rows = (itemCount / columns).ceil();
    return HomePosterGridLayout(
      contentMaxWidth: contentMaxWidth,
      columns: columns,
      rows: rows,
      cardWidth: widthCardWidth,
      gap: gap,
      posterAspectRatio: posterAspectRatio,
      centered: false,
    );
  }

  const minExpandedCardWidth = 96.0;
  final columns = ((availableWidth + gap) ~/ (minExpandedCardWidth + gap))
      .clamp(1, math.min(itemCount, maxColumns))
      .toInt();
  final rows = (itemCount / columns).ceil();
  final widthCardWidth = math.max(0.0, (availableWidth - gap * (columns - 1)) / columns);

  var cardWidth = widthCardWidth;
  if (rows > 1) {
    final availableGridHeight = viewportHeight - verticalPadding - heroAndHeaderHeight;
    final maxRowHeight = (availableGridHeight - gap * (rows - 1)) / rows;
    final maxPosterHeight = maxRowHeight - cardFooterHeight;
    final heightCardWidth = maxPosterHeight * posterAspectRatio;
    final clampedHeightWidth = math.max(minExpandedCardWidth, heightCardWidth);
    cardWidth = math.min(widthCardWidth, clampedHeightWidth);
  }

  final gridWidth = columns * cardWidth + gap * math.max(0, columns - 1);
  return HomePosterGridLayout(
    contentMaxWidth: contentMaxWidth,
    columns: columns,
    rows: rows,
    cardWidth: cardWidth,
    gap: gap,
    posterAspectRatio: posterAspectRatio,
    centered: gridWidth + 0.5 < availableWidth,
  );
}

/// An opaque canvas behind the mist preserves the ADR-001 stage guard.
class EmptyStageHome extends StatelessWidget {
  const EmptyStageHome({
    super.key,
    required this.controller,
    this.thumbnails = const {},
    this.onOpenControlCenter,
    this.brandMarkKey,
    this.hideBrandMark = false,
    this.backgroundTexture = HomeBackgroundTexture.precisionGrid,
    this.fileDragHoverListenable,
    this.appearancePreferences = AppearancePreferences.defaults,
    this.ambientTintArgb,
  });

  final VelaPlayerController controller;

  final Map<String, File> thumbnails;
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;
  final HomeBackgroundTexture backgroundTexture;
  final ValueListenable<FileDragHoverState>? fileDragHoverListenable;
  final AppearancePreferences appearancePreferences;
  final ValueListenable<int?>? ambientTintArgb;

  @override
  Widget build(BuildContext context) {
    final inheritedScope = context.dependOnInheritedWidgetOfExactType<VelaAppearanceScope>();
    final tokens =
        inheritedScope?.tokens ??
        resolveLiveVelaVisualTokens(
          context,
          appearancePreferences,
          runtimePreferences: controller.runtimePreferencesListenable.value,
        );
    final oled = tokens.oledPureBlack;
    final tint = appearancePreferences.effectiveHomeAmbientTint ? ambientTintArgb : null;

    final hover =
        fileDragHoverListenable ?? homeFileDragHover(controller.playerBackend.surfaceHost);

    Widget buildHeroCard(bool isDragging) => _HeroDropCard(
      controller: controller,
      onOpenControlCenter: onOpenControlCenter,
      brandMarkKey: brandMarkKey,
      hideBrandMark: hideBrandMark,
      isDragging: isDragging,
    );

    final foreground = LayoutBuilder(
      builder: (context, viewport) {
        final recent = controller.homeShelf.entries;
        final ws = controller.windowState;
        final isExpanded =
            (viewport.maxWidth >= 1440 && viewport.maxHeight >= 840) ||
            ws.isMaximized ||
            ws.isFullscreen;
        final entryLimit = isExpanded ? RecentThumbCache.homeEntryLimit : 4;
        final visibleCount = math.min(recent.length, entryLimit);
        final gridLayout = computeHomePosterGridLayout(
          viewportWidth: viewport.maxWidth,
          viewportHeight: viewport.maxHeight,
          isExpanded: isExpanded,
          itemCount: visibleCount,
          posterAspectRatio: 2 / 3,
          maxColumns: workspaceHomeLibraryColumns(viewport.maxWidth),
        );
        return Center(
          child: HomeFeed(
            immersive: false,
            builder: (scroll) => SingleChildScrollView(
              controller: scroll,
              padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 20),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: gridLayout.contentMaxWidth),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (hover == null)
                      buildHeroCard(false)
                    else
                      ValueListenableBuilder<FileDragHoverState>(
                        valueListenable: hover,
                        builder: (context, state, _) => buildHeroCard(state.isDragging),
                      ),
                    const SizedBox(height: 20),
                    _RecentWatchSection(
                      entries: recent,
                      entryLimit: entryLimit,
                      gridLayout: gridLayout,
                      thumbnails: thumbnails,
                      onOpen: (e) => unawaited(controller.openRecentEntry(e)),
                      onRemove: (entry) => unawaited(_removeRecent(context, entry)),
                      onContextMenu: (e, pos) => unawaited(_showPosterContextMenu(context, e, pos)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );

    final mask = ColoredBox(
      key: const ValueKey<String>('empty-stage-mask'),
      color: tokens.canvasColor,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          ChromaticMistBackground(
            tokens: tokens,
            allowCoverTint: appearancePreferences.effectiveHomeAmbientTint,
          ),
          if (!oled && !tokens.isLight)
            if (tint != null)
              ValueListenableBuilder<int?>(
                valueListenable: tint,
                builder: (context, argb, _) => _buildGlow(argb),
              )
            else
              _buildGlow(null),
          if (!oled && backgroundTexture == HomeBackgroundTexture.precisionGrid)
            HomeMatrixBackground(ambientTintArgb: tint, child: foreground)
          else
            foreground,
        ],
      ),
    );
    return inheritedScope == null ? VelaAppearanceScope(tokens: tokens, child: mask) : mask;
  }

  Widget _buildGlow(int? argb) {
    final palette = AmbientTintColor.resolveHomeGlowPalette(ambientTintArgb: argb);
    Widget glow(Alignment center, double radius, Color color) => DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: center,
          radius: radius,
          colors: [color, color.withValues(alpha: 0)],
        ),
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        glow(const Alignment(-.7, -.75), 1.1, Color(palette.primaryGlowArgb)),
        glow(const Alignment(.75, .7), 1.15, Color(palette.secondaryGlowArgb)),
      ],
    );
  }

  Future<void> _removeRecent(BuildContext context, RecentWatchEntry entry) async {
    try {
      await controller.removeRecentEntry(entry.locator, expected: entry);
    } catch (_) {
      if (context.mounted) controller.pushToast('移除失败，请刷新后重试');
    }
  }

  Future<void> _showPosterContextMenu(
    BuildContext context,
    RecentWatchEntry entry,
    Offset globalPosition,
  ) async {
    final tokens = VelaAppearanceScope.of(context);
    final overlayState = Overlay.maybeOf(context) ?? Navigator.of(context).overlay;
    final overlayBox = overlayState?.context.findRenderObject() as RenderBox?;
    final overlaySize = overlayBox?.size ?? MediaQuery.sizeOf(context);
    final selected = await showMenu<_PosterCardAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
        Offset.zero & overlaySize,
      ),
      color: tokens.surfaceColor,
      surfaceTintColor: tokens.canvasColor.withValues(alpha: 0),
      elevation: 12,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      popUpAnimationStyle: tokens.reduceMotion
          ? AnimationStyle.noAnimation
          : const AnimationStyle(duration: Duration(milliseconds: 140), curve: Curves.easeOutCubic),
      items: <PopupMenuEntry<_PosterCardAction>>[
        _buildMenuItem(
          tokens,
          value: _PosterCardAction.rebindBangumi,
          icon: Icons.auto_fix_high_rounded,
          label: '修正 Bangumi 匹配',
          accent: tokens.accentColor,
        ),
        _buildMenuItem(
          tokens,
          value: _PosterCardAction.openFolder,
          icon: Icons.folder_open_rounded,
          label: '打开文件所在目录',
        ),
        _buildMenuItem(
          tokens,
          value: _PosterCardAction.removeRecent,
          icon: Icons.delete_outline_rounded,
          label: '移出最近观看',
          iconColor: tokens.statusFg(tokens.dangerColor),
        ),
      ],
    );
    if (!context.mounted || selected == null) return;
    switch (selected) {
      case _PosterCardAction.rebindBangumi:
        await showDialog<bool>(
          context: context,
          barrierColor: tokens.canvasColor.withValues(alpha: 0),
          builder: (_) => BangumiRebindDialog(controller: controller, entry: entry),
        );
      case _PosterCardAction.openFolder:
        await controller.openContainingFolder(entry.locator);
      case _PosterCardAction.removeRecent:
        await _removeRecent(context, entry);
    }
  }

  static PopupMenuItem<_PosterCardAction> _buildMenuItem(
    VelaVisualTokens tokens, {
    required _PosterCardAction value,
    required IconData icon,
    required String label,
    Color? accent,
    Color? iconColor,
  }) {
    return PopupMenuItem<_PosterCardAction>(
      value: value,
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 16, color: iconColor ?? accent ?? tokens.iconSecondaryColor),
          const SizedBox(width: 9),
          Text(
            label,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: 12.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _HeroDropCard extends StatelessWidget {
  const _HeroDropCard({
    required this.controller,
    required this.brandMarkKey,
    required this.hideBrandMark,
    this.onOpenControlCenter,
    required this.isDragging,
  });

  final VelaPlayerController controller;
  final bool isDragging;
  final VoidCallback? onOpenControlCenter;
  final GlobalKey? brandMarkKey;
  final bool hideBrandMark;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final accent = tokens.accentColor;
    final error = tokens.statusColors(tokens.dangerColor);
    return Container(
      padding: const EdgeInsets.all(26),
      decoration: BoxDecoration(
        color: tokens.cardSurfaceColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isDragging ? accent : tokens.hairlineBorderColor),
        boxShadow: tokens.elevatedDropShadows,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Opacity(
                opacity: hideBrandMark ? 0 : 1,
                child: VelaBrandMark(key: brandMarkKey, showAmbientGlow: true),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      'Vela',
                      style: TextStyle(
                        color: tokens.textPrimaryColor,
                        fontSize: VelaTypographyTokens.display,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    if (isDragging || kEmptyStageHomeSubtitle != '') ...[
                      const SizedBox(height: 4),
                      Text(
                        isDragging ? '松开立即播放' : kEmptyStageHomeSubtitle,
                        style: TextStyle(
                          color: isDragging ? tokens.focusRingColor : tokens.textSecondaryColor,
                          fontSize: VelaTypographyTokens.body,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Wrap(
            spacing: 12,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: isDragging
                      ? <BoxShadow>[BoxShadow(color: accent.withAlpha(0x66), blurRadius: 8)]
                      : null,
                ),
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: tokens.actionAccentColor,
                    foregroundColor: tokens.onActionAccentColor,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: controller.busy
                      ? null
                      : () => unawaited(controller.pickAndOpenLocalVideo()),
                  icon: const Icon(Icons.folder_open_rounded, size: 18),
                  label: const Text(
                    '打开本地视频',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
              if (onOpenControlCenter != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('empty-open-control-center'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: tokens.textSecondaryColor,
                    side: BorderSide(color: tokens.hairlineBorderColor),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  onPressed: onOpenControlCenter,
                  icon: const Icon(Icons.tune_rounded, size: 18),
                  label: const Text(
                    '控制中心',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                  ),
                ),
            ],
          ),
          if (controller.initError != null) ...<Widget>[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: error.bg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: error.border),
              ),
              child: Text(controller.initError!, style: TextStyle(color: error.fg, fontSize: 12)),
            ),
          ],
        ],
      ),
    );
  }
}

enum _PosterCardAction { rebindBangumi, openFolder, removeRecent }

class _RecentWatchSection extends StatelessWidget {
  const _RecentWatchSection({
    required this.entries,
    required this.entryLimit,
    required this.gridLayout,
    required this.thumbnails,
    required this.onOpen,
    required this.onRemove,
    required this.onContextMenu,
  });

  final List<RecentWatchEntry> entries;
  final int entryLimit;
  final HomePosterGridLayout gridLayout;
  final Map<String, File> thumbnails;
  final ValueChanged<RecentWatchEntry> onOpen;
  final ValueChanged<RecentWatchEntry> onRemove;
  final void Function(RecentWatchEntry entry, Offset globalPosition) onContextMenu;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final header = Row(
      children: <Widget>[
        Icon(Icons.history_rounded, size: 16, color: tokens.accentColor),
        const SizedBox(width: 8),
        Text(
          '最近观看',
          style: TextStyle(
            color: tokens.textPrimaryColor,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(width: 8),
        Text('${entries.length}', style: TextStyle(color: tokens.textMutedColor, fontSize: 12)),
      ],
    );

    if (entries.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          header,
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(22),
            decoration: BoxDecoration(
              color: tokens.cardSurfaceColor,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Text('暂无观看记录', style: TextStyle(color: tokens.textMutedColor, fontSize: 12.5)),
          ),
        ],
      );
    }

    final locators = <String>{};
    final posterWrap = Wrap(
      spacing: gridLayout.gap,
      runSpacing: gridLayout.gap,
      children: <Widget>[
        for (final (index, entry) in entries.take(entryLimit).indexed)
          SizedBox(
            key: locators.add(entry.locator) ? ValueKey(entry.locator) : ObjectKey(entry),
            width: gridLayout.cardWidth,
            child: VelaFirstScreenStagger(
              index: index,
              itemKey: entry.locator,
              child: VelaPosterCard(
                title: entry.homeTitle,
                subtitle: _formatSubtitle(entry),
                posterFile:
                    thumbnails['bgm_${entry.bangumiCoverKey}'] ??
                    (entry.bangumiSubjectId == null &&
                            entry.bangumiCoverUrl == null &&
                            entry.rejectedBangumiSubjectId == null
                        ? thumbnails['hint_${entry.thumbnailSourceKey}']
                        : null),
                fallbackThumbnailFile: thumbnails[entry.thumbnailKey],
                progress: entry.progress,
                posterAspectRatio: gridLayout.posterAspectRatio,
                onTap: () => onOpen(entry),
                onDelete: () => onRemove(entry),
                onSecondaryTapUp: (details) => onContextMenu(entry, details.globalPosition),
              ),
            ),
          ),
      ],
    );

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[header, const SizedBox(height: 10), posterWrap],
    );

    if (gridLayout.centered) {
      return Center(
        child: SizedBox(width: gridLayout.gridWidth + 0.5, child: content),
      );
    }
    return content;
  }

  static String _formatSubtitle(RecentWatchEntry entry) {
    final episode = entry.titleClaims.episodeNumber;
    return [
      if (episode != null) '第 $episode 集',
      '${_formatClock(entry.lastPosition)} / ${_formatClock(entry.duration)}',
    ].join(' · ');
  }

  static String _formatClock(Duration d) {
    if (d <= Duration.zero) return '00:00';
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
