import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../offline_metadata_notice.dart';
import 'controls.dart';
import 'hero_widgets.dart';
import 'models.dart';

abstract class WorkHeroState extends WorkControlsState {
  Widget buildAtmosphericHeroSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    final poster = model.posterModel(context);
    final backdropUrl = poster.subjectDetail?.coverUrl ?? poster.posterUrl;
    final backdropFile = poster.posterFile ?? poster.fallbackThumbnailFile;
    return Stack(
      children: <Widget>[
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 460,
          child: AtmosphericBackdrop(
            file: backdropFile,
            url: backdropUrl,
            gradientPlaceholder: model.gradientPlaceholder,
            surfaceColor: tokens.surfaceColor,
            insetSurfaceColor: tokens.insetSurfaceColor,
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 40, 28, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (widget.onBack != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: _buildBackCapsule(tokens),
                )
              else
                const SizedBox(height: 6),
              const SizedBox(height: 16),
              LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 720;
                  if (wide) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: 220,
                          child: _buildHeroLeftColumn(tokens, model),
                        ),
                        const SizedBox(width: 28),
                        Expanded(child: _buildHeroRightColumn(tokens, model)),
                      ],
                    );
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          SizedBox(
                            width: 156,
                            child: _buildHeroLeftColumn(
                              tokens,
                              model,
                              compact: true,
                            ),
                          ),
                          const SizedBox(width: 18),
                          Expanded(child: _buildHeroRightColumn(tokens, model)),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildBackCapsule(VelaVisualTokens tokens) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const ValueKey<String>('stream-workspace-back-work'),
        onTap: widget.onBack,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xB814171F),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.arrow_back_rounded, size: 16, color: Colors.white),
              SizedBox(width: 6),
              Text(
                '返回',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: VelaTypographyTokens.label,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeroLeftColumn(
    VelaVisualTokens tokens,
    WorkDetailViewModel model, {
    bool compact = false,
  }) {
    final collection = model.subjectDetail?.collection;
    final hasStats =
        collection != null &&
        (collection.collect > 0 || collection.doing > 0 || collection.wish > 0);
    final probeCount = widget.enabledOnlineSourceCount;
    final probeLabel = probeCount != null ? '来源 $probeCount' : '来源';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          decoration: BoxDecoration(
            borderRadius: VelaVisualTokensFlutterX.posterRadius,
            border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
            boxShadow: const <BoxShadow>[
              BoxShadow(
                color: Color(0x80000000),
                blurRadius: 24,
                offset: Offset(0, 12),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: VelaVisualTokensFlutterX.posterRadius,
            child: AspectRatio(
              aspectRatio: 2 / 3,
              child: buildPoster(model.posterModel(context), tokens),
            ),
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          key: const ValueKey<String>('work-detail-continue'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.onAccentColor,
            disabledBackgroundColor: Colors.white12,
            disabledForegroundColor: Colors.white38,
            minimumSize: Size.fromHeight(compact ? 38 : 42),
            shape: const StadiumBorder(),
            textStyle: const TextStyle(
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
          onPressed: canContinue ? handleContinue : null,
          icon: const Icon(Icons.play_arrow_rounded, size: 19),
          label: Text(
            continueLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(
              child: OutlinedButton.icon(
                key: const ValueKey<String>('work-detail-favorite'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: model.isFavorite
                      ? tokens.accentSoftColor
                      : Colors.white.withValues(alpha: 0.86),
                  backgroundColor: model.isFavorite
                      ? tokens.accentColor.withValues(alpha: 0.14)
                      : Colors.white.withValues(alpha: 0.04),
                  side: BorderSide(
                    color: model.isFavorite
                        ? tokens.accentColor.withValues(alpha: 0.65)
                        : tokens.hairlineBorderColor,
                  ),
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: widget.onFavoriteChanged == null
                    ? null
                    : () => widget.onFavoriteChanged!(!model.isFavorite),
                icon: Icon(
                  model.isFavorite
                      ? Icons.favorite_rounded
                      : Icons.favorite_border_rounded,
                  size: 15,
                ),
                label: Text(
                  model.isFavorite ? '已追番' : '追番',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: VelaTypographyTokens.label,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            if (widget.onOpenSourceProbeSheet != null) ...<Widget>[
              const SizedBox(width: 6),
              OutlinedButton(
                key: const ValueKey<String>('work-detail-open-source-probe'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white.withValues(alpha: 0.86),
                  backgroundColor: Colors.white.withValues(alpha: 0.04),
                  side: BorderSide(color: tokens.hairlineBorderColor),
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: widget.onOpenSourceProbeSheet,
                child: Text(
                  probeLabel,
                  style: const TextStyle(
                    fontSize: VelaTypographyTokens.label,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
            const SizedBox(width: 6),
            _buildHeroOverflowMenu(tokens),
          ],
        ),
        if (hasStats) ...<Widget>[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.04),
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: CollectionStatCell(
                    label: '看过',
                    value: formatCount(collection.collect),
                  ),
                ),
                Container(
                  width: 1,
                  height: 22,
                  color: tokens.hairlineBorderColor,
                ),
                Expanded(
                  child: CollectionStatCell(
                    label: '在看',
                    value: formatCount(collection.doing),
                  ),
                ),
                Container(
                  width: 1,
                  height: 22,
                  color: tokens.hairlineBorderColor,
                ),
                Expanded(
                  child: CollectionStatCell(
                    label: '想看',
                    value: formatCount(collection.wish),
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHeroOverflowMenu(VelaVisualTokens tokens) {
    return PopupMenuButton<String>(
      key: const ValueKey<String>('work-detail-hero-overflow'),
      tooltip: '更多操作',
      color: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      onSelected: (value) {
        switch (value) {
          case 'start_over':
            handleStartFromBeginning();
          case 'series_guide':
            widget.onOpenSeriesGuide?.call();
          case 'add_source':
            unawaited(handleAddPlaySource());
        }
      },
      itemBuilder: (_) => <PopupMenuEntry<String>>[
        if (canContinue)
          const PopupMenuItem<String>(
            value: 'start_over',
            child: Row(
              children: <Widget>[
                Icon(Icons.replay_rounded, size: 16, color: Colors.white70),
                SizedBox(width: 8),
                Text('从头看', style: TextStyle(color: Colors.white)),
              ],
            ),
          ),
        if (widget.onOpenSeriesGuide != null)
          const PopupMenuItem<String>(
            value: 'series_guide',
            child: Row(
              children: <Widget>[
                Icon(Icons.menu_book_rounded, size: 16, color: Colors.white70),
                SizedBox(width: 8),
                Text('系列与观看指南', style: TextStyle(color: Colors.white)),
              ],
            ),
          ),
        if (widget.onAddPlaySource != null)
          const PopupMenuItem<String>(
            value: 'add_source',
            child: Row(
              children: <Widget>[
                Icon(Icons.add_link_rounded, size: 16, color: Colors.white70),
                SizedBox(width: 8),
                Text('添加播放来源', style: TextStyle(color: Colors.white)),
              ],
            ),
          ),
      ],
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.04),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: const Icon(
          Icons.more_horiz_rounded,
          size: 18,
          color: Colors.white70,
        ),
      ),
    );
  }

  Widget _buildHeroRightColumn(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    final detail = model.subjectDetail;
    final originalTitle = (model.originalTitle?.trim().isNotEmpty ?? false)
        ? model.originalTitle!.trim()
        : (detail != null &&
                  detail.name.trim().isNotEmpty &&
                  detail.name.trim() != model.title.trim()
              ? detail.name.trim()
              : null);

    final metaParts = <String>[];
    if (detail != null && detail.date.trim().isNotEmpty) {
      metaParts.add(detail.date.trim());
    }
    if (detail != null && detail.eps > 0) {
      metaParts.add('共 ${detail.eps} 集');
    }
    if (detail != null &&
        detail.studio != null &&
        detail.studio!.trim().isNotEmpty) {
      metaParts.add(detail.studio!.trim());
    }
    for (final item in model.metadata) {
      final trimmed = item.trim();
      if (trimmed.isEmpty) continue;
      if (!metaParts.contains(trimmed)) metaParts.add(trimmed);
    }

    final scope = OfflineMetadataScope.of(context);
    final synopsis = (detail != null && detail.summary.trim().isNotEmpty)
        ? detail.summary.trim()
        : scope?.synopsis(model.workId, model.subtitle.trim()) ?? model.subtitle.trim();
    final canExpandSynopsis = synopsis.length > 110 || synopsis.contains('\n');
    final topTags =
        detail?.tags.take(8).toList(growable: false) ??
        const <BangumiSubjectTag>[];

    final resumeChapter = widget.model.chapterByKey(model.resume.chapterKey);
    final showUnknownCut =
        model.resume.unknownCutWithProgress && resumeChapter != null;
    final nearby = model.resume.nearbyPositionMs;
    final canNearby =
        resumeChapter != null &&
        showUnknownCut &&
        nearby != null &&
        widget.onPlayChapter != null &&
        resolveSelection(resumeChapter) != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          scope?.title(model.workId, model.title) ?? model.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 26,
            fontWeight: FontWeight.w800,
            height: 1.24,
            letterSpacing: -0.3,
          ),
        ),
        if (originalTitle != null) ...<Widget>[
          const SizedBox(height: 4),
          Text(
            originalTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white60,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
        if (metaParts.isNotEmpty) ...<Widget>[
          const SizedBox(height: 10),
          Text(
            metaParts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: VelaTypographyTokens.label,
              height: 1.35,
            ),
          ),
        ],
        if (detail?.rating != null) ...<Widget>[
          const SizedBox(height: 14),
          _buildRatingPanel(tokens, detail!.rating!),
        ],
        if (synopsis.isNotEmpty) ...<Widget>[
          const SizedBox(height: 14),
          Text(
            synopsis,
            maxLines: synopsisExpanded ? null : 3,
            overflow: synopsisExpanded
                ? TextOverflow.visible
                : TextOverflow.ellipsis,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.78),
              fontSize: VelaTypographyTokens.body,
              height: 1.55,
            ),
          ),
          if (canExpandSynopsis) ...<Widget>[
            const SizedBox(height: 4),
            GestureDetector(
              key: const ValueKey<String>('work-detail-synopsis-toggle'),
              onTap: () => setState(() => synopsisExpanded = !synopsisExpanded),
              child: Text(
                synopsisExpanded ? '收起简介' : '展开全部',
                style: TextStyle(
                  color: tokens.accentSoftColor,
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
        if (topTags.isNotEmpty) ...<Widget>[
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final tag in topTags)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.06),
                    borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                    border: Border.all(
                      color: Colors.white.withValues(alpha: 0.12),
                    ),
                  ),
                  child: Text(
                    tag.name,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.caption,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (showUnknownCut) ...<Widget>[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            decoration: BoxDecoration(
              color: kControlCenterWarning.withValues(alpha: 0.10),
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
              border: Border.all(
                color: kControlCenterWarning.withValues(alpha: 0.32),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '缺少剪辑信息，默认从头播放；也可从上次附近位置显式继续。',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: VelaTypographyTokens.caption,
                    height: 1.4,
                  ),
                ),
                if (nearby != null) ...<Widget>[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('work-detail-nearby'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: BorderSide(color: tokens.hairlineBorderColor),
                      minimumSize: const Size(0, 30),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      shape: const RoundedRectangleBorder(
                        borderRadius: VelaVisualTokensFlutterX.controlRadius,
                      ),
                    ),
                    onPressed: canNearby ? handleNearby : null,
                    icon: const Icon(Icons.history_rounded, size: 15),
                    label: Text('从附近 ${formatWorkTime(nearby)} 继续'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildRatingPanel(
    VelaVisualTokens tokens,
    BangumiSubjectRating rating,
  ) {
    final fullStars = (rating.score / 2.0).floor().clamp(0, 5);
    final hasHalf = (rating.score / 2.0) - fullStars >= 0.5;
    final hasCounts = rating.counts.values.any((c) => c > 0);

    return Align(
      alignment: Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 468),
        child: Padding(
          key: const ValueKey<String>('work-detail-rating-panel'),
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: <Widget>[
                      Text(
                        rating.score > 0
                            ? rating.score.toStringAsFixed(1)
                            : '--',
                        style: const TextStyle(
                          color: Color(0xFFFFCA61),
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          height: 1.0,
                        ),
                      ),
                      if (rating.rank != null) ...<Widget>[
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: tokens.accentColor.withValues(alpha: 0.16),
                            borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                            border: Border.all(
                              color: tokens.accentColor.withValues(alpha: 0.45),
                            ),
                          ),
                          child: Text(
                            '#${rating.rank}',
                            style: TextStyle(
                              color: tokens.accentSoftColor,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      for (var i = 0; i < 5; i++)
                        Icon(
                          i < fullStars
                              ? Icons.star_rounded
                              : (i == fullStars && hasHalf
                                    ? Icons.star_half_rounded
                                    : Icons.star_border_rounded),
                          size: 14,
                          color: const Color(0xFFFFCA61),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${formatCount(rating.total)} 人评分',
                    style: const TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                ],
              ),
              if (hasCounts) ...<Widget>[
                const SizedBox(width: 26),
                Flexible(
                  child: SizedBox(
                    width: 256,
                    height: 58,
                    child: RatingHistogram(
                      workId: widget.model.workId,
                      counts: rating.counts,
                      barColor: tokens.accentColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
