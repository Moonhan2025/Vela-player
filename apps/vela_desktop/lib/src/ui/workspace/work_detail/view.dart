import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../immersive_scrollbar.dart';
import '../offline_metadata_notice.dart';
import '../../../app/playback_orchestrator/index.dart';
import '../../../app/stream_play/management_index.dart';
import '../../vela_shell_page.dart';
import '../stream_workspace/playback.dart';
import '../../appearance_tokens_ext.dart';
import '../../motion/vela_matched_poster_flight.dart';
import '../../motion/vela_smooth_wheel_scroll.dart';

import '../workspace_transition.dart';
import 'chapters.dart';
import 'detail_catalog_preheat.dart';
import 'models.dart';
import 'selection.dart';
import 'relations.dart';

class WorkDetailView extends StatefulWidget {
  const WorkDetailView({
    super.key,
    required this.model,
    this.leftSafeInset = 0,
    this.resolveLocalFrame,
    this.onBack,
    this.playPhase,
    this.onCancelPlayPhase,
    this.onPlayChapter,
    this.onSourceModeChanged,
    this.onFavoriteChanged,
    this.onOpenSeriesGuide,
    this.onOpenRelatedSubject,
    this.onShowRelations,
    this.onIntentChanged,
    this.onSourceSelected,
    this.onAddPlaySource,
    this.onCorrect,
    this.onCorrectionLockChanged,
    this.onUndoCorrection,
    this.onCancelLoading,
    this.onRetryLoading,
    this.onOpenChallengeWindow,
    this.onCancelChallenge,
    this.enabledOnlineSourceCount,
    this.onOpenSourceProbeSheet,
  });

  final WorkDetailViewModel model;
  final double leftSafeInset;
  final ValueChanged<BangumiSubjectCandidate>? onOpenRelatedSubject;
  final VoidCallback? onShowRelations;
  final Future<File?> Function(
    WorkChapterViewData,
    WorkPlaySourceViewData,
    bool Function(),
  )?
  resolveLocalFrame;
  final VoidCallback? onBack;
  final StreamPlayPhaseState? playPhase;
  final VoidCallback? onCancelPlayPhase;
  final ValueChanged<WorkPlayRequest>? onPlayChapter;
  final ValueChanged<WorkSourceMode>? onSourceModeChanged;
  final ValueChanged<bool>? onFavoriteChanged;
  final VoidCallback? onOpenSeriesGuide;
  final ValueChanged<WorkDetailIntent>? onIntentChanged;
  final ValueChanged<WorkSourceChoice>? onSourceSelected;
  final Future<WorkSourceImportOutcome> Function(WorkSourceImportRequest)?
  onAddPlaySource;
  final VoidCallback? onCorrect;
  final ValueChanged<bool>? onCorrectionLockChanged;
  final VoidCallback? onUndoCorrection;
  final VoidCallback? onCancelLoading;
  final VoidCallback? onRetryLoading;
  final VoidCallback? onOpenChallengeWindow;
  final VoidCallback? onCancelChallenge;
  final int? enabledOnlineSourceCount;
  final VoidCallback? onOpenSourceProbeSheet;

  @override
  State<WorkDetailView> createState() => WorkDetailViewState();
}

class WorkDetailViewState extends WorkChaptersState {
  VelaPosterFlightController? _flight;
  bool _escape(KeyEvent event) {
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape &&
        _flight?.hiddenTargetWorkKey == widget.model.workId) {
      _flight?.cancelActiveFlight();
    }
    return false; // The shell owns back navigation.
  }

  @override
  void backFromDetail() {
    _flight?.cancelActiveFlight();
    widget.onBack?.call();
  }

  final _catalogPreheat = DetailCatalogPreheat();
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_escape);
    _catalogPreheat.attach();
  }
  void Function(WorkDetailViewModel, bool)? _publishDetail;
  WorkDetailViewModel? _published;

  void _syncDetail(bool visible) {
    _publishDetail = OfflineMetadataScope.of(context)?.onDetail;
    final previous = _published;
    final next = visible ? widget.model : null;
    if (previous == next || _publishDetail == null) return;
    _published = next;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _published == next) {
        _publishDetail?.call(next ?? previous!, visible);
      }
    });
  }

  @override
  void didUpdateWidget(covariant WorkDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _catalogPreheat.markModelUpdated(
      modelChanged: oldWidget.model != widget.model,
      hasPlayPhase: widget.playPhase != null,
    );
  }

  @override
  Future<List<WorkPlayRouteViewData>> chapterRoads(String sourceId, String chapterKey) async {
    final workspace = context.findAncestorStateOfType<StreamPlaybackState>();
    final source = decodeStreamRuleSourceId(sourceId);
    final model = widget.model;
    final chapter = model.chapterByKey(chapterKey);
    if (source == null || chapter == null || workspace == null) return [];
    final raw = await workspace.readRuleSnapshotString();
    if (!mounted || !workspace.mounted || widget.model != model || workspace.activeSubject == null) return [];
    final rules = workspace.stableRules(workspace.cachedRuleSnapshot(raw));
    final rule = rules
        .where((r) => r.document.id == source.ruleId && r.document.version == source.version)
        .firstOrNull;
    if (rule == null) return [];
    var roads = <StreamRuleChapterRoad>[];
    final input = buildDetailEpisodeProbeInput(workspace, model, chapter, [rule], onRoads: (_, list) => roads = list);
    final cache = catalogFor(input)..syncRules(catalogRulesRevision(rules));
    final token = StreamRequestCancellation();
    final timer = Timer(input.budgetConfig.queryTimeout, token.cancel);
    try {
      final outcome = await discoverCatalog(StreamEpisodeProbe(input, null), rule, token, cache);
      final match = outcome.match;
      if (!mounted || widget.model != model || token.isCancelled) return [];
      if (match != null) roads = match.chapterRoads;
      final last = cache.winner(catalogWorkKey(input));
      final sameWork =
          match != null &&
          last != null &&
          last.ruleId == source.ruleId &&
          last.revision == catalogRuleRevision(rule) &&
          last.workUrl == match.selectedItem.url;
      final matches = match == null
          ? const <StreamRoadMatchResult>[]
          : matchStreamChapterRoads(
              work: input.work,
              confirmedSeasonNumber: input.work.seasonNumber,
              roads: [
                for (final (i, road) in roads.indexed)
                  StreamChapterRoad(
                    roadIndex: i,
                    roadNumber: road.number,
                    roadName: road.name,
                    chapterNames: [for (final ep in road.episodes) ep.name],
                  ),
              ],
            );
      return [
        for (final (i, road) in roads.indexed)
          if (road.episodes.isNotEmpty) WorkPlayRouteViewData(
            routeId: 'stream-index:$i',
            label: '线路 ${i + 1}',
            available: matches.any(
              (m) =>
                  m.roadIndex == i &&
                  m.tier == StreamMatchTier.exactAllowed &&
                  m.uniqueAllowedChapterIndex != null,
            ),
            detailLabel: '${road.episodes.length} 集${sameWork && last.roadIndex == i ? " · 上次成功" : ""}',
          ),
      ];
    } finally {
      timer.cancel();
      token.cancel();
    }
  }

  VelaPlayerController? _shellController() =>
      mounted ? context.findAncestorWidgetOfExactType<VelaShellPage>()?.controller : null;

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_escape);
    if (_flight?.hiddenTargetWorkKey == widget.model.workId) _flight?.cancelActiveFlight();
    releaseCoverSource();
    if (_published case final previous?) {
      final publish = _publishDetail;
      scheduleMicrotask(() => publish?.call(previous, false));
    }
    _catalogPreheat.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final visible = TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    _flight = VelaPosterFlightScope.readOf(context);
    _syncDetail(visible);
    syncFrameViewport(visible);
    _catalogPreheat.sync(
      visible: visible,
      isMounted: () => mounted,
      model: model,
      workspace: context.findAncestorStateOfType<StreamPlaybackState>(),
      enabledOnlineSourceCount: widget.enabledOnlineSourceCount,
      resolveShellController: _shellController,
      flight: _flight,
    );
    final selectedSeason = this.selectedSeason, selectedChapter = this.selectedChapter;
    final chapters = selectedSeason?.chapters ?? const <WorkChapterViewData>[];
    final activePhase = activePlayPhaseForWork;
    return Material(
      key: viewportKey,
      type: MaterialType.transparency,
      child: Stack(
        children: <Widget>[
          ImmersiveScrollbar(
            controller: scrollController,
            child: VelaSmoothWheelScroll(
              controller: scrollController,
              child: CustomScrollView(
                key: const ValueKey<String>('work-detail-scroll'),
                controller: scrollController,
                slivers: [
                  SliverToBoxAdapter(
                    child: buildAtmosphericHeroSection(tokens, model),
                  ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.leftSafeInset + 28, 8, 28, 0),
                    sliver: SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          OfflineMetadataNotice(
                            workId: model.workId,
                            unmatched: model.title.trim().isEmpty,
                            onSearch: widget.onOpenSourceProbeSheet,
                          ),
                          if (model.isLoading) ...[
                            buildLoadingCard(tokens, model),
                            const SizedBox(height: 14),
                          ],
                          if (model.failureMessage != null) ...[
                            buildFailureCard(tokens, model),
                            const SizedBox(height: 14),
                          ],
                          buildMiddleControlBar(tokens, model),
                          const SizedBox(height: 14),
                          if (sectionTab == WorkDetailSectionTab.episodes) ...[
                            if (model.seasons.isNotEmpty) ...[
                              buildSeasonSection(tokens, model, selectedSeason),
                              const SizedBox(height: 14),
                            ],
                            if (chapters.length > chapterPageSize) ...[
                              buildChapterRanges(tokens, chapters.length),
                              const SizedBox(height: 14),
                            ],
                          ] else if (sectionTab == WorkDetailSectionTab.relations)
                            relatedCards(tokens, model, widget.onOpenRelatedSubject)
                          else
                            buildSecondaryTabPlaceholder(tokens, sectionTab),
                        ],
                      ),
                    ),
                  ),
                  if (sectionTab == WorkDetailSectionTab.episodes)
                    SliverPadding(
                      padding: EdgeInsets.only(left: widget.leftSafeInset + 28, right: 28),
                      sliver: buildChaptersSection(
                        tokens,
                        chapters,
                        selectedChapter,
                        activePhase,
                      ),
                    ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(widget.leftSafeInset + 28, 20, 28, 48),
                    sliver: SliverToBoxAdapter(
                      child: buildFooterToolsStrip(tokens, model, selectedChapter),
                    ),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            left: widget.leftSafeInset + 20,
            right: 20,
            bottom: 20,
            child: Center(child: _buildPhaseFade(tokens, activePhase)),
          ),
          if (model.challenge != null)
            Positioned.fill(left: widget.leftSafeInset,
              child: buildChallengeOverlay(tokens, model.challenge!),
            ),
        ],
      ),
    );
  }

  Widget? _lastCapsule;

  Widget _buildPhaseFade(VelaVisualTokens tokens, StreamPlayPhaseState? phase) {
    final disabled = workspaceMotionDisabled(context);
    final visible = phase != null;
    if (visible) {
      _lastCapsule = _buildFloatingPlayPhaseCapsule(tokens, phase);
    } else if (disabled) {
      _lastCapsule = null;
    }
    return TweenAnimationBuilder<double>(
      key: ValueKey((widget.model.workId, disabled)),
      duration: disabled ? Duration.zero : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      tween: Tween(begin: disabled && visible ? 1 : 0, end: visible ? 1 : 0),
      onEnd: () {
        if (!visible) _lastCapsule = null;
      },
      builder: (context, alpha, child) {
        if (!visible && alpha == 0) return const SizedBox.shrink();
        return ExcludeFocus(
          excluding: !visible,
          child: IgnorePointer(
            ignoring: !visible,
            child: Opacity(
              key: const ValueKey('work-detail-phase-opacity'),
              opacity: alpha,
              child: child,
            ),
          ),
        );
      },
      child: _lastCapsule,
    );
  }

  Widget _buildFloatingPlayPhaseCapsule(
    VelaVisualTokens tokens,
    StreamPlayPhaseState phase,
  ) {
    final epPrefix = phase.episodeNumber != null
        ? '第 ${phase.episodeNumber} 集 · '
        : '';
    return Material(
      type: MaterialType.transparency,
      child: Container(
        key: const ValueKey<String>('work-detail-floating-play-phase'),
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: tokens.isLight ? tokens.accentSubtleBorderColor : tokens.accentColor.withValues(alpha: 0.55)),
          boxShadow: tokens.elevatedDropShadows,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 14,
              height: 14,
              child: ExcludeSemantics(
                child: CircularProgressIndicator(
                  value: .75,
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(tokens.actionAccentColor),
                ),
              ),
            ),
            const SizedBox(width: 10),
            phaseText(
              phase,
              prefix: epPrefix,
              style: TextStyle(
                color: tokens.textPrimaryColor,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (widget.onCancelPlayPhase != null) ...<Widget>[
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey<String>(
                  'work-detail-floating-cancel-phase',
                ),
                onPressed: widget.onCancelPlayPhase,
                style: TextButton.styleFrom(
                  foregroundColor: tokens.focusRingColor,
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('取消'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
