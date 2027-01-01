import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart' show HttpBangumiSearchClient;
import '../stream_cover_image.dart';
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
    this.expectedEpisodeCount,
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
  final int? expectedEpisodeCount;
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

  // A thumb drag maps its initial track coordinate through the current
  // scroll extent. Keep the slivers stable until release, not the overlays.
  bool _dragging = false;
  late Widget _scrollBody;

  void _interruptFlight() {
    if (_flight?.hiddenTargetWorkKey == widget.model.workId) {
      _flight!.cancelActiveFlight();
    }
  }

  void _releaseDrag() {
    if (_dragging) setState(() => _dragging = false);
  }

  bool _onScroll(ScrollNotification event) {
    if (event.depth != 0 || event.metrics.axis != Axis.vertical) return false;
    if (event is ScrollStartNotification && event.dragDetails != null) {
      _dragging = true;
      _interruptFlight();
    } else if (event is ScrollEndNotification && _dragging) {
      _releaseDrag();
    }
    return false;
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
    if (oldWidget.model.workId != widget.model.workId ||
        oldWidget.model.generation != widget.model.generation) {
      _dragging = false;
    }
    _catalogPreheat.markModelUpdated(
      modelChanged: oldWidget.model != widget.model,
      hasPlayPhase: widget.playPhase != null,
    );
  }

  Widget _credits(WorkDetailViewModel model) {
    final workspace = context.findAncestorStateOfType<StreamPlaybackState>();
    final subject = model.subjectDetail?.subjectId ?? workspace?.activeSubject?.id;
    final store = workspace?.store;
    final client = store != null && model.networkScope == store.scope ? store.client : null;
    if (client == null || subject == null || subject <= 0) {
      return SliverToBoxAdapter(
        key: ValueKey('work-detail-tab-empty-${sectionTab.name}'),
        child: Text('暂无${sectionTab.label}资料', style: TextStyle(color: VelaAppearanceScope.of(context).textSecondaryColor)),
      );
    }
    return _SubjectCredits(
      key: ValueKey((subject, sectionTab, client, model.networkScope)),
      client: client, subject: subject, tab: sectionTab,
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
    if (!visible) _dragging = false;
    if (!_dragging) {
      _scrollBody = ImmersiveScrollbar(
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
                      buildMiddleControlBar(tokens, model),
                      if (localNotice != null || sectionTab == WorkDetailSectionTab.episodes)
                        buildChapterNotice(tokens, selectedChapter),
                      const SizedBox(height: 14),
                      if (model.failureMessage != null && !hasTemporaryDirectory(model)) ...[
                        buildFailureCard(tokens, model),
                        const SizedBox(height: 14),
                      ],
                      if (sectionTab == WorkDetailSectionTab.episodes) ...[
                        if (model.seasons.length > 1) ...[
                          buildSeasonSection(tokens, model, selectedSeason),
                          const SizedBox(height: 14),
                        ],
                        if (chapters.length > chapterPageSize) ...[
                          buildChapterRanges(tokens, chapters.length),
                          const SizedBox(height: 14),
                        ],
                      ] else if (sectionTab == WorkDetailSectionTab.relations)
                        relatedCards(tokens, model, widget.onOpenRelatedSubject),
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
              if (sectionTab == WorkDetailSectionTab.characters || sectionTab == WorkDetailSectionTab.staff)
                SliverPadding(
                  padding: EdgeInsets.only(left: widget.leftSafeInset + 28, right: 28),
                  sliver: _credits(model),
                ),
              const SliverToBoxAdapter(child: SizedBox(height: 48)),
            ],
          ),
        ),
      );
    }
    return Material(
      key: viewportKey,
      type: MaterialType.transparency,
      child: Stack(
        children: <Widget>[
          Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent && event.scrollDelta.dy != 0) _interruptFlight();
            },
            onPointerUp: (_) => _releaseDrag(),
            onPointerCancel: (_) => _releaseDrag(),
            child: NotificationListener<ScrollNotification>(
              onNotification: _onScroll,
              child: _scrollBody,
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

class _SubjectCredits extends StatefulWidget {
  const _SubjectCredits({super.key, required this.client, required this.subject, required this.tab});

  final HttpBangumiSearchClient client;
  final int subject;
  final WorkDetailSectionTab tab;

  @override
  State<_SubjectCredits> createState() => _SubjectCreditsState();
}

class _SubjectCreditsState extends State<_SubjectCredits> {
  final _abort = Completer<void>();
  late var _request = _load();

  Future<List<({String name, String role, String? imageUrl, String? actor})>?> _load() =>
      widget.client.fetchSubjectCredits(
        widget.subject,
        characters: widget.tab == WorkDetailSectionTab.characters,
        abortTrigger: _abort.future,
      );

  @override
  void dispose() {
    _abort.complete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final muted = TextStyle(color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.label);
    final title = widget.tab.label;
    return FutureBuilder(
      future: _request,
      builder: (context, snapshot) {
        final people = snapshot.data;
        if (snapshot.connectionState != ConnectionState.done) {
          return SliverToBoxAdapter(child: Text('正在加载$title…', style: muted));
        }
        if (people == null) {
          return SliverToBoxAdapter(
            child: Row(children: [
              Text('$title加载失败', style: muted),
              TextButton(onPressed: () => setState(() => _request = _load()), child: const Text('重试')),
            ]),
          );
        }
        if (people.isEmpty) return SliverToBoxAdapter(child: Text('暂无$title资料', style: muted));
        return SliverGrid.builder(
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 340, mainAxisExtent: 90, crossAxisSpacing: 12, mainAxisSpacing: 12,
          ),
          itemCount: people.length,
          itemBuilder: (context, index) {
            final person = people[index];
            final image = person.imageUrl;
            final fallback = Icon(Icons.person_outline_rounded, color: tokens.iconSecondaryColor);
            return Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: tokens.controlFillColor,
                borderRadius: VelaVisualTokensFlutterX.cardRadius,
              ),
              child: Row(children: [
                SizedBox(
                  width: 52, height: 70,
                  child: image == null ? fallback : StreamCoverImage(
                    url: image, cacheWidth: 128, placeholder: fallback, showRim: false,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(person.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: tokens.textPrimaryColor, fontWeight: FontWeight.w600)),
                      if (person.role.isNotEmpty)
                        Text(person.role, maxLines: person.actor == null ? 2 : 1, overflow: TextOverflow.ellipsis, style: muted),
                      if (person.actor != null)
                        Text('配音  ${person.actor}', maxLines: 1, overflow: TextOverflow.ellipsis, style: muted),
                    ],
                  ),
                ),
              ]),
            );
          },
        );
      },
    );
  }
}
