import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../chromatic_mist_background.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../../vela_shell_page.dart' show VelaShellPage;
import '../../control_center/control_center_widgets.dart';
import '../offline_metadata_notice.dart';
import 'controls.dart';
import 'hero_widgets.dart';
import 'models.dart';

abstract class WorkHeroState extends WorkControlsState {
  void backFromDetail();
  ChromaticAmbientController? _ambient;
  State<VelaShellPage>? _ambientOwner;
  String? _coverSource;

  void releaseCoverSource() {
    final source = _coverSource;
    final owner = _ambientOwner;
    final ambient = _ambient;
    _coverSource = null;
    if (source == null || ambient == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // The shell disposes its controller when the entire window is removed.
      if ((owner?.mounted ?? true) && (!mounted || _coverSource != source)) {
        ambient.clearCoverSource(source);
      }
    });
  }

  Widget buildAtmosphericHeroSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    final poster = model.posterModel(context);
    final cover = poster.subjectDetail?.coverUrl?.trim();
    final backdropUrl = cover?.isNotEmpty == true ? cover : poster.posterUrl;
    final backdropFile = poster.posterFile ?? poster.fallbackThumbnailFile;
    final ambient = ChromaticAmbientScope.maybeOf(context);
    final active = TickerMode.valuesOf(context).enabled && !tokens.oledPureBlack;
    if (ambient != _ambient || !active) releaseCoverSource();
    _ambient = ambient;
    _ambientOwner = context.findAncestorStateOfType<State<VelaShellPage>>();
    final lowHeight = MediaQuery.sizeOf(context).height <= 780;
    final posterWidth = lowHeight ? 168.0 : 204.0;
    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        // A compact hero must still reach the transparent end of the mask.
        if (!tokens.oledPureBlack)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 540,
            child: IgnorePointer(
              child: AtmosphericBackdrop(
                file: backdropFile,
                url: backdropUrl,
                gradientPlaceholder: model.gradientPlaceholder,
                onCoverReady: (file) {
                  if (!mounted || !active || ambient == null) return;
                  final seed = model.gradientPlaceholder?.startColorArgb;
                  final source =
                      'detail:${model.workId}:${file?.path ?? backdropUrl ?? seed}';
                  _coverSource = source;
                  ambient.setCoverSource(
                    sourceId: source,
                    imageProvider: file == null ? null : FileImage(file),
                    fallbackColor: seed == null ? tokens.accentColor : Color(seed),
                  );
                },
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            widget.leftSafeInset + 28,
            lowHeight ? 34 : 40,
            28,
            lowHeight ? 10 : 16,
          ),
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
              SizedBox(height: lowHeight ? 10 : 16),
              LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 720;
                  if (wide) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        SizedBox(
                          width: posterWidth,
                          child: _buildHeroLeftColumn(tokens, model, showActions: false),
                        ),
                        const SizedBox(width: 28),
                        Expanded(
                          child: _buildHeroRightColumn(tokens, model, showActions: true, lowHeight: lowHeight),
                        ),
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
      color: tokens.canvasColor.withValues(alpha: 0),
      child: InkWell(
        key: const ValueKey<String>('stream-workspace-back-work'),
        onTap: backFromDetail,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: tokens.cardSurfaceColor,
            boxShadow: tokens.isLight ? const [] : tokens.cardDropShadows,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                Icons.arrow_back_rounded,
                size: 16,
                color: tokens.textPrimaryColor,
              ),
              const SizedBox(width: 6),
              Text(
                '返回',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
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
    bool showActions = true,
  }) {
    final poster = VelaPosterFlightTarget(
      workKey: model.workId,
      child: Container(
        decoration: tokens.glassRimDecoration(VelaVisualTokensFlutterX.posterRadius),
        clipBehavior: Clip.antiAlias,
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: buildPoster(model.posterModel(context), tokens),
        ),
      ),
    );
    if (!showActions) return poster;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        poster,
        const SizedBox(height: 14),
        _buildHeroActions(tokens, model, compact: compact),
      ],
    );
  }

  Widget _buildHeroActions(
    VelaVisualTokens tokens,
    WorkDetailViewModel model, {
    bool compact = false,
    bool inline = false,
  }) {
    final probeCount = widget.enabledOnlineSourceCount;
    final secondaryBg = tokens.isLight ? tokens.surfaceColor : tokens.controlFillColor;
    final btnPad = EdgeInsets.symmetric(horizontal: compact ? 7 : 10);
    final continueBtn = FilledButton.icon(
      key: const ValueKey<String>('work-detail-continue'),
      style: FilledButton.styleFrom(
        backgroundColor: tokens.actionAccentColor,
        foregroundColor: tokens.onActionAccentColor,
        disabledBackgroundColor: tokens.controlFillColor,
        disabledForegroundColor: tokens.textDisabledColor,
        minimumSize: inline ? const Size(136, 36) : Size.fromHeight(compact ? 38 : 42),
        padding: inline ? const EdgeInsets.symmetric(horizontal: 18) : null,
        tapTargetSize: inline ? MaterialTapTargetSize.shrinkWrap : null,
        shape: const StadiumBorder(),
        textStyle: const TextStyle(fontSize: VelaTypographyTokens.body, fontWeight: FontWeight.w700),
      ),
      onPressed: canContinue ? handleContinue : null,
      icon: const Icon(Icons.play_arrow_rounded, size: 19),
      label: Text(continueLabel, maxLines: 1, overflow: TextOverflow.ellipsis),
    );
    final favoriteBtn = OutlinedButton.icon(
      key: const ValueKey<String>('work-detail-favorite'),
      style: OutlinedButton.styleFrom(
        foregroundColor: model.isFavorite ? tokens.focusRingColor : tokens.textPrimaryColor,
        backgroundColor: model.isFavorite
            ? (tokens.isLight ? tokens.accentSelectedBgColor : tokens.accentColor.withValues(alpha: 0.14))
            : secondaryBg,
        side: BorderSide(
          color: model.isFavorite
              ? (tokens.isLight ? tokens.accentSubtleBorderColor : tokens.accentColor.withValues(alpha: 0.65))
              : tokens.hairlineBorderColor,
        ),
        minimumSize: const Size(0, 34),
        padding: btnPad,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
      ),
      onPressed: widget.onFavoriteChanged == null ? null : () => widget.onFavoriteChanged!(!model.isFavorite),
      icon: Icon(model.isFavorite ? Icons.favorite_rounded : Icons.favorite_border_rounded, size: 15),
      label: Text(
        model.isFavorite ? '已追番' : '追番',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: VelaTypographyTokens.label, fontWeight: FontWeight.w600),
      ),
    );
    final probeBtn = widget.onOpenSourceProbeSheet == null
        ? null
        : OutlinedButton(
            key: const ValueKey<String>('work-detail-open-source-probe'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.textPrimaryColor,
              backgroundColor: secondaryBg,
              side: BorderSide(color: tokens.hairlineBorderColor),
              minimumSize: const Size(0, 34),
              padding: btnPad,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const RoundedRectangleBorder(borderRadius: VelaVisualTokensFlutterX.controlRadius),
            ),
            onPressed: widget.onOpenSourceProbeSheet,
            child: Text(
              probeCount != null ? '来源 $probeCount' : '来源',
              style: const TextStyle(fontSize: VelaTypographyTokens.label, fontWeight: FontWeight.w600),
            ),
          );
    final overflow = _buildHeroOverflowMenu(tokens);
    if (inline) {
      return Wrap(
        key: const ValueKey<String>('work-detail-hero-actions'),
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[continueBtn, favoriteBtn, ?probeBtn, overflow],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        continueBtn,
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(child: favoriteBtn),
            if (probeBtn != null) ...<Widget>[const SizedBox(width: 6), probeBtn],
            const SizedBox(width: 6),
            overflow,
          ],
        ),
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
          PopupMenuItem<String>(
            value: 'start_over',
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.replay_rounded,
                  size: 16,
                  color: tokens.textSecondaryColor,
                ),
                const SizedBox(width: 8),
                Text('从头看', style: TextStyle(color: tokens.textPrimaryColor)),
              ],
            ),
          ),
        if (widget.onOpenSeriesGuide != null)
          PopupMenuItem<String>(
            value: 'series_guide',
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.menu_book_rounded,
                  size: 16,
                  color: tokens.textSecondaryColor,
                ),
                const SizedBox(width: 8),
                Text(
                  '系列与观看指南',
                  style: TextStyle(color: tokens.textPrimaryColor),
                ),
              ],
            ),
          ),
        if (widget.onAddPlaySource != null)
          PopupMenuItem<String>(
            value: 'add_source',
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.add_link_rounded,
                  size: 16,
                  color: tokens.textSecondaryColor,
                ),
                const SizedBox(width: 8),
                Text(
                  '添加播放来源',
                  style: TextStyle(color: tokens.textPrimaryColor),
                ),
              ],
            ),
          ),
      ],
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: tokens.isLight ? tokens.surfaceColor : tokens.controlFillColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: Icon(
          Icons.more_horiz_rounded,
          size: 18,
          color: tokens.textSecondaryColor,
        ),
      ),
    );
  }

  Widget _buildHeroRightColumn(
    VelaVisualTokens tokens,
    WorkDetailViewModel model, {
    bool showActions = false,
    bool lowHeight = false,
  }) {
    final gap = lowHeight ? 8.0 : 12.0;
    final tight = lowHeight ? 6.0 : 10.0;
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
        : scope?.synopsis(model.workId, model.subtitle.trim()) ??
              model.subtitle.trim();
    final canExpandSynopsis = synopsis.length > 110 || synopsis.contains('\n');
    final topTags =
        detail?.tags.take(8).toList(growable: false) ??
        const <BangumiSubjectTag>[];

    final collection = detail?.collection;
    final hasStats =
        collection != null &&
        (collection.collect > 0 || collection.doing > 0 || collection.wish > 0);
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
      key: const ValueKey<String>('work-detail-hero-right-column'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          scope?.title(model.workId, model.title) ?? model.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: tokens.textPrimaryColor,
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
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: 13.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
        if (metaParts.isNotEmpty) ...<Widget>[
          SizedBox(height: tight),
          Text(
            metaParts.join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.label,
              height: 1.35,
            ),
          ),
        ],
        if (detail?.rating != null) ...<Widget>[
          SizedBox(height: gap),
          buildRatingPanel(tokens, detail!.rating!, model.workId),
        ],
        if (hasStats) ...<Widget>[
          SizedBox(height: tight),
          CollectionStatsStrip(
            key: const ValueKey<String>('work-detail-watch-stats'),
            collect: collection.collect,
            doing: collection.doing,
            wish: collection.wish,
          ),
        ],
        if (synopsis.isNotEmpty) ...<Widget>[
          SizedBox(height: gap),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Text(
              synopsis,
              maxLines: synopsisExpanded ? null : 3,
              overflow: synopsisExpanded
                  ? TextOverflow.visible
                  : TextOverflow.ellipsis,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.body,
                height: 1.55,
              ),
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
                  color: tokens.focusRingColor,
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ],
        if (topTags.isNotEmpty) ...<Widget>[
          SizedBox(height: gap),
          Wrap(
            key: const ValueKey<String>('work-detail-top-tags'),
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
                    color: tokens.isLight
                        ? tokens.insetSurfaceColor
                        : tokens.cardSurfaceColor,
                    borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                    border: tokens.isLight
                        ? null
                        : Border.all(color: tokens.hairlineBorderColor),
                  ),
                  child: Text(
                    tag.name,
                    style: TextStyle(
                      color: tokens.isLight
                          ? tokens.textSecondaryColor
                          : tokens.textPrimaryColor,
                      fontSize: VelaTypographyTokens.caption,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
        ],
        if (detail == null && model.isLoading)
          _buildHeroLoadingSkeleton(
            tokens,
            showMeta: metaParts.isEmpty,
            showSynopsis: synopsis.isEmpty,
          ),
        if (showActions) ...<Widget>[
          SizedBox(height: lowHeight ? 10 : 14),
          _buildHeroActions(tokens, model, inline: true),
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
                Text(
                  '缺少剪辑信息，默认从头播放；也可从上次附近位置显式继续。',
                  style: TextStyle(
                    color: tokens.textSecondaryColor,
                    fontSize: VelaTypographyTokens.caption,
                    height: 1.4,
                  ),
                ),
                if (nearby != null) ...<Widget>[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey<String>('work-detail-nearby'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: tokens.textPrimaryColor,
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

  Widget _buildHeroLoadingSkeleton(
    VelaVisualTokens tokens, {
    required bool showMeta,
    required bool showSynopsis,
  }) {
    final tint = tokens.insetSurfaceColor.withValues(alpha: tokens.isLight ? 0.92 : 0.72);
    final radius = BorderRadius.circular(6);
    Widget bar(double height, {double? width, double widthFactor = 1}) {
      final box = DecoratedBox(
        decoration: BoxDecoration(color: tint, borderRadius: radius),
        child: SizedBox(width: width, height: height),
      );
      return width != null ? box : FractionallySizedBox(widthFactor: widthFactor, child: box);
    }

    return Column(
      key: const ValueKey<String>('work-detail-hero-skeleton'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (showMeta) ...<Widget>[const SizedBox(height: 12), bar(14, widthFactor: 0.46)],
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            bar(58, width: 112),
            const SizedBox(width: 24),
            Flexible(child: bar(58, width: 220)),
          ],
        ),
        const SizedBox(height: 14),
        bar(14, widthFactor: 0.34),
        if (showSynopsis) ...<Widget>[
          const SizedBox(height: 14),
          bar(13, widthFactor: 0.92),
          const SizedBox(height: 8),
          bar(13, widthFactor: 0.86),
          const SizedBox(height: 8),
          bar(13, widthFactor: 0.60),
        ],
        const SizedBox(height: 16),
        Wrap(spacing: 8, runSpacing: 8, children: <Widget>[for (var i = 0; i < 4; i++) bar(24, width: 58)]),
      ],
    );
  }
}
