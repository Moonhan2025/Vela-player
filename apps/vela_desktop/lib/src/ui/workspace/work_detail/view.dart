import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../app/stream_session_binding.dart';
import '../../../app/stream_directory_discovery.dart';
import '../../../app/stream_play/probe_coordinator.dart';
import '../../../media/stream_episode_match.dart';
import '../../../media/stream_source_probe_pool.dart';
import '../stream_discovery_binding.dart';
import '../stream_rule_binding.dart';
import '../stream_workspace/playback.dart';
import '../stream_workspace/session.dart' show StreamPane;
import '../../appearance_tokens_ext.dart';

import '../workspace_transition.dart';
import 'chapters.dart';
import 'models.dart';
import 'selection.dart';

class WorkDetailView extends StatefulWidget {
  const WorkDetailView({
    super.key,
    required this.model,
    this.resolveLocalFrame,
    this.onBack,
    this.playPhase,
    this.onCancelPlayPhase,
    this.onPlayChapter,
    this.onSourceModeChanged,
    this.onFavoriteChanged,
    this.onOpenSeriesGuide,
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
  final _preheat = StreamCatalogPreheat();
  Object? _scheduledWork;

  void _syncCatalog(bool visible) {
    final model = widget.model;
    final workspace = context.findAncestorStateOfType<StreamPlaybackState>();
    final subject = workspace?.activeSubject;
    final chapter = model.allChapters.where((c) =>
        !c.chapterKey.startsWith('local:') && c.kind == WorkChapterKind.main).firstOrNull;
    if (!visible || workspace == null || workspace.pane != StreamPane.work ||
        workspace.seriesGuideOpen || subject == null || chapter == null ||
        workspace.workModel?.workId != model.workId || model.sourceMode == WorkSourceMode.localOnly) {
      _preheat.cancel();
      _scheduledWork = null;
      return;
    }
    final key = (model.workId, model.generation, subject.id, widget.enabledOnlineSourceCount);
    if (_scheduledWork == key) return;
    _scheduledWork = key;
    final detail = workspace.activeSubjectDetail;
    final pool = workspace.widget.sourceProbePool ?? const StreamSourceProbePool();
    _preheat.schedule(() async {
      final raw = await workspace.readRuleSnapshotString();
      if (!mounted || !workspace.mounted || _scheduledWork != key) return null;
      final rules = workspace.playableRulesFromSnapshot(StreamRuleBindingSnapshot.parseSnapshot(raw));
      final aliases = expandStreamSearchAliases(<String?>[
        subject.nameCn, subject.name, ...subject.aliases, ...?detail?.aliases,
        model.title, model.originalTitle,
      ].map(streamWorkTitle));
      return StreamEpisodeProbeInput(
        rules: rules,
        episode: LogicalEpisodeKey(model.workId, chapter.chapterKey),
        work: StreamEpisodeQuery(
          aliases: aliases,
          year: int.tryParse(chapter.year ?? ''),
          seasonNumber: chapter.seasonNumber ?? streamSubjectSeason(subject, detail),
          kind: model.isMovie ? StreamEpisodeKind.movie : StreamEpisodeKind.episode,
          episodeNumber: model.isMovie ? null : chapter.episodeNumber,
          episodeTitle: chapter.displayTitle,
        ),
        httpClient: pool.httpClient,
        transport: pool.transport,
        addressPolicy: pool.addressPolicy,
        resolveProxyForTesting: pool.resolveProxyForTesting,
        httpRequestTimeout: pool.requestTimeout,
      );
    }, workId: model.workId);
  }

  @override
  void dispose() {
    _preheat.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final visible = TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
    syncFrameViewport(visible);
    _syncCatalog(visible);
    final selectedSeason = this.selectedSeason;
    final selectedChapter = this.selectedChapter;
    final chapters = selectedSeason?.chapters ?? const <WorkChapterViewData>[];
    final activePhase = activePlayPhaseForWork;

    return Material(
      key: viewportKey,
      color: tokens.surfaceColor,
      child: Stack(
        children: <Widget>[
          CustomScrollView(
            key: const ValueKey<String>('work-detail-scroll'),
            controller: scrollController,
            slivers: [
              SliverToBoxAdapter(
                child: buildAtmosphericHeroSection(tokens, model),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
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
                      ] else
                        buildSecondaryTabPlaceholder(tokens, sectionTab),
                    ],
                  ),
                ),
              ),
              if (sectionTab == WorkDetailSectionTab.episodes)
                SliverPadding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  sliver: buildChaptersSection(
                    tokens,
                    chapters,
                    selectedChapter,
                    activePhase,
                  ),
                ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(28, 20, 28, 48),
                sliver: SliverToBoxAdapter(
                  child: buildFooterToolsStrip(tokens, model, selectedChapter),
                ),
              ),
            ],
          ),
          Positioned(
            left: 20,
            right: 20,
            bottom: 20,
            child: Center(child: _buildPhaseFade(tokens, activePhase)),
          ),
          if (model.challenge != null)
            Positioned.fill(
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
      color: Colors.transparent,
      child: Container(
        key: const ValueKey<String>('work-detail-floating-play-phase'),
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor.withValues(alpha: 0.96),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: tokens.accentColor.withValues(alpha: 0.55)),
          boxShadow: const <BoxShadow>[
            BoxShadow(
              color: Color(0x88000000),
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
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
                  valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
                ),
              ),
            ),
            const SizedBox(width: 10),
            phaseText(
              phase,
              prefix: epPrefix,
              style: const TextStyle(
                color: Colors.white,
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
                  foregroundColor: tokens.accentSoftColor,
                  minimumSize: const Size(0, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text(
                  '取消',
                  style: TextStyle(
                    fontSize: VelaTypographyTokens.caption,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
