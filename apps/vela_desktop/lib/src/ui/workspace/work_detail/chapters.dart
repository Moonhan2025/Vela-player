import 'dart:async';
import 'dart:convert' show jsonEncode;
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
  final _failedUrls = <String>{};
  (String, int)? _generation;
  bool _visible = false;
  bool _scheduled = false;
  Completer<File?>? _cancelRead;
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
  void dispose() {
    scrollController.removeListener(_scheduleFrames);
    _cancelRead?.complete(null);
    super.dispose();
  }

  void syncFrameViewport(bool visible) {
    final generation = (widget.model.workId, widget.model.generation);
    if (generation != _generation) {
      _generation = generation;
      _failedUrls.clear();
    }
    _visible = visible;
    _scheduleFrames();
  }

  void _scheduleFrames() {
    if (!_visible || _scheduled) return;
    if (_cancelRead != null) {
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

  // A reused chapter key alone does not identify a local edition.
  String _frameIdentity(WorkChapterViewData chapter) => jsonEncode([
    widget.model.workId, widget.model.generation, selectedSeasonKey,
    chapter.chapterKey, chapter.seasonNumber, chapter.kind.name,
    chapter.episodeNumber, chapter.seasonEpisodeNumber, chapter.absoluteEpisodeNumber,
    chapter.preferredSourceId, chapter.preferredRouteId, chapter.thumbnailFile?.path,
    for (final source in chapter.sources)
      if (source.isLocal && source.isPlayable)
        [source.sourceId, for (final route in source.effectiveRoutes)
          if (route.available) route.routeId],
  ]);

  bool _needsFrame(_GridCardState card) {
    final url = card.widget.chapter.stillUrl?.trim() ?? '';
    return (url.isEmpty || _failedUrls.contains(url)) && card.thumbnail == null;
  }

  Future<void> _loadVisibleFrames() async {
    if (_cards.isEmpty || _cancelRead != null || !_visible || widget.model.isLoading || !episodeGridView || (_flight?.isTransitioning ?? false)) return;
    final session = context.findAncestorStateOfType<StreamSessionState>();
    if (session != null && !session.framesReady) return;
    final resolve = widget.resolveLocalFrame ?? session?.resolveChapterFrame;
    if (resolve == null) return;
    final generation = _generation;
    _cancelRead = Completer<File?>();
    _viewportChanged = false;
    try {
      for (final key in _cards.keys.toList(growable: false)) {
        if (!mounted ||
            generation != _generation ||
            !_visible ||
            (session != null && !session.framesReady)) {
          break;
        }
        final card = _cards[key];
        if (card == null || card.thumbnail != null) continue;
        if (!_inViewport(key)) {
          card.attempted.clear();
          continue;
        }
        final chapter = card.widget.chapter;
        bool current() =>
            mounted && card.mounted && _cards[key] == card &&
            generation == _generation && !widget.model.isLoading &&
            !(_flight?.isTransitioning ?? false) &&
            (session == null || session.framesReady) &&
            _inViewport(key) && _needsFrame(card);
        if (!current()) continue;
        final sources = chapter.sources.where((s) =>
            s.isLocal && s.isPlayable && s.effectiveRoutes.any((r) => r.available));
        final preferred = chapter.preferredSourceId;
        for (final source in [
          ...sources.where((s) => s.sourceId == preferred),
          ...sources.where((s) => s.sourceId != preferred),
        ]) {
          if (!card.attempted.add(source.sourceId)) continue;
          File? file;
          card.setLoading(true);
          var pending = true;
          try {
            file = await Future.any<File?>([
              resolve(chapter, source, () => pending && current()),
              _cancelRead!.future,
            ]).timeout(const Duration(minutes: 1));
          } catch (_) {
            // Optional artwork may fail. Try another eligible file for this episode.
          } finally {
            pending = false;
            if (card.mounted) card.setLoading(false);
          }
          if (!current()) {
            card.attempted.remove(source.sourceId);
            break;
          }
          if (file != null && !card.failedFiles.contains(file.path)) {
            card.frame = file;
            break;
          }
        }
      }
    } finally {
      _cancelRead = null;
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
    final loading = chapters.isEmpty && widget.model.isLoading;
    if (chapters.isEmpty && !loading) {
      return SliverToBoxAdapter(child: buildEmptyChapters(tokens));
    }
    final expected = widget.model.subjectDetail?.eps ?? widget.expectedEpisodeCount ?? 0;
    final start = _page(chapters.length) * chapterPageSize;
    final grid = episodeGridView;
    final delegate = SliverChildBuilderDelegate(
      (context, index) {
        if (loading) return buildChapterPlaceholder(tokens, grid);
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
          key: ValueKey(_frameIdentity(chapter)),
          owner: this,
          chapter: chapter,
          builder: (state) => _buildChapterGridCard(
            tokens,
            chapter,
            state: state,
            selected: selected,
            activePhase: phase,
          ),
        );
      },
      childCount: loading
          ? (expected > 0 ? expected.clamp(1, chapterPageSize) : 8)
          : (chapters.length - start).clamp(0, chapterPageSize),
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
    final ownStill = chapter.stillUrl?.trim();
    final thumbnailFile = state.thumbnail;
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
      gaplessPlayback: false,
      frameBuilder: (context, child, frame, sync) => frame == null
          ? const _StillPlaceholder()
          : VelaImageFadeIn(wasSynchronouslyLoaded: sync, child: child),
      errorBuilder: (_, _, _) {
        if (file == thumbnailFile && state.failedFiles.add(file.path)) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!state.mounted) return;
            state.refresh();
            _scheduleFrames();
          });
          WidgetsBinding.instance.ensureVisualUpdate();
        }
        return placeholder;
      },
    );
    Widget stillPlaceholder() {
      if (localThumb != null) return localStill(localThumb);
      if (fallback || !_failedUrls.contains(stillUrl)) return placeholder;
      final file = model.posterFile ?? model.fallbackThumbnailFile;
      if (file != null) return localStill(file);
      final url = backdrop?.isNotEmpty == true ? backdrop : model.posterUrl?.trim();
      if (url == null || url.isEmpty || url == stillUrl) return placeholder;
      return StreamCoverImage(
        url: url,
        workKey: model.workId,
        cacheWidth: canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context)),
        borderRadius: BorderRadius.zero,
        placeholder: placeholder,
      );
    }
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
                    onDecoded: fallback ? null : (_) => _failedUrls.remove(stillUrl),
                    onFailure: fallback
                        ? null
                        : () {
                            if (!state.mounted) return;
                            if (!_failedUrls.add(stillUrl)) return;
                            state.refresh();
                            _scheduleFrames();
                          },
                    fit: BoxFit.cover,
                    borderRadius: BorderRadius.zero,
                    placeholder: stillPlaceholder(),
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

  Widget buildChapterNotice(VelaVisualTokens tokens, WorkChapterViewData? chapter) {
    final message = localNotice ?? (chapter != null && resolveSelection(chapter) == null
        ? '当前集暂无播放来源，可添加来源后继续播放。'
        : null);
    if (message == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        message,
        key: localNotice == null ? null : const ValueKey('work-detail-import-notice'),
        style: controlCenterSecondaryText.copyWith(
          color: localNotice == null ? tokens.textSecondaryColor : tokens.statusFg(kControlCenterWarning),
        ),
      ),
    );
  }
}

// Registration follows the sliver child lifecycle. Only mounted children
// participate in visibility checks, including the small viewport cache.
class _GridCard extends StatefulWidget {
  const _GridCard({
    super.key,
    required this.owner,
    required this.chapter,
    required this.builder,
  });

  final WorkChaptersState owner;
  final WorkChapterViewData chapter;
  String get chapterKey => chapter.chapterKey;
  final Widget Function(_GridCardState) builder;

  @override
  State<_GridCard> createState() => _GridCardState();
}

class _GridCardState extends State<_GridCard> {
  bool hovered = false;
  bool loading = false;
  final attempted = <String>{};
  final failedFiles = <String>{};
  File? frame;

  File? get thumbnail {
    final file = widget.chapter.thumbnailFile;
    if (file != null && !failedFiles.contains(file.path)) return file;
    return failedFiles.contains(frame?.path) ? null : frame;
  }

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
