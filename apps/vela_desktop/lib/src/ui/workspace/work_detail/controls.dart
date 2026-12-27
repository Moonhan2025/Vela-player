// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../stream_cover_image.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';

import 'models.dart';
import 'selection.dart';

abstract class WorkControlsState extends WorkSelectionState {
  Widget buildSourceButton(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool grid,
  }) {
    final size = grid ? 26.0 : 32.0;
    return Builder(
      builder: (trigger) => IconButton(
        key: ValueKey('work-detail-chapter-more-${chapter.chapterKey}'),
        tooltip: '选择来源与线路',
        iconSize: grid ? 16 : 18,
        padding: EdgeInsets.zero,
        constraints: BoxConstraints(minWidth: size, minHeight: size),
        onPressed: () {
          final box = trigger.findRenderObject() as RenderBox;
          openSourcePicker(
            chapter,
            anchor: box.localToGlobal(box.size.center(Offset.zero)),
          );
        },
        icon: Icon(
          Icons.more_horiz_rounded,
          color: grid ? tokens.playbackForeground : tokens.iconSecondaryColor,
        ),
      ),
    );
  }

  Widget buildMiddleControlBar(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: tokens.hairlineBorderColor)),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 10,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Container(
            constraints: const BoxConstraints(maxWidth: 368),
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: tokens.controlFillColor,
              borderRadius: VelaVisualTokensFlutterX.cardRadius,
            ),
            child: Stack(
              children: [
                Positioned.fill(child: buildSectionIndicator()),
                Row(
                  children: [
                    for (final tab in WorkDetailSectionTab.values)
                      Expanded(child: _buildSectionTabButton(tokens, tab)),
                  ],
                ),
              ],
            ),
          ),
          if (sectionTab == WorkDetailSectionTab.episodes)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                for (final mode in WorkSourceMode.values)
                  tokens.choiceChip(
                    key: ValueKey<String>('work-detail-mode-${mode.name}'),
                    label: mode.label,
                    fontSize: 12,
                    selected: model.sourceMode == mode,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    animationStyle: controlCenterChipAnimation(tokens),
                    onSelected: widget.onSourceModeChanged == null
                        ? null
                        : (_) => widget.onSourceModeChanged!(mode),
                  ),
                const SizedBox(width: 4),
                Container(
                  decoration: BoxDecoration(
                    color: tokens.insetSurfaceColor,
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: tokens.hairlineBorderColor),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        key: const ValueKey<String>('work-detail-view-grid'),
                        tooltip: '网格视图',
                        iconSize: 16,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 30,
                        ),
                        padding: EdgeInsets.zero,
                        color: episodeGridView
                            ? tokens.focusRingColor
                            : tokens.textMutedColor,
                        onPressed: () {
                          if (!episodeGridView) {
                            setState(() => episodeGridView = true);
                          }
                        },
                        icon: const Icon(Icons.grid_view_rounded),
                      ),
                      IconButton(
                        key: const ValueKey<String>('work-detail-view-list'),
                        tooltip: '列表视图',
                        iconSize: 16,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 30,
                        ),
                        padding: EdgeInsets.zero,
                        color: !episodeGridView
                            ? tokens.focusRingColor
                            : tokens.textMutedColor,
                        onPressed: () {
                          if (episodeGridView) {
                            setState(() => episodeGridView = false);
                          }
                        },
                        icon: const Icon(Icons.view_list_rounded),
                      ),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildSectionTabButton(
    VelaVisualTokens tokens,
    WorkDetailSectionTab tab,
  ) {
    final active = sectionTab == tab;
    return InkWell(
      key: ValueKey<String>('work-detail-tab-${tab.name}'),
      onTap: () {
        if (sectionTab == tab) return;
        setState(() => sectionTab = tab);
        if (tab == WorkDetailSectionTab.relations) {
          widget.onShowRelations?.call();
        }
      },
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 7),
        child: Text(
          tab.label,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: active ? tokens.textPrimaryColor : tokens.textSecondaryColor,
            fontSize: VelaTypographyTokens.body,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget buildSecondaryTabPlaceholder(
    VelaVisualTokens tokens,
    WorkDetailSectionTab tab,
  ) {
    final message = switch (tab) {
      WorkDetailSectionTab.episodes => '',
      WorkDetailSectionTab.characters => '角色资料将在后续版本同步 Bangumi 角色条目。',
      WorkDetailSectionTab.staff => '制作人员表将在后续版本同步 Bangumi 职员信息。',
      WorkDetailSectionTab.relations => '关联系列信息可通过「系列与观看指南」查看或后续自动关联。',
    };
    return Container(
      key: ValueKey<String>('work-detail-tab-empty-${tab.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor.withValues(alpha: 0.72),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.auto_awesome_outlined,
            size: 18,
            color: tokens.iconSecondaryColor,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: controlCenterSecondaryText.copyWith(
                color: tokens.textSecondaryColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildChallengeOverlay(
    VelaVisualTokens tokens,
    WorkChallengeViewData challenge,
  ) {
    return ColoredBox(
      color: tokens.scrimColor.withValues(alpha: 0.58),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            key: const ValueKey<String>('work-detail-challenge-dialog'),
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
            decoration: BoxDecoration(
              color: tokens.surfaceColor,
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '需要手动验证',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  challenge.message,
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '请点击下方按钮打开独立验证窗口，完成验证后将自动继续播放。',
                  style: controlCenterSecondaryText.copyWith(
                    color: tokens.textSecondaryColor,
                  ),
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      key: const ValueKey<String>(
                        'work-detail-cancel-challenge',
                      ),
                      onPressed: widget.onCancelChallenge,
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey<String>(
                        'work-detail-open-challenge-window',
                      ),
                      style: FilledButton.styleFrom(
                        backgroundColor: tokens.actionAccentColor,
                        foregroundColor: tokens.onActionAccentColor,
                      ),
                      onPressed: widget.onOpenChallengeWindow,
                      child: const Text('打开验证窗口'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget buildLoadingCard(VelaVisualTokens tokens, WorkDetailViewModel model) {
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  model.loadingStageLabel ?? '正在加载…',
                  style: TextStyle(
                    color: tokens.textPrimaryColor,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.onCancelLoading != null)
                TextButton(
                  key: const ValueKey<String>('work-detail-cancel-loading'),
                  onPressed: widget.onCancelLoading,
                  child: const Text('取消加载'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: model.loadingProgress,
              minHeight: 4,
              backgroundColor: tokens.controlFillColor,
              valueColor: AlwaysStoppedAnimation<Color>(tokens.actionAccentColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildFailureCard(VelaVisualTokens tokens, WorkDetailViewModel model) {
    final temporary = model.allChapters.any(
      (c) => c.chapterKey.startsWith('provisional:'),
    );
    final color = temporary ? tokens.accentTextColor : kControlCenterDanger;
    return Container(
      key: const ValueKey<String>('work-detail-failure'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            temporary
                ? Icons.info_outline_rounded
                : Icons.error_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              model.failureMessage!,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
          if (widget.onRetryLoading != null)
            TextButton(
              key: const ValueKey<String>('work-detail-retry'),
              onPressed: widget.onRetryLoading,
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  Widget buildPoster(WorkDetailViewModel model, VelaVisualTokens tokens) {
    final cacheWidth = canonicalPosterCacheWidth(
      MediaQuery.devicePixelRatioOf(context),
    );
    final file = model.posterFile ?? model.fallbackThumbnailFile;
    final spec = model.gradientPlaceholder;
    final fallback = _posterFallback(spec, tokens);
    if (file != null) {
      return Image(
        image: canonicalPosterFileProvider(FileImage(file), cacheWidth),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        errorBuilder: (_, _, _) => fallback,
      );
    }
    final posterUrl = model.subjectDetail?.coverUrl?.trim().isNotEmpty == true
        ? model.subjectDetail!.coverUrl!.trim()
        : (model.posterUrl?.trim() ?? '');
    if (posterUrl.isNotEmpty) {
      return StreamCoverImage(
        url: posterUrl,
        workKey: model.workId,
        cacheWidth: cacheWidth,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        borderRadius: VelaVisualTokensFlutterX.posterRadius,
        placeholder: fallback,
      );
    }
    return fallback;
  }

  Widget _posterFallback(CoverGradientSpec? spec, VelaVisualTokens tokens) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: spec != null
              ? <Color>[Color(spec.startColorArgb), Color(spec.endColorArgb)]
              : <Color>[tokens.insetSurfaceColor, tokens.surfaceColor],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.movie_outlined,
          color: tokens.textDisabledColor,
          size: 28,
        ),
      ),
    );
  }
}
