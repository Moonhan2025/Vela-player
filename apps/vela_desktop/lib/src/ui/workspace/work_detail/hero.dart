import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../appearance_tokens_ext.dart';
import '../../vela_micro_widgets.dart' show VelaOverflowText;
import '../../chromatic_mist_background.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../../vela_shell_page.dart' show VelaShellPage;
import '../offline_metadata_notice.dart';
import '../workspace_transition.dart';
import 'controls.dart';
import 'hero_widgets.dart';
import 'models.dart';
import 'view.dart' show WorkDetailView;

abstract class WorkHeroState extends WorkControlsState {
  void backFromDetail();
  bool _ratingExpanded = false;
  bool _tagsExpanded = false;

  @override
  void didUpdateWidget(covariant WorkDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model.workId != widget.model.workId) {
      recoveredPoster = null;
      _ratingExpanded = _tagsExpanded = false;
    }
  }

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
    final url = posterAddress(poster);
    final backdropUrl = url.isEmpty ? null : url;
    final recovered = recoveredPoster?.$2 == backdropUrl ? recoveredPoster?.$1 : null;
    final backdropFile = recovered ?? poster.posterFile ?? poster.fallbackThumbnailFile;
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
                          child: _buildHeroRightColumn(
                            tokens, model, showActions: true, lowHeight: lowHeight, posterHeight: posterWidth * 1.5,
                          ),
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
      duration: const Duration(milliseconds: 320),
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
    final resume = model.resume;
    final rawNearby = resume.unknownCutWithProgress && model.chapterByKey(resume.chapterKey) != null
        ? resume.nearbyPositionMs
        : null;
    // Display threshold only: compare raw ms against ceil(min(30000, durationMs * 0.02)).
    final durationMs = resume.durationMs;
    final thresholdMs = (durationMs != null && durationMs > 0)
        ? math.min(30000, (durationMs * 2 + 99) ~/ 100)
        : 30000;
    final nearby = rawNearby != null && rawNearby >= thresholdMs ? rawNearby : null;
    final nearbyBtn = nearby == null
        ? null
        : Semantics(
            hint: '不同片源的续播位置可能有偏差',
            child: TextButton.icon(
              key: const ValueKey<String>('work-detail-nearby'),
              style: TextButton.styleFrom(
                foregroundColor: tokens.textSecondaryColor,
                minimumSize: const Size(0, 34),
                padding: btnPad,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(fontSize: VelaTypographyTokens.label),
              ),
              onPressed: canContinue ? handleNearby : null,
              icon: const Icon(Icons.history_rounded, size: 16),
              label: Text('从 ${formatWorkTime(nearby)} 附近继续'),
            ),
          );
    final favorite = OutlinedButton.icon(
      key: const ValueKey<String>('work-detail-favorite'),
      style: OutlinedButton.styleFrom(
        foregroundColor: model.isFavorite ? tokens.accentTextColor : tokens.textPrimaryColor,
        disabledForegroundColor: tokens.textDisabledColor,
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
    final favoriteBtn = Semantics(toggled: model.isFavorite, child: favorite);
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
        children: <Widget>[continueBtn, favoriteBtn, ?probeBtn, overflow, ?nearbyBtn],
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
        if (nearbyBtn != null) ...<Widget>[const SizedBox(height: 6), nearbyBtn],
      ],
    );
  }

  Widget _buildHeroOverflowMenu(VelaVisualTokens tokens) {
    final correction = widget.model.correction;
    PopupMenuItem<String> action(String id, IconData icon, String label, {bool enabled = true}) {
      final color = enabled ? tokens.textPrimaryColor : tokens.textDisabledColor;
      return PopupMenuItem(
        key: ValueKey('work-detail-$id'),
        value: id,
        enabled: enabled,
        child: Row(
          children: [
            Icon(icon, size: 16, color: enabled ? tokens.textSecondaryColor : color),
            const SizedBox(width: 8),
            Text(label, style: TextStyle(color: color)),
          ],
        ),
      );
    }

    return PopupMenuButton<String>(
      key: const ValueKey<String>('work-detail-hero-overflow'),
      tooltip: '',
      color: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      onSelected: (value) {
        switch (value) {
          case 'start-over':
            handleStartFromBeginning();
          case 'series-guide':
            widget.onOpenSeriesGuide?.call();
          case 'add-source':
            unawaited(addSourceFromHero());
          case 'correction-correct':
            widget.onCorrect?.call();
          case 'correction-lock':
            widget.onCorrectionLockChanged?.call(!widget.model.correction.locked);
          case 'correction-undo':
            widget.onUndoCorrection?.call();
        }
      },
      itemBuilder: (_) => [
        if (canContinue) action('start-over', Icons.replay_rounded, '从头看'),
        if (widget.onOpenSeriesGuide != null) action('series-guide', Icons.menu_book_rounded, '系列与观看指南'),
        action('add-source', Icons.add_link_rounded, handlingImport ? '正在添加…' : '添加播放来源',
            enabled: selectedChapter != null && widget.onAddPlaySource != null && !handlingImport),
        if (widget.onCorrect != null) action('correction-correct', Icons.edit_outlined, '纠错'),
        if (widget.onCorrectionLockChanged != null)
          action('correction-lock', correction.locked ? Icons.lock_open_rounded : Icons.lock_outline_rounded,
              correction.locked ? '解锁' : '锁定'),
        if (widget.onUndoCorrection != null)
          action('correction-undo', Icons.undo_rounded, '撤销', enabled: correction.canUndo),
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
          key: heroMenuIcon,
          semanticLabel: '更多操作',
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
    double posterHeight = 0,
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
    final title = scope?.title(model.workId, model.title) ?? model.title;
    if (showActions && originalTitle != null && originalTitle != title && !metaParts.contains(originalTitle)) {
      metaParts.add(originalTitle);
    }
    final metadata = metaParts.join(' · ');
    final seen = {
      title.trim().toLowerCase(),
      for (final part in metaParts) part.toLowerCase(),
      if (detail != null && detail.date.length >= 4) detail.date.substring(0, 4),
    };
    final tags = [
      for (final tag in detail?.tags ?? const <BangumiSubjectTag>[])
        if (tag.name.trim().isNotEmpty && seen.add(tag.name.trim().toLowerCase()))
          tag.name.trim(),
    ];
    final rating = detail?.rating;
    final collection = detail?.collection;
    final hasStats = collection != null &&
        (collection.collect > 0 || collection.doing > 0 || collection.wish > 0);
    final loading = detail == null && model.isLoading;
    return ConstrainedBox(
      key: const ValueKey<String>('work-detail-hero-right-column'),
      constraints: BoxConstraints(minHeight: posterHeight),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          VelaOverflowText(
            title,
            maxLines: showActions ? 1 : 2,
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: 26,
              fontWeight: FontWeight.w800,
              height: 1.24,
              letterSpacing: -0.3,
            ),
          ),
          if (!showActions && originalTitle != null && originalTitle != title) ...[
            const SizedBox(height: 4),
            VelaOverflowText(
              originalTitle,
              style: TextStyle(fontSize: 13, color: tokens.textSecondaryColor),
            ),
          ],
          // Keep the same single metadata line while the catalogue resolves.
          if (showActions || metadata.isNotEmpty) ...[
            const SizedBox(height: 4),
            VelaOverflowText(
              metadata,
              maxLines: 1,
              style: TextStyle(
                color: tokens.textSecondaryColor,
                fontSize: VelaTypographyTokens.label,
                height: 1.35,
              ),
            ),
          ],
          if (showActions) ...[
            SizedBox(height: gap),
            _buildHeroActions(tokens, model, inline: true),
          ],
          if (rating != null || hasStats) ...[
            SizedBox(height: gap),
            Wrap(
              spacing: 20,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (rating != null)
                  buildRatingPanel(
                    tokens,
                    rating,
                    expanded: _ratingExpanded,
                    onToggle: () => setState(() => _ratingExpanded = !_ratingExpanded),
                  ),
                if (hasStats)
                  CollectionStatsStrip(
                    key: const ValueKey<String>('work-detail-watch-stats'),
                    collect: collection.collect,
                    doing: collection.doing,
                    wish: collection.wish,
                  ),
              ],
            ),
            if (_ratingExpanded && rating != null && rating.counts.values.any((c) => c > 0))
              buildRatingDistribution(tokens, rating, model.workId),
          ],
          if (loading) _buildHeroLoadingSkeleton(tokens, synopsis.isEmpty),
          if (synopsis.isNotEmpty && !metaParts.contains(synopsis)) ...[
            SizedBox(height: tight),
            _buildSynopsis(tokens, synopsis, lowHeight ? 2 : 3),
          ],
          if (tags.isNotEmpty) ...[
            SizedBox(height: gap),
            Wrap(
              key: const ValueKey<String>('work-detail-top-tags'),
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final tag in _tagsExpanded ? tags : tags.take(4))
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                    decoration: BoxDecoration(
                      color: tokens.insetSurfaceColor,
                      borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                    ),
                    child: Text(
                      tag,
                      style: TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.caption),
                    ),
                  ),
                if (tags.length > 4)
                  _toggle(tokens, 'work-detail-tags-toggle', _tagsExpanded ? '收起' : '+${tags.length - 4}',
                      () => setState(() => _tagsExpanded = !_tagsExpanded)),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _toggle(VelaVisualTokens tokens, String key, String label, VoidCallback onPressed) {
    return TextButton(
      key: ValueKey<String>(key),
      style: TextButton.styleFrom(
        foregroundColor: tokens.focusRingColor,
        minimumSize: const Size(0, 26),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: VelaTypographyTokens.caption, fontWeight: FontWeight.w600),
      ),
      onPressed: onPressed,
      child: Text(label),
    );
  }

  Widget _buildSynopsis(VelaVisualTokens tokens, String synopsis, int lines) {
    final style = DefaultTextStyle.of(context).style.merge(
      TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.body, height: 1.5),
    );
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 680),
      child: LayoutBuilder(builder: (context, constraints) {
        final measure = TextPainter(
          text: TextSpan(text: synopsis, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: lines,
          ellipsis: '…',
        )..layout(maxWidth: constraints.maxWidth);
        final truncated = measure.didExceedMaxLines;
        measure.dispose();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AnimatedSize(
              alignment: Alignment.topLeft,
              duration: workspaceMotionDisabled(context) ? Duration.zero : const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              child: Text(
                synopsis,
                maxLines: synopsisExpanded ? null : lines,
                overflow: synopsisExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
                style: style,
              ),
            ),
            if (truncated)
              _toggle(tokens, 'work-detail-synopsis-toggle', synopsisExpanded ? '收起简介' : '展开全部',
                  () => setState(() => synopsisExpanded = !synopsisExpanded)),
          ],
        );
      }),
    );
  }

  Widget _buildHeroLoadingSkeleton(VelaVisualTokens tokens, bool showSynopsis) {
    final tint = tokens.insetSurfaceColor.withValues(alpha: tokens.isLight ? 0.92 : 0.72);
    return Column(
      key: const ValueKey<String>('work-detail-hero-skeleton'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final fraction in [0.54, if (showSynopsis) ...[0.92, 0.72], 0.36])
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: FractionallySizedBox(
              widthFactor: fraction,
              child: DecoratedBox(
                decoration: BoxDecoration(color: tint, borderRadius: BorderRadius.circular(6)),
                child: const SizedBox(height: 14),
              ),
            ),
          ),
      ],
    );
  }
}
