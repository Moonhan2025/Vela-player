import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../workspace_transition.dart';
import '../../../app/playback_orchestrator/index.dart';
import '../stream_cover_image.dart';
import '../stream_workspace/session.dart';
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../../motion/vela_spring_motion.dart';
import '../../control_center/control_center_widgets.dart';

import 'hero.dart';
import 'hero_widgets.dart';
import 'models.dart';

abstract class WorkChaptersState extends WorkHeroState {
  final _cards = <String, _GridCardState>{};
  final _frames = <String, File>{};
  final _attempted = <(String, String)>{};
  final _failedUrls = <String>{};
  (String, int)? _generation;
  bool _visible = false;
  bool _scheduled = false;
  bool _busy = false;
  bool _viewportChanged = false;
  VelaPosterFlightController? _flight;
  bool _awaitingFlight = false;

  @override
  void initState() { super.initState(); scrollController.addListener(_scheduleFrames); }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final flight = VelaPosterFlightScope.readOf(context);
    if (flight != _flight) { _flight = flight; _awaitingFlight = false; }
    if ((flight?.isTransitioning ?? false) && !_awaitingFlight) {
      _awaitingFlight = true;
      flight!.whenSettled(() {
        _awaitingFlight = false;
        if (mounted) { setState(() {}); _scheduleFrames(); }
      });
    }
  }

  @override
  void dispose() { scrollController.removeListener(_scheduleFrames); super.dispose(); }

  void syncFrameViewport(bool visible) {
    final generation = (widget.model.workId, widget.model.generation);
    if (generation != _generation) {
      _generation = generation;
      _frames.clear();
      _attempted.clear();
      _failedUrls.clear();
    }
    _visible = visible;
    _scheduleFrames();
  }

  void _scheduleFrames() {
    if (!_visible || _scheduled) return;
    if (_busy) {
      _viewportChanged = true;
      return;
    }
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) unawaited(_loadVisibleFrames());
    });
  }

  bool _inViewport(String key) {
    if (!mounted || !_visible || !episodeGridView || widget.playPhase != null) {
      return false;
    }
    final viewport = viewportKey.currentContext?.findRenderObject();
    final card = _cards[key]?.context.findRenderObject();
    if (viewport is! RenderBox ||
        card is! RenderBox ||
        !card.attached ||
        !card.hasSize ||
        !viewport.hasSize) {
      return false;
    }
    final bounds =
        card.localToGlobal(Offset.zero, ancestor: viewport) & card.size;
    return bounds.overlaps(Offset.zero & viewport.size);
  }

  bool _needsFrame(WorkChapterViewData chapter) {
    final url = chapter.stillUrl?.trim() ?? '';
    return (url.isEmpty || _failedUrls.contains(url)) &&
        chapter.thumbnailFile == null &&
        !_frames.containsKey(chapter.chapterKey);
  }

  Future<void> _loadVisibleFrames() async {
    if (_cards.isEmpty || _busy || !_visible || widget.model.isLoading || !episodeGridView || (_flight?.isTransitioning ?? false)) return;
    final session = context.findAncestorStateOfType<StreamSessionState>();
    if (session != null && !session.framesReady) return;
    final resolve = widget.resolveLocalFrame ?? session?.resolveChapterFrame;
    if (resolve == null) return;
    final generation = _generation;
    _busy = true;
    _viewportChanged = false;
    try {
      for (final key in _cards.keys.toList(growable: false)) {
        if (!mounted ||
            generation != _generation ||
            !_visible ||
            (session != null && !session.framesReady)) {
          break;
        }
        final chapter = widget.model.chapterByKey(key);
        if (chapter == null) continue;
        bool current() =>
            mounted &&
            generation == _generation &&
            _inViewport(key) &&
            _needsFrame(widget.model.chapterByKey(key) ?? chapter);
        if (!current()) continue;
        final sources = chapter.sources.where(
          (s) =>
              s.isLocal &&
              s.isPlayable &&
              s.effectiveRoutes.any((r) => r.available),
        );
        final source =
            sources
                .where((s) => s.sourceId == chapter.preferredSourceId)
                .firstOrNull ??
            sources.firstOrNull;
        if (source == null || !_attempted.add((key, source.sourceId))) continue;
        File? file;
        final card = _cards[key]!;
        card.setLoading(true);
        try {
          file = await resolve(chapter, source, current);
        } catch (_) {
          // A missing or unreadable local video leaves the poster in place.
        } finally {
          if (card.mounted) card.setLoading(false);
        }
        if (!current() || (session != null && !session.framesReady)) {
          if (generation == _generation) {
            _attempted.remove((key, source.sourceId));
          }
          break;
        }
        if (file != null) {
          _frames[key] = file;
          _cards[key]?.refresh();
        }
      }
    } finally {
      _busy = false;
      if (mounted && _viewportChanged) {
        _scheduleFrames();
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    }
  }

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
          tokens.choiceChip(
            key: ValueKey<String>('work-detail-season-${season.seasonKey}'),
            label: season.label,
            selected: selectedSeason?.seasonKey == season.seasonKey,
            showCheckmark: false,
            animationStyle: controlCenterChipAnimation(tokens),
            onSelected: (_) => selectSeason(season),
          ),
      ],
    );
  }

  int get chapterPageSize => 50;
  (String, String?, String?)? _pageAnchor;
  int? _pageOverride;

  int _page(int count) {
    final anchor = (widget.model.workId, selectedSeasonKey, selectedChapterKey);
    if (_pageAnchor != anchor) {
      _pageAnchor = anchor;
      _pageOverride = null;
    }
    final index = widget.model.chapterIndex(selectedChapterKey) ?? 0;
    return (_pageOverride ?? index ~/ chapterPageSize).clamp(
      0,
      (count - 1) ~/ chapterPageSize,
    );
  }

  Widget buildChapterRanges(VelaVisualTokens tokens, int count) {
    final page = _page(count);
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        for (var start = 0; start < count; start += chapterPageSize)
          tokens.choiceChip(
            key: ValueKey('work-detail-range-$start'),
            label: '${start + 1}-${(start + chapterPageSize).clamp(0, count)}',
            selected: page == start ~/ chapterPageSize,
            showCheckmark: false,
            visualDensity: VisualDensity.compact,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            animationStyle: controlCenterChipAnimation(tokens),
            onSelected: (_) => setState(() => _pageOverride = start ~/ chapterPageSize),
          ),
      ],
    );
  }

  Widget buildChaptersSection(
    VelaVisualTokens tokens,
    List<WorkChapterViewData> chapters,
    WorkChapterViewData? selectedChapter,
    StreamPlayPhaseState? activePhase,
  ) {
    if (chapters.isEmpty) {
      return SliverToBoxAdapter(
        child: Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            color: tokens.insetSurfaceColor,
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(color: tokens.hairlineBorderColor),
          ),
          child: Text('当前季度暂无可显示的章节。', style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor)),
        ),
      );
    }

    final start = _page(chapters.length) * chapterPageSize;
    final grid = episodeGridView;
    final delegate = SliverChildBuilderDelegate(
      (context, index) {
        final chapter = chapters[start + index];
        final selected = selectedChapter?.chapterKey == chapter.chapterKey;
        final phase = activePhase?.chapterKey == chapter.chapterKey
            ? activePhase
            : null;
        if (!grid) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: _buildChapterListRow(
              tokens,
              chapter,
              selected: selected,
              activePhase: phase,
            ),
          );
        }
        return _GridCard(
          key: ValueKey((widget.model.generation, chapter.chapterKey)),
          owner: this,
          chapterKey: chapter.chapterKey,
          builder: (state) => _buildChapterGridCard(
            tokens,
            chapter,
            state: state,
            selected: selected,
            activePhase: phase,
          ),
        );
      },
      childCount: (chapters.length - start).clamp(0, chapterPageSize),
      addAutomaticKeepAlives: false,
    );
    if (!grid) return SliverList(delegate: delegate);
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.crossAxisExtent;
        final columns = width >= 1060
            ? 5
            : (width >= 780 ? 4 : (width >= 520 ? 3 : 2));
        return SliverGrid(
          delegate: delegate,
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 16 / 9,
          ),
        );
      },
    );
  }

  String chapterLeadingLabel(WorkChapterViewData chapter) {
    switch (chapter.kind) {
      case WorkChapterKind.recap:
        return '总';
      case WorkChapterKind.special:
        return '特';
      case WorkChapterKind.main:
        if (widget.model.isSingleMovie) return '';
    }
    final number = chapter.episodeNumber;
    return number == null ? '--' : number.toString().padLeft(2, '0');
  }

  Widget _buildChapterGridCard(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required _GridCardState state,
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = chapterLeadingLabel(chapter);

    final isLoadingPhase = activePhase != null;
    final model = widget.model;
    final remote = chapter.stillUrl?.trim();
    final ownStill = _failedUrls.contains(remote) ? null : remote;
    final thumbnailFile = chapter.thumbnailFile ?? _frames[chapter.chapterKey];
    final fallback =
        (ownStill == null || ownStill.isEmpty) && thumbnailFile == null;
    final backdrop = model.subjectDetail?.coverUrl?.trim();
    final stillUrl = fallback
        ? (backdrop != null && backdrop.isNotEmpty
              ? backdrop
              : model.posterUrl?.trim())
        : ownStill;
    final placeholder = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [tokens.insetSurfaceColor, tokens.sidebarSurfaceColor],
        ),
      ),
    );
    final flying = _flight?.isTransitioning ?? false;
    final thumbWidth = fallback ? canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context)) : 400;
    final hasRemoteStill = !flying && stillUrl != null && stillUrl.isNotEmpty;
    final localThumb = flying ? null : (fallback ? model.posterFile ?? model.fallbackThumbnailFile : thumbnailFile);

    final imageKey = ValueKey('work-detail-chapter-still-${chapter.chapterKey}');
    Widget localStill(File file) => Image.file(
      file,
      key: hasRemoteStill ? null : imageKey,
      fit: BoxFit.cover,
      cacheWidth: thumbWidth,
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, sync) => frame == null
          ? const _StillPlaceholder()
          : VelaImageFadeIn(wasSynchronouslyLoaded: sync, child: child),
      errorBuilder: (_, _, _) => placeholder,
    );
    final isHovered = state.hovered;
    final disabled = workspaceMotionDisabled(context);
    final duration = disabled ? Duration.zero : const Duration(milliseconds: 140);
    const radius = VelaVisualTokensFlutterX.cardRadius;
    final rim = tokens.glassRimDecoration(radius);
    final highlight = isLoadingPhase || selected || isHovered;
    final card = MouseRegion(
      onEnter: (_) => state.hover(true),
      onExit: (_) => state.hover(false),
      child: GestureDetector(
        key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
        behavior: HitTestBehavior.opaque,
        onTap: isLoadingPhase
            ? () => widget.onCancelPlayPhase?.call()
            : () => tapChapter(chapter),
        onSecondaryTapUp: (tap) => openSourcePicker(chapter, anchor: tap.globalPosition),
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: AnimatedContainer(
            duration: duration,
            curve: Curves.easeOutCubic,
            transform: Matrix4.translationValues(0, isHovered && !disabled ? -2 : 0, 0),
            decoration: highlight
                ? rim.copyWith(border: Border.all(color: tokens.actionAccentColor))
                : rim,
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                if (hasRemoteStill)
                  StreamCoverImage(
                    key: imageKey,
                    url: stillUrl,
                    cacheWidth: thumbWidth,
                    onFailure: fallback
                        ? null
                        : () {
                            if (!state.mounted) return;
                            _failedUrls.add(stillUrl);
                            state.refresh();
                            _scheduleFrames();
                          },
                    fit: BoxFit.cover,
                    borderRadius: BorderRadius.zero,
                    placeholder: localThumb == null ? placeholder : localStill(localThumb),
                  )
                else if (localThumb != null)
                  localStill(localThumb)
                else if (state.loading && !flying)
                  const _StillPlaceholder()
                else
                  placeholder,
                if (fallback) ColoredBox(color: tokens.curtainColor.withValues(alpha: .32)),
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[
                        tokens.curtainColor.withValues(alpha: .28),
                        tokens.curtainColor.withValues(alpha: 0),
                        tokens.curtainColor.withValues(alpha: .92),
                      ],
                      stops: const <double>[0.0, 0.35, 1.0],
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
                        WorkTag(label: '当前', color: tokens.focusRingColor),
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
                        duration: duration,
                        opacity: fallback || isHovered ? 1.0 : 0.0,
                        alwaysIncludeSemantics: true,
                        child: IgnorePointer(
                          ignoring: !fallback && !isHovered,
                          child: buildSourceButton(tokens, chapter, grid: true),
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
                                    ? tokens.actionAccentColor.withValues(alpha: 0.92)
                                    : tokens.curtainColor.withValues(alpha: .72),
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
                                      ? tokens.onActionAccentColor
                                      : tokens.playbackForeground,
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
                              style: TextStyle(
                                color: tokens.playbackForeground,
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
                              style: TextStyle(
                                color: tokens.playbackForeground.withValues(alpha: .84),
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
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
                            backgroundColor: tokens.playbackForeground.withValues(alpha: .24),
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
    return VelaTactilePress(
      key: isLoadingPhase ? activePhaseCardKey : null,
      enableHoverLift: false,
      child: card,
    );
  }

  Widget _buildChapterListRow(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = chapterLeadingLabel(chapter);
    final isLoadingPhase = activePhase != null;

    final row = GestureDetector(
      key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
      behavior: HitTestBehavior.opaque,
      onTap: isLoadingPhase
          ? () => widget.onCancelPlayPhase?.call()
          : () => tapChapter(chapter),
      onSecondaryTapUp: (tap) => openSourcePicker(chapter, anchor: tap.globalPosition),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        decoration: BoxDecoration(
          color: isLoadingPhase
              ? (tokens.isLight
                    ? tokens.accentSelectedBgColor
                    : tokens.accentColor.withValues(alpha: 0.16))
              : (selected
                    ? (tokens.isLight
                          ? tokens.accentHoverBgColor
                          : tokens.accentColor.withValues(alpha: 0.11))
                    : tokens.controlFillColor),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: isLoadingPhase
              ? Border.all(color: tokens.actionAccentColor, width: 1.3)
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
                            ? tokens.focusRingColor
                            : tokens.textMutedColor,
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
                                color: tokens.textPrimaryColor,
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
                            WorkTag(label: '当前', color: tokens.focusRingColor),
                          ],
                        ],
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
                      color: tokens.accentTextColor,
                    ),
                  ),
                if (chapter.durationLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Text(
                      chapter.durationLabel!,
                      style: TextStyle(
                        color: tokens.textMutedColor,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                  ),
                buildSourceButton(tokens, chapter, grid: false),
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
                  backgroundColor: tokens.controlFillColor,
                  valueColor: AlwaysStoppedAnimation<Color>(tokens.actionAccentColor),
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
    final hasPlayable = chapter != null && resolveSelection(chapter) != null;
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
                style: _smallOutlinedStyle(tokens).copyWith(
                  foregroundColor: WidgetStatePropertyAll(tokens.focusRingColor),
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
            Text(
              '当前集暂无播放来源，可添加来源后继续播放。',
              style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
            ),
          ],
          if (localNotice != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              localNotice!,
              key: const ValueKey<String>('work-detail-import-notice'),
              style: TextStyle(
                color: tokens.statusFg(kControlCenterWarning),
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
        foregroundColor: tokens.textSecondaryColor,
        side: BorderSide(color: tokens.hairlineBorderColor),
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );
}

// Registration follows the sliver child lifecycle. Only mounted children
// participate in visibility checks, including the small viewport cache.
class _GridCard extends StatefulWidget {
  const _GridCard({
    super.key,
    required this.owner,
    required this.chapterKey,
    required this.builder,
  });

  final WorkChaptersState owner;
  final String chapterKey;
  final Widget Function(_GridCardState) builder;

  @override
  State<_GridCard> createState() => _GridCardState();
}

class _GridCardState extends State<_GridCard> {
  bool hovered = false;
  bool loading = false;

  void setLoading(bool value) => setState(() => loading = value);

  @override
  void initState() {
    super.initState();
    widget.owner._cards[widget.chapterKey] = this;
    widget.owner._scheduleFrames();
  }

  @override
  void dispose() {
    final cards = widget.owner._cards;
    if (cards[widget.chapterKey] == this) cards.remove(widget.chapterKey);
    super.dispose();
  }

  void hover(bool value) => setState(() => hovered = value);
  void refresh() => setState(() {});

  @override
  Widget build(BuildContext context) => widget.builder(this);
}

/// Slow or inaccessible media should never keep an idle detail page ticking.
/// Image's frameBuilder disposes this placeholder as soon as a frame arrives.
class _StillPlaceholder extends StatefulWidget {
  const _StillPlaceholder();

  @override
  State<_StillPlaceholder> createState() => _StillPlaceholderState();
}

class _StillPlaceholderState extends State<_StillPlaceholder> {
  Timer? _deadline;

  @override
  void initState() {
    super.initState();
    _deadline = Timer(const Duration(seconds: 3), () {
      setState(() => _deadline = null);
    });
  }

  @override
  void dispose() {
    _deadline?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => VelaSkeletonShimmer(
    active: _deadline != null,
    child: const SizedBox.expand(),
  );
}
