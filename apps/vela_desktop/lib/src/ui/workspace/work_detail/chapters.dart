import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_session_binding.dart';
import '../stream_cover_image.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';

import 'hero.dart';
import 'hero_widgets.dart';
import 'models.dart';

abstract class WorkChaptersState extends WorkHeroState {
  Widget buildSeasonSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
    WorkSeasonViewData? selectedSeason,
  ) {
    if (model.seasons.isEmpty) {
      return const SizedBox.shrink();
    }
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        for (final season in model.seasons)
          ChoiceChip(
            key: ValueKey<String>('work-detail-season-${season.seasonKey}'),
            label: Text(season.label),
            selected: selectedSeason?.seasonKey == season.seasonKey,
            chipAnimationStyle: controlCenterChipAnimation(tokens),
            selectedColor: tokens.accentColor.withValues(alpha: 0.24),
            checkmarkColor: tokens.accentColor,
            onSelected: (_) => selectSeason(season),
          ),
      ],
    );
  }

  Widget buildChaptersSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
    List<WorkChapterViewData> chapters,
    WorkChapterViewData? selectedChapter,
    StreamPlayPhaseState? activePhase,
  ) {
    if (chapters.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.cardRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: const Text('当前季度暂无可显示的章节。', style: controlCenterSecondaryText),
      );
    }

    if (!episodeGridView) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final chapter in chapters) ...<Widget>[
            _buildChapterListRow(
              tokens,
              chapter,
              selected: selectedChapter?.chapterKey == chapter.chapterKey,
              activePhase: activePhase?.chapterKey == chapter.chapterKey
                  ? activePhase
                  : null,
            ),
            const SizedBox(height: 4),
          ],
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final columns = width >= 1060
            ? 5
            : (width >= 780 ? 4 : (width >= 520 ? 3 : 2));
        const spacing = 10.0;
        final cardWidth = (width - spacing * (columns - 1)) / columns;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: <Widget>[
            for (final chapter in chapters)
              SizedBox(
                width: cardWidth,
                child: _buildChapterGridCard(
                  tokens,
                  chapter,
                  selected: selectedChapter?.chapterKey == chapter.chapterKey,
                  activePhase: activePhase?.chapterKey == chapter.chapterKey
                      ? activePhase
                      : null,
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildChapterGridCard(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = chapterLeadingLabel(chapter);
    final summary = sourceSummary(chapter);
    final isLoadingPhase = activePhase != null;
    final stillUrl = chapter.stillUrl?.trim();
    final hasRemoteStill = stillUrl != null && stillUrl.isNotEmpty;
    final localThumb = chapter.thumbnailFile;
    final hasStill = hasRemoteStill || localThumb != null;

    final isHovered = hoveredChapterKey == chapter.chapterKey;
    final Widget card;
    if (hasStill) {
      card = MouseRegion(
        onEnter: (_) => setState(() => hoveredChapterKey = chapter.chapterKey),
        onExit: (_) {
          if (hoveredChapterKey == chapter.chapterKey) {
            setState(() => hoveredChapterKey = null);
          }
        },
        child: GestureDetector(
          key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
          behavior: HitTestBehavior.opaque,
          onTap: isLoadingPhase
              ? () => widget.onCancelPlayPhase?.call()
              : () => tapChapter(chapter),
          onSecondaryTapUp: (_) => unawaited(openSourcePicker(chapter)),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: Container(
              decoration: BoxDecoration(
                color: tokens.insetSurfaceColor,
                borderRadius: VelaVisualTokensFlutterX.cardRadius,
                border: Border.all(
                  color: isLoadingPhase
                      ? tokens.accentColor
                      : (selected
                            ? tokens.accentColor.withValues(alpha: 0.72)
                            : (isHovered
                                  ? Colors.white.withValues(alpha: 0.24)
                                  : tokens.hairlineBorderColor)),
                  width: isLoadingPhase || selected ? 1.4 : 1.0,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  if (hasRemoteStill)
                    StreamCoverImage(
                      key: ValueKey<String>(
                        'work-detail-chapter-still-${chapter.chapterKey}',
                      ),
                      url: stillUrl,
                      fit: BoxFit.cover,
                      borderRadius: BorderRadius.zero,
                      placeholder: localThumb != null
                          ? Image.file(
                              localThumb,
                              fit: BoxFit.cover,
                              cacheWidth: 400,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) =>
                                  ColoredBox(color: tokens.insetSurfaceColor),
                            )
                          : ColoredBox(color: tokens.insetSurfaceColor),
                    )
                  else if (localThumb != null)
                    Image.file(
                      localThumb,
                      key: ValueKey<String>(
                        'work-detail-chapter-still-${chapter.chapterKey}',
                      ),
                      fit: BoxFit.cover,
                      cacheWidth: 400,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) =>
                          ColoredBox(color: tokens.insetSurfaceColor),
                    ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[
                          Color(0x00000000),
                          Color(0x00000000),
                          Color(0xD90A0B0F),
                        ],
                        stops: <double>[0.0, 0.52, 1.0],
                      ),
                    ),
                  ),
                  Positioned(
                    left: 8,
                    right: 6,
                    top: 6,
                    child: Row(
                      children: <Widget>[
                        if (chapter.kind != WorkChapterKind.main)
                          WorkTag(label: chapter.kind.label),
                        if (chapter.isCurrent) ...<Widget>[
                          if (chapter.kind != WorkChapterKind.main)
                            const SizedBox(width: 6),
                          WorkTag(label: '当前', color: tokens.accentSoftColor),
                        ],
                        const Spacer(),
                        if (chapter.completed)
                          Padding(
                            padding: const EdgeInsets.only(right: 2),
                            child: Icon(
                              Icons.check_rounded,
                              size: 14,
                              color: tokens.accentColor,
                            ),
                          ),
                        AnimatedOpacity(
                          duration: tokens.effectiveDuration(
                            const Duration(milliseconds: 120),
                          ),
                          opacity: isHovered ? 1.0 : 0.0,
                          alwaysIncludeSemantics: true,
                          child: IgnorePointer(
                            ignoring: !isHovered,
                            child: IconButton(
                              key: ValueKey<String>(
                                'work-detail-chapter-more-${chapter.chapterKey}',
                              ),
                              tooltip: '选择来源与线路',
                              iconSize: 16,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              onPressed: () =>
                                  unawaited(openSourcePicker(chapter)),
                              icon: const Icon(
                                Icons.more_horiz_rounded,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    left: 9,
                    right: 9,
                    bottom: 8,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            if (leading.isNotEmpty) ...<Widget>[
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: isLoadingPhase || selected
                                      ? tokens.accentColor.withValues(
                                          alpha: 0.90,
                                        )
                                      : const Color(0xB80A0B0F),
                                  borderRadius:
                                      VelaVisualTokensFlutterX.badgeRadius,
                                ),
                                child: Text(
                                  leading,
                                  key: ValueKey<String>(
                                    'work-detail-chapter-number-${chapter.chapterKey}',
                                  ),
                                  style: TextStyle(
                                    color: isLoadingPhase || selected
                                        ? tokens.onAccentColor
                                        : Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: Text(
                                chapter.displayTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: VelaTypographyTokens.label,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (chapter.durationLabel != null &&
                                chapter.durationLabel!
                                    .trim()
                                    .isNotEmpty) ...<Widget>[
                              const SizedBox(width: 6),
                              Text(
                                chapter.durationLabel!.trim(),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (isLoadingPhase) ...<Widget>[
                          const SizedBox(height: 4),
                          Row(
                            key: ValueKey<String>(
                              'work-detail-play-phase-${chapter.chapterKey}',
                            ),
                            children: <Widget>[
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    tokens.accentColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  phaseProgressText(activePhase),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: tokens.accentSoftColor,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const Text(
                                '取消',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                          ),
                        ],
                        if (!isLoadingPhase &&
                            progress != null &&
                            !chapter.completed) ...<Widget>[
                          const SizedBox(height: 5),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: LinearProgressIndicator(
                              key: ValueKey<String>(
                                'work-detail-chapter-progress-${chapter.chapterKey}',
                              ),
                              value: progress,
                              minHeight: 2.5,
                              backgroundColor: Colors.white24,
                              valueColor: AlwaysStoppedAnimation<Color>(
                                tokens.accentColor,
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
        ),
      );
    } else {
      card = GestureDetector(
        key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
        behavior: HitTestBehavior.opaque,
        onTap: isLoadingPhase
            ? () => widget.onCancelPlayPhase?.call()
            : () => tapChapter(chapter),
        onSecondaryTapUp: (_) => unawaited(openSourcePicker(chapter)),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            color: isLoadingPhase
                ? tokens.accentColor.withValues(alpha: 0.18)
                : (selected
                      ? tokens.accentColor.withValues(alpha: 0.13)
                      : tokens.insetSurfaceColor),
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(
              color: isLoadingPhase
                  ? tokens.accentColor
                  : (selected
                        ? tokens.accentColor.withValues(alpha: 0.55)
                        : tokens.hairlineBorderColor),
              width: isLoadingPhase ? 1.4 : 1.0,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  if (leading.isNotEmpty)
                    Text(
                      leading,
                      key: ValueKey<String>(
                        'work-detail-chapter-number-${chapter.chapterKey}',
                      ),
                      style: TextStyle(
                        color: isLoadingPhase || selected
                            ? tokens.accentSoftColor
                            : Colors.white70,
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  if (chapter.kind != WorkChapterKind.main) ...<Widget>[
                    const SizedBox(width: 6),
                    WorkTag(label: chapter.kind.label),
                  ],
                  if (chapter.isCurrent) ...<Widget>[
                    const SizedBox(width: 6),
                    WorkTag(label: '当前', color: tokens.accentSoftColor),
                  ],
                  const Spacer(),
                  if (chapter.completed)
                    Padding(
                      padding: const EdgeInsets.only(right: 2),
                      child: Icon(
                        Icons.check_rounded,
                        size: 14,
                        color: tokens.accentColor,
                      ),
                    ),
                  IconButton(
                    key: ValueKey<String>(
                      'work-detail-chapter-more-${chapter.chapterKey}',
                    ),
                    tooltip: '选择来源与线路',
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 26,
                      minHeight: 26,
                    ),
                    onPressed: () => unawaited(openSourcePicker(chapter)),
                    icon: const Icon(
                      Icons.more_horiz_rounded,
                      color: Colors.white54,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                chapter.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected || isLoadingPhase
                      ? Colors.white
                      : Colors.white.withValues(alpha: 0.9),
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: selected || isLoadingPhase
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
              ),
              const SizedBox(height: 6),
              if (isLoadingPhase)
                Row(
                  key: ValueKey<String>(
                    'work-detail-play-phase-${chapter.chapterKey}',
                  ),
                  children: <Widget>[
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          tokens.accentColor,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        phaseProgressText(activePhase),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tokens.accentSoftColor,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const Text(
                      '取消',
                      style: TextStyle(color: Colors.white60, fontSize: 10.5),
                    ),
                  ],
                )
              else
                Text(
                  summary,
                  key: ValueKey<String>(
                    'work-detail-source-summary-${chapter.chapterKey}',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white54, fontSize: 11),
                ),
              if (!isLoadingPhase &&
                  progress != null &&
                  !chapter.completed) ...<Widget>[
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    key: ValueKey<String>(
                      'work-detail-chapter-progress-${chapter.chapterKey}',
                    ),
                    value: progress,
                    minHeight: 2.5,
                    backgroundColor: Colors.white12,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      tokens.accentColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (isLoadingPhase) {
      return KeyedSubtree(key: activePhaseCardKey, child: card);
    }
    return card;
  }

  Widget _buildChapterListRow(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = chapterLeadingLabel(chapter);
    final summary = sourceSummary(chapter);
    final isLoadingPhase = activePhase != null;

    final row = GestureDetector(
      key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
      behavior: HitTestBehavior.opaque,
      onTap: isLoadingPhase
          ? () => widget.onCancelPlayPhase?.call()
          : () => tapChapter(chapter),
      onSecondaryTapUp: (_) => unawaited(openSourcePicker(chapter)),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        decoration: BoxDecoration(
          color: isLoadingPhase
              ? tokens.accentColor.withValues(alpha: 0.16)
              : (selected
                    ? tokens.accentColor.withValues(alpha: 0.11)
                    : Colors.white.withValues(alpha: 0.025)),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: isLoadingPhase
              ? Border.all(color: tokens.accentColor, width: 1.3)
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (leading.isNotEmpty)
                  SizedBox(
                    width: 32,
                    child: Text(
                      leading,
                      key: ValueKey<String>(
                        'work-detail-chapter-number-${chapter.chapterKey}',
                      ),
                      style: TextStyle(
                        color: selected || isLoadingPhase
                            ? tokens.accentSoftColor
                            : Colors.white54,
                        fontSize: VelaTypographyTokens.label,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              chapter.displayTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: selected || isLoadingPhase
                                    ? Colors.white
                                    : Colors.white.withValues(alpha: 0.9),
                                fontSize: VelaTypographyTokens.body,
                                fontWeight: selected || isLoadingPhase
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          if (chapter.kind != WorkChapterKind.main) ...<Widget>[
                            const SizedBox(width: 6),
                            WorkTag(label: chapter.kind.label),
                          ],
                          if (chapter.isCurrent) ...<Widget>[
                            const SizedBox(width: 4),
                            WorkTag(label: '当前', color: tokens.accentSoftColor),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      if (isLoadingPhase)
                        Row(
                          key: ValueKey<String>(
                            'work-detail-play-phase-${chapter.chapterKey}',
                          ),
                          children: <Widget>[
                            SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.8,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  tokens.accentColor,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${phaseProgressText(activePhase)} · 点击取消',
                              style: TextStyle(
                                color: tokens.accentSoftColor,
                                fontSize: VelaTypographyTokens.caption,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        )
                      else
                        Text(
                          summary,
                          key: ValueKey<String>(
                            'work-detail-source-summary-${chapter.chapterKey}',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: VelaTypographyTokens.caption,
                          ),
                        ),
                    ],
                  ),
                ),
                if (chapter.completed)
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Icon(
                      Icons.check_rounded,
                      size: 14,
                      color: tokens.accentColor,
                    ),
                  ),
                if (chapter.durationLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Text(
                      chapter.durationLabel!,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                  ),
                IconButton(
                  key: ValueKey<String>(
                    'work-detail-chapter-more-${chapter.chapterKey}',
                  ),
                  tooltip: '选择来源与线路',
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: () => unawaited(openSourcePicker(chapter)),
                  icon: const Icon(
                    Icons.more_horiz_rounded,
                    color: Colors.white60,
                  ),
                ),
              ],
            ),
            if (!isLoadingPhase &&
                progress != null &&
                !chapter.completed) ...<Widget>[
              const SizedBox(height: 6),
              ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  key: ValueKey<String>(
                    'work-detail-chapter-progress-${chapter.chapterKey}',
                  ),
                  value: progress,
                  minHeight: 2.5,
                  backgroundColor: Colors.white12,
                  valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (isLoadingPhase) {
      return KeyedSubtree(key: activePhaseCardKey, child: row);
    }
    return row;
  }

  Widget buildFooterToolsStrip(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
    WorkChapterViewData? chapter,
  ) {
    final canAdd =
        chapter != null && widget.onAddPlaySource != null && !handlingImport;
    final hasPlayable = chapter == null
        ? false
        : resolveSelection(chapter) != null;
    final addLabel = handlingImport ? '正在添加…' : '添加播放来源';
    final correction = model.correction;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor.withValues(alpha: 0.6),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              if (canContinue)
                OutlinedButton.icon(
                  key: const ValueKey<String>('work-detail-start-over'),
                  style: _smallOutlinedStyle(tokens),
                  onPressed: handleStartFromBeginning,
                  icon: const Icon(Icons.replay_rounded, size: 14),
                  label: const Text('从头看'),
                ),
              if (widget.onOpenSeriesGuide != null)
                OutlinedButton.icon(
                  key: const ValueKey<String>('work-detail-series-guide'),
                  style: _smallOutlinedStyle(tokens),
                  onPressed: widget.onOpenSeriesGuide,
                  icon: const Icon(Icons.menu_book_rounded, size: 14),
                  label: const Text('系列与观看指南'),
                ),
              OutlinedButton.icon(
                key: const ValueKey<String>('work-detail-add-source'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.accentSoftColor,
                  side: BorderSide(
                    color: tokens.accentColor.withValues(alpha: 0.55),
                  ),
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: canAdd
                    ? () => unawaited(handleAddPlaySource())
                    : null,
                icon: const Icon(Icons.add_link_rounded, size: 14),
                label: Text(addLabel),
              ),
              OutlinedButton(
                key: const ValueKey<String>('work-detail-correction-correct'),
                style: _smallOutlinedStyle(tokens),
                onPressed: widget.onCorrect,
                child: const Text('纠错'),
              ),
              OutlinedButton(
                key: const ValueKey<String>('work-detail-correction-lock'),
                style: _smallOutlinedStyle(tokens),
                onPressed: widget.onCorrectionLockChanged == null
                    ? null
                    : () => widget.onCorrectionLockChanged!(!correction.locked),
                child: Text(correction.locked ? '解锁' : '锁定'),
              ),
              OutlinedButton(
                key: const ValueKey<String>('work-detail-correction-undo'),
                style: _smallOutlinedStyle(tokens),
                onPressed: correction.canUndo ? widget.onUndoCorrection : null,
                child: const Text('撤销'),
              ),
            ],
          ),
          if (chapter != null && !hasPlayable) ...<Widget>[
            const SizedBox(height: 8),
            const Text(
              '当前集暂无播放来源，可添加来源后继续播放。',
              style: controlCenterSecondaryText,
            ),
          ],
          if (localNotice != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              localNotice!,
              key: const ValueKey<String>('work-detail-import-notice'),
              style: const TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }

  ButtonStyle _smallOutlinedStyle(VelaVisualTokens tokens) =>
      OutlinedButton.styleFrom(
        foregroundColor: Colors.white70,
        side: BorderSide(color: tokens.hairlineBorderColor),
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );
}
