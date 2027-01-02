// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart';
import '../appearance_tokens_ext.dart';
import '../episode_groups.dart';
import '../motion/vela_matched_poster_flight.dart';
import '../motion/vela_spring_motion.dart';
import '../control_center/control_center_widgets.dart';
import '../vela_micro_widgets.dart';
import '../vela_poster_card.dart' show watchProgressLabel;
import 'workspace_models.dart';
import 'stream_cover_image.dart';
import 'work_detail_view.dart';

/// Right-side series drawer (`top: 48`, width `clamp(360, 30vw, 420)`).
///
/// Security & interaction invariants:
/// - Independent [FocusScope] and opaque translucent scrim covering the stage
///   below the 48px top bar.
/// - While open AND throughout the closing animation, the scrim absorbs all
///   pointer events and NEVER lets taps leak through to underlying posters/cards.
/// - Clearly separates "剧集匹配" (Bangumi binding + manual rebind/merge/revert)
///   and "弹幕聚合" (matched sources summary, zero engineering jargon).
/// - Per-series preferences strictly preserve `null` (follow global) vs `0`
///   (explicit zero offset).
class WorkspaceSeriesDrawer extends StatefulWidget {
  // The shell mounts this drawer as a sibling of HomeLandingSlot. Associate
  // its detail action with the projected model, scoped to that model's life.
  static final detailActions = Expando<VoidCallback>();
  const WorkspaceSeriesDrawer({
    super.key,
    required this.isOpen,
    required this.model,
    required this.onClose,
    required this.onPrimaryPlay,
    required this.onPlayEpisode,
    this.onPlayVersion,
    this.onPlayFromFirst,
    this.onSelectSource,
    this.onPreferenceChanged,
    this.onRebindBangumi,
    this.onMergeSeries,
    this.onRevertMerge,
    this.onRefreshDanmaku,
    this.topOffset = 48.0,
    this.closeOnEscape = true,
  });

  final bool isOpen;
  final WorkspaceDrawerModel? model;
  final VoidCallback onClose;
  final ValueChanged<WorkspaceDrawerModel> onPrimaryPlay;
  final ValueChanged<WorkspaceDrawerEpisodeModel> onPlayEpisode;
  final void Function(WorkspaceDrawerEpisodeModel, SourceItemKey)? onPlayVersion;
  final ValueChanged<WorkspaceDrawerModel>? onPlayFromFirst;
  final ValueChanged<SourceItemKey>? onSelectSource;
  final ValueChanged<SeriesPreference>? onPreferenceChanged;
  final ValueChanged<WorkspaceDrawerModel>? onRebindBangumi;
  final ValueChanged<WorkspaceDrawerModel>? onMergeSeries;
  final ValueChanged<WorkspaceDrawerModel>? onRevertMerge;
  final ValueChanged<WorkspaceDrawerModel>? onRefreshDanmaku;
  final double topOffset;
  final bool closeOnEscape;

  @override
  State<WorkspaceSeriesDrawer> createState() => WorkspaceSeriesDrawerState();
}

class WorkspaceSeriesDrawerState extends State<WorkspaceSeriesDrawer>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(vsync: this);
  final _focusScopeNode = FocusScopeNode(debugLabel: 'workspace-series-drawer-focus');
  VelaPosterFlightController? _flight;
  WorkspaceDrawerModel? _retainedModel;
  bool _initialized = false;
  FocusNode? _opener;
  void _syncFocus(bool open) {
    final previous = _opener;
    if (!open) _opener = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.closeOnEscape || ModalRoute.isCurrentOf(context) == false) return;
      if (open != (widget.isOpen && widget.model != null)) return;
      if (open && !_focusScopeNode.hasFocus && _focusScopeNode.canRequestFocus) {
        _opener ??= FocusManager.instance.primaryFocus;
        _focusScopeNode.requestFocus();
      } else if (!open && previous?.context?.mounted == true && previous!.canRequestFocus) {
        previous.requestFocus();
      }
    });
  }

  bool get isAnimating => _controller.isAnimating;
  bool get isVisibleOrClosing => widget.isOpen || isAnimating || _controller.value > 0;
  bool get _disabled => VelaMotionPolicy.of(context).reduced || !TickerMode.valuesOf(context).enabled;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _flight = VelaPosterFlightScope.readOf(context);
    if (!_initialized && widget.isOpen && widget.model != null) _syncFocus(true);
    if (!_initialized || _disabled) {
      _initialized = true;
      _retainedModel = widget.model;
      _controller.value = widget.isOpen && widget.model != null ? 1 : 0;
    }
  }

  @override
  void didUpdateWidget(covariant WorkspaceSeriesDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = widget.model;
    if (oldWidget.isOpen && (!widget.isOpen || (oldWidget.model != null &&
        oldWidget.model!.seriesCanonicalId != next?.seriesCanonicalId))) {
      _flight?.cancelActiveFlight();
    }
    if (next != null) _retainedModel = next;
    final open = widget.isOpen && next != null;
    final changed = open != (oldWidget.isOpen && oldWidget.model != null);
    if (changed || open && !oldWidget.closeOnEscape && widget.closeOnEscape) _syncFocus(open);
    if (!changed) return;
    // Reversing the spring cancels its previous completion callback.
    animateWithVelaSpring(
      _controller,
      target: open ? 1 : 0,
      spec: VelaMotionTokens.smooth,
      motionDisabled: _disabled,
    ).then<void>((_) {
      if (mounted && !widget.isOpen) setState(() => _retainedModel = widget.model);
    });
  }

  void _close() {
    _flight?.cancelActiveFlight();
    widget.onClose();
  }

  @override
  void dispose() {
    _flight?.cancelActiveFlight();
    _controller.dispose();
    _focusScopeNode.dispose();
    super.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (widget.closeOnEscape && widget.isOpen &&
        event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      _close();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _handleScrimTap() { if (widget.isOpen) _close(); }

  SeriesPreference _copyPreference(SeriesPreference current, {
    String? Function()? audioLanguage, String? Function()? subtitleLanguage,
    bool? Function()? danmakuEnabled, int? Function()? danmakuOffsetMs, String? Function()? slotRef,
  }) => SeriesPreference(
    audioLanguage: audioLanguage != null ? audioLanguage() : current.audioLanguage,
    subtitleLanguage: subtitleLanguage != null ? subtitleLanguage() : current.subtitleLanguage,
    subtitleDelayMs: current.subtitleDelayMs,
    subtitleScale: current.subtitleScale,
    danmakuEnabled: danmakuEnabled != null ? danmakuEnabled() : current.danmakuEnabled,
    danmakuOffsetMs: danmakuOffsetMs != null ? danmakuOffsetMs() : current.danmakuOffsetMs,
    danmakuFilter: current.danmakuFilter,
    slotRef: slotRef != null ? slotRef() : current.slotRef,
  );

  @override
  Widget build(BuildContext context) {
    final model = widget.model ?? _retainedModel;
    if (!isVisibleOrClosing || model == null) {
      return Positioned(top: widget.topOffset, right: 0, width: 0, height: 0,
        child: const SizedBox.shrink());
    }

    final tokens = VelaAppearanceScope.of(context);

    return Positioned(
      top: widget.topOffset, left: 0, right: 0, bottom: 0,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final drawerWidth = (constraints.maxWidth * 0.30).clamp(360.0, 420.0);
          return Stack(
            children: <Widget>[
              // Opaque pointer-blocking scrim both while open AND while closing.
              Positioned.fill(
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  child: GestureDetector(
                    key: const ValueKey<String>('workspace-series-drawer-scrim'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _handleScrimTap,
                    onSecondaryTapUp: (_) {},
                    child: FadeTransition(
                      opacity: _controller,
                      child: ColoredBox(
                        color: tokens.scrimColor.withValues(alpha: tokens.isLight ? .16 : .34),
                      ),
                    ),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: SlideTransition(
                  position: _controller.drive(
                    Tween<Offset>(begin: const Offset(1.0, 0.0), end: Offset.zero),
                  ),
                  child: FocusScope(
                    node: _focusScopeNode,
                    canRequestFocus: widget.isOpen && widget.closeOnEscape,
                    descendantsAreFocusable: widget.isOpen && widget.closeOnEscape,
                    onKeyEvent: _handleKey,
                    child: _scopeSemantics(AbsorbPointer(
                      absorbing: !widget.isOpen,
                      child: SizedBox(
                        key: const ValueKey<String>('workspace-series-drawer-panel'),
                        width: drawerWidth,
                        height: double.infinity,
                        child: Material(
                          color: tokens.surfaceColor,
                          shape: Border(left: BorderSide(color: tokens.hairlineBorderColor)),
                          child: EpisodeGroups(
                            key: ValueKey(model.seriesCanonicalId),
                            current: model.episodes.any((ep) => ep.isCurrent)
                                ? model.episodes.indexWhere((ep) => ep.isCurrent)
                                : model.episodes.indexWhere((ep) =>
                                    ep.episodeKey == model.primaryAction.episode?.episodeKey),
                            labels: [for (final ep in model.episodes)
                              EpisodeGroups.label(ep.originalFileName ?? ep.title,
                                season: ep.seasonNumber,
                                special: ep.episodeKey.startsWith('sp_') || ep.episodeKey.startsWith('sp-'))],
                            builder: (indices) => _scrollBody(tokens, model, drawerWidth, indices),
                          ),
                        ),
                      ),
                    )),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  // Expose the scope itself only until a child takes keyboard focus.
  Widget _scopeSemantics(Widget panel) => ListenableBuilder(
    listenable: _focusScopeNode,
    child: panel,
    builder: (context, child) {
      final owns = widget.isOpen && widget.model != null && widget.closeOnEscape &&
          _focusScopeNode.hasPrimaryFocus;
      return Semantics(
        container: true, explicitChildNodes: true,
        focused: owns ? true : null, label: owns ? '剧集抽屉' : null,
        child: child,
      );
    },
  );

  // A wrap moves against the Tab direction. Reveal either clipped edge, leaving visible nodes still.
  final _traversal = ReadingOrderTraversalPolicy(
    requestFocusCallback: (node, {alignmentPolicy, alignment, duration, curve}) {
      node.requestFocus();
      Scrollable.ensureVisible(node.context!, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
      Scrollable.ensureVisible(node.context!, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
    },
  );

  Widget _scrollBody(VelaVisualTokens tokens, WorkspaceDrawerModel model, double drawerWidth, List<int> indices) {
    // Small groups fit the cache. Keep synchronous reveal of the header and preferences.
    final compact = indices.length <= 8;
    final body = CustomScrollView(
      primary: false, shrinkWrap: compact,
      physics: compact ? const NeverScrollableScrollPhysics() : null,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
          sliver: SliverToBoxAdapter(child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(context, tokens, model, drawerWidth),
              const SizedBox(height: 16),
              _episodesHeading(tokens, model, indices),
            ],
          )),
        ),
        _episodes(tokens, model, indices),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          sliver: SliverToBoxAdapter(child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildMatchAndDanmakuSection(tokens, model),
              const SizedBox(height: 16),
              _buildPreferencesSection(tokens, model),
            ],
          )),
        ),
      ],
    );
    return FocusTraversalGroup(policy: _traversal, child: compact ? SingleChildScrollView(child: body) : body);
  }

  void _openDetail(WorkspaceDrawerModel series) {
    final open = WorkspaceSeriesDrawer.detailActions[series];
    if (open != null) {
      _close();
      open();
      return;
    }
    final play = widget.onPlayEpisode;
    final tokens = VelaAppearanceScope.of(context);
    final detail = WorkDetailViewModel(
      workId: series.seriesCanonicalId,
      title: series.title,
      subtitle: series.subtitle,
      posterFile: series.posterFile,
      fallbackThumbnailFile: series.fallbackThumbnailFile,
      gradientPlaceholder: series.gradientPlaceholder,
      selectedChapterKey: series.episodes.where((e) => e.isCurrent).firstOrNull?.episodeKey,
      seasons: [
        WorkSeasonViewData(
          seasonKey: series.seriesCanonicalId,
          label: '全部剧集',
          chapters: [
            for (final episode in series.episodes)
              WorkChapterViewData(
                chapterKey: episode.episodeKey,
                episodeNumber: episode.episodeNumber,
                title: episode.title,
                progress: episode.progress,
                durationLabel: episode.durationLabel,
                completed: episode.completed,
                isCurrent: episode.isCurrent,
                sources: !episode.hasPlayableSource ? const [] : const [
                  WorkPlaySourceViewData(sourceId: 'library', displayName: '番剧库', isLocal: true),
                ],
              ),
          ],
        ),
      ],
    );
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (route) => VelaAppearanceScope(
        tokens: tokens,
        child: Scaffold(
          backgroundColor: tokens.surfaceColor,
          body: WorkDetailView(
            model: detail,
            onBack: () => Navigator.pop(route),
            onPlayChapter: (request) {
              Navigator.pop(route);
              play(series.episodes.firstWhere((e) => e.episodeKey == request.chapterKey));
            },
          ),
        ),
      ),
    ));
  }

  Widget _buildHeader(BuildContext context, VelaVisualTokens tokens,
      WorkspaceDrawerModel model, double drawerWidth) {
    // Measure the landing rect at rest while the image moves with the drawer.
    const closeLabel = '关闭抽屉 (Esc)';
    final slide = Offset(drawerWidth * (1 - _controller.value), 0);
    final canPlay = model.primaryAction.kind != SeriesPlaybackActionKind.unavailable &&
        (model.primaryAction.state != SeriesPlaybackState.completed || model.episodes.firstOrNull?.hasPlayableSource == true);
    final selectedKey =
        model.selectedSourceKey ??
        (model.availableSources.isNotEmpty
            ? model.availableSources.first.sourceKey
            : null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Transform.translate(
              offset: -slide,
              child: VelaPosterFlightTarget(
                workKey: model.seriesCanonicalId,
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
                child: Transform.translate(
                  offset: slide,
                  child: ClipRRect(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    child: SizedBox(width: 82, height: 114, child: _buildPoster(model, tokens)),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          model.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: tokens.textPrimaryColor,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      VelaFocusableButton(
                        key: const ValueKey<String>('workspace-drawer-close'),
                        label: closeLabel, selected: false, onActivate: _close,
                        child: ExcludeSemantics(child: VelaInteractiveIconButton(
                          icon: Icons.close_rounded, iconSize: 18, color: tokens.textSecondaryColor,
                          tooltip: closeLabel, onTap: _close,
                        )),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    model.subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: tokens.textSecondaryColor,
                      fontSize: VelaTypographyTokens.label,
                    ),
                  ),
                  // The shelf can ellipsize this line. Keep it readable before playback.
                  if (model.primaryAction.label case final summary?
                      when canPlay && !model.primaryAction.hasUnwatchedGap &&
                          summary.isNotEmpty && summary != model.subtitle &&
                          summary != model.primaryActionLabel)
                    Text(
                      summary,
                      style: TextStyle(
                        color: tokens.textSecondaryColor,
                        fontSize: VelaTypographyTokens.label,
                      ),
                    ),
                  const SizedBox(height: 10),
                  FilledButton.icon(
                    onPressed: () => _openDetail(model),
                    icon: const Icon(Icons.info_outline_rounded, size: 16),
                    label: const Text('查看详情'),
                  ),
                  if (model.availableSources.isNotEmpty)
                    ControlCenterDropdown<SourceItemKey>(
                      value: selectedKey,
                      items: <ControlCenterOption<SourceItemKey>>[
                        for (final src in model.availableSources)
                          ControlCenterOption(
                            src.sourceKey,
                            '${src.endpointName} · ${src.summaryLabel} · ${src.availability.displayLabel}',
                            enabled:
                                src.availability !=
                                    SourceItemAvailability.disabled &&
                                src.availability !=
                                    SourceItemAvailability.missing,
                          ),
                      ],
                      onChanged: widget.onSelectSource,
                      label: '播放片源',
                    ),
                ],
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const ValueKey<String>('workspace-drawer-primary-play'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.actionAccentColor,
            foregroundColor: tokens.onActionAccentColor,
            disabledBackgroundColor: tokens.controlFillColor,
            disabledForegroundColor: tokens.textDisabledColor,
            minimumSize: const Size.fromHeight(40),
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
            textStyle: const TextStyle(
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w700,
            ),
          ),
          onPressed: canPlay ? () => widget.onPrimaryPlay(model) : null,
          icon: const Icon(Icons.play_arrow_rounded, size: 18),
          label: Text(model.primaryActionLabel),
        ),
      ],
    );
  }

  Widget _buildPoster(WorkspaceDrawerModel model, VelaVisualTokens tokens) {
    final file = model.posterFile ?? model.fallbackThumbnailFile;
    final spec = model.gradientPlaceholder;
    if (file != null) {
      return Image(
        image: canonicalPosterFileProvider(
          FileImage(file), canonicalPosterCacheWidth(MediaQuery.devicePixelRatioOf(context))),
        fit: BoxFit.cover,
        errorBuilder: (_, _, _) => _posterFallback(spec, tokens),
      );
    }
    return _posterFallback(spec, tokens);
  }

  Widget _posterFallback(CoverGradientSpec? spec, VelaVisualTokens tokens) => DecoratedBox(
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
      child: Icon(Icons.movie_outlined, color: tokens.textDisabledColor, size: 22),
    ),
  );

  Widget _buildMatchAndDanmakuSection(
    VelaVisualTokens tokens,
    WorkspaceDrawerModel model,
  ) {
    final matchColor = switch (model.matchStatus) {
      WorkspaceMatchStatus.matched => Color(VelaAccentPalette.emeraldMint.primaryArgb),
      WorkspaceMatchStatus.manual => tokens.accentColor,
      WorkspaceMatchStatus.unmatched => Color(VelaAccentPalette.amberGold.primaryArgb),
    };

    return ControlCenterCard(
      color: tokens.insetSurfaceColor,
      borderColor: tokens.hairlineBorderColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.auto_fix_high_outlined,
                size: 16,
                color: tokens.textSecondaryColor,
              ),
              const SizedBox(width: 8),
              Text(
                '剧集匹配',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: tokens.statusFg(matchColor),
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                model.bangumiLabel,
                style: TextStyle(
                  color: tokens.textSecondaryColor,
                  fontSize: VelaTypographyTokens.caption,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              if (widget.onRebindBangumi != null)
                _DrawerSecondaryChipButton(
                  key: const ValueKey<String>('workspace-drawer-rebind'),
                  label: '修正匹配',
                  onTap: () => widget.onRebindBangumi!(model),
                ),
              if (widget.onMergeSeries != null)
                _DrawerSecondaryChipButton(
                  key: const ValueKey<String>('workspace-drawer-merge'),
                  label: '合并到其他番剧',
                  onTap: () => widget.onMergeSeries!(model),
                ),
              if (model.canRevertMerge && widget.onRevertMerge != null)
                _DrawerSecondaryChipButton(
                  key: const ValueKey<String>('workspace-drawer-revert-merge'),
                  label: '撤销合并',
                  onTap: () => widget.onRevertMerge!(model),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Divider(height: 1, color: tokens.hairlineBorderColor),
          ),
          Row(
            children: <Widget>[
              Icon(
                Icons.subtitles_outlined,
                size: 16,
                color: tokens.textSecondaryColor,
              ),
              const SizedBox(width: 8),
              Text(
                '弹幕聚合',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (widget.onRefreshDanmaku != null)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: tokens.statusFg(tokens.accentColor),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => widget.onRefreshDanmaku!(model),
                  child: const Text(
                    '重新匹配',
                    style: TextStyle(fontSize: VelaTypographyTokens.caption),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            model.danmakuSummary,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.caption,
              height: 1.4,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPreferencesSection(VelaVisualTokens tokens, WorkspaceDrawerModel model) {
    final pref = model.preference;
    final onPrefChanged = widget.onPreferenceChanged;

    final slotItems = <ControlCenterOption<String?>>[
      const ControlCenterOption<String?>(null, '跟随全局'),
      for (final slot in model.availableQualitySlots)
        ControlCenterOption<String?>(slot.slotRef, slot.label),
    ];

    final audioItems = <ControlCenterOption<String?>>[
      const ControlCenterOption<String?>(null, '跟随全局'),
      for (final lang in model.availableAudioLanguages)
        ControlCenterOption<String?>(lang, lang),
    ];

    final subtitleItems = <ControlCenterOption<String?>>[
      const ControlCenterOption<String?>(null, '跟随全局'),
      for (final lang in model.availableSubtitleLanguages)
        ControlCenterOption<String?>(lang, lang),
    ];

    final offsetLabel = switch (pref.danmakuOffsetMs) {
      null => '跟随全局',
      0 => '0.0s（已设零偏移）',
      final ms =>
        '${ms > 0 ? '+' : ''}${(ms / 1000.0).toStringAsFixed(1)}s',
    };

    return ControlCenterCard(
      color: tokens.insetSurfaceColor,
      borderColor: tokens.hairlineBorderColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '单番偏好',
            style: TextStyle(
              color: tokens.textPrimaryColor,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '仅作用于本作品，不会改动全局默认设置。',
            style: controlCenterSecondaryText.copyWith(color: tokens.textSecondaryColor),
          ),
          const SizedBox(height: 12),
          _PreferenceDropdownRow<String?>(
            label: '画质增强槽位',
            value: pref.slotRef,
            items: slotItems,
            onChanged: onPrefChanged == null
                ? null
                : (v) => onPrefChanged(_copyPreference(pref, slotRef: () => v)),
          ),
          const SizedBox(height: 10),
          _PreferenceDropdownRow<String?>(
            label: '首选音轨',
            value: pref.audioLanguage,
            items: audioItems,
            onChanged: onPrefChanged == null
                ? null
                : (v) => onPrefChanged(
                    _copyPreference(pref, audioLanguage: () => v),
                  ),
          ),
          const SizedBox(height: 10),
          _PreferenceDropdownRow<String?>(
            label: '首选字幕',
            value: pref.subtitleLanguage,
            items: subtitleItems,
            onChanged: onPrefChanged == null
                ? null
                : (v) => onPrefChanged(
                    _copyPreference(pref, subtitleLanguage: () => v),
                  ),
          ),
          const SizedBox(height: 10),
          _PreferenceDropdownRow<bool?>(
            label: '单番弹幕开关',
            value: pref.danmakuEnabled,
            items: const <ControlCenterOption<bool?>>[
              ControlCenterOption<bool?>(null, '跟随全局'),
              ControlCenterOption<bool?>(true, '开启'),
              ControlCenterOption<bool?>(false, '关闭'),
            ],
            onChanged: onPrefChanged == null
                ? null
                : (v) => onPrefChanged(
                    _copyPreference(pref, danmakuEnabled: () => v),
                  ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '弹幕时间偏移',
                  style: TextStyle(
                    color: tokens.textSecondaryColor,
                    fontSize: VelaTypographyTokens.body,
                  ),
                ),
              ),
              Text(
                offsetLabel,
                key: const ValueKey<String>('workspace-drawer-danmaku-offset-text'),
                style: TextStyle(
                  color: pref.danmakuOffsetMs == null
                      ? tokens.textSecondaryColor
                      : tokens.statusFg(tokens.accentColor),
                  fontSize: VelaTypographyTokens.caption,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              _DrawerSecondaryChipButton(
                key: const ValueKey<String>('workspace-drawer-offset-minus'),
                label: '-0.5s',
                onTap: onPrefChanged == null
                    ? null
                    : () => onPrefChanged(
                        _copyPreference(
                          pref,
                          danmakuOffsetMs: () => (pref.danmakuOffsetMs ?? 0) - 500,
                        ),
                      ),
              ),
              _DrawerSecondaryChipButton(
                key: const ValueKey<String>('workspace-drawer-offset-plus'),
                label: '+0.5s',
                onTap: onPrefChanged == null
                    ? null
                    : () => onPrefChanged(
                        _copyPreference(
                          pref,
                          danmakuOffsetMs: () => (pref.danmakuOffsetMs ?? 0) + 500,
                        ),
                      ),
              ),
              _DrawerSecondaryChipButton(
                key: const ValueKey<String>('workspace-drawer-offset-zero'),
                label: '设 0s',
                selected: pref.danmakuOffsetMs == 0,
                onTap: onPrefChanged == null
                    ? null
                    : () => onPrefChanged(
                        _copyPreference(pref, danmakuOffsetMs: () => 0),
                      ),
              ),
              _DrawerSecondaryChipButton(
                key: const ValueKey<String>('workspace-drawer-offset-global'),
                label: '跟随全局',
                selected: pref.danmakuOffsetMs == null,
                onTap: onPrefChanged == null
                    ? null
                    : () => onPrefChanged(
                        _copyPreference(pref, danmakuOffsetMs: () => null),
                      ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _episodesHeading(VelaVisualTokens tokens, WorkspaceDrawerModel model, List<int> indices) =>
      Row(children: [
        Text('剧集 ${indices.length}', style: TextStyle(
          color: tokens.textPrimaryColor, fontSize: VelaTypographyTokens.title, fontWeight: FontWeight.w700)),
        const Spacer(),
        if (widget.onPlayFromFirst != null && model.episodes.isNotEmpty)
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: tokens.textSecondaryColor,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            ),
            onPressed: model.episodes.first.hasPlayableSource ? () => widget.onPlayFromFirst!(model) : null,
            child: Text(
              switch (model.episodes.first.episodeNumber) {
                final int n when n > 0 => '从第 $n 集播放 ›',
                _ => '从首项播放 ›',
              },
              style: const TextStyle(fontSize: VelaTypographyTokens.label),
            ),
          ),
      ]);

  Widget _episodes(VelaVisualTokens tokens, WorkspaceDrawerModel model, List<int> indices) =>
      SliverList.builder(
        itemCount: indices.length,
        itemBuilder: (_, index) {
          final ep = model.episodes[indices[index]];
          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
            child: _DrawerEpisodeRow(
              key: ValueKey<String>('workspace-drawer-episode-${ep.episodeKey}'),
              episode: ep,
              tokens: tokens,
              onTap: () => widget.onPlayEpisode(ep),
              onVersion: widget.onPlayVersion == null ? null : (key) => widget.onPlayVersion!(ep, key),
            ),
          );
        },
      );
}

class _PreferenceDropdownRow<T> extends StatelessWidget {
  const _PreferenceDropdownRow({
    required this.label,
    required this.value,
    required this.items,
    required this.onChanged,
  });

  final String label;
  final T? value;
  final List<ControlCenterOption<T>> items;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return Row(
      children: <Widget>[
        SizedBox(
          width: 96,
          child: Text(
            label,
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.body,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: ControlCenterDropdown<T>(
            value: value,
            items: items,
            onChanged: onChanged,
            label: label,
          ),
        ),
      ],
    );
  }
}

class _DrawerSecondaryChipButton extends StatelessWidget {
  const _DrawerSecondaryChipButton({
    super.key,
    required this.label,
    required this.onTap,
    this.selected = false,
  });

  final String label;
  final VoidCallback? onTap;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
        foregroundColor: selected ? tokens.statusFg(tokens.accentColor) : tokens.textSecondaryColor,
        backgroundColor: selected
            ? tokens.accentColor.withValues(alpha: 0.14)
            : tokens.surfaceColor.withValues(alpha: 0),
        side: BorderSide(
          color: selected ? tokens.accentColor : tokens.hairlineBorderColor,
        ),
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
        textStyle: const TextStyle(
          fontSize: VelaTypographyTokens.caption,
          fontWeight: FontWeight.w600,
        ),
      ),
      onPressed: onTap,
      child: Text(label),
    );
  }
}

class _DrawerEpisodeRow extends StatefulWidget {
  const _DrawerEpisodeRow({
    super.key,
    required this.onVersion,
    required this.episode,
    required this.tokens,
    required this.onTap,
  });

  final WorkspaceDrawerEpisodeModel episode;
  final ValueChanged<SourceItemKey>? onVersion;
  final VelaVisualTokens tokens;
  final VoidCallback onTap;

  @override
  State<_DrawerEpisodeRow> createState() => _DrawerEpisodeRowState();
}

class _DrawerEpisodeRowState extends State<_DrawerEpisodeRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ep = widget.episode;
    final tokens = widget.tokens;
    final versions = ep.sources;
    final play = ep.hasPlayableSource ? widget.onTap : null;
    final wholeRow = versions.length <= 1 ||
        (widget.onVersion == null && versions.every((source) => source.playable));
    final numStr = ep.episodeNumber != null
        ? ep.episodeNumber!.toString().padLeft(2, '0')
        : 'SP';
    final progress = ep.progress?.clamp(0.0, 1.0);

    final name = EpisodeGroups.episodeName(ep.title, ep.originalFileName, ep.episodeNumber);
    Widget titleText = Text(
      name ?? (ep.isCurrent ? '正在播放' : ep.completed ? '已看完' :
          (progress ?? 0) > 0 ? '已看 ${watchProgressLabel(progress!)}' : '未观看'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: tokens.textPrimaryColor,
        fontSize: VelaTypographyTokens.body,
        fontWeight: ep.isCurrent ? FontWeight.w700 : FontWeight.w500,
      ),
    );

    if (ep.originalFileName != null && ep.originalFileName!.isNotEmpty) {
      titleText = VelaTooltip(
        message: ep.originalFileName!,
        child: titleText,
      );
    }

    final row = MouseRegion(
      cursor: play == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = play != null),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: wholeRow ? play : null,
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
          decoration: BoxDecoration(
            color: ep.isCurrent
                ? tokens.accentSelectedBgColor
                : (_hovered ? tokens.controlHoverFillColor : tokens.insetSurfaceColor),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: ep.isCurrent
                  ? tokens.accentSubtleBorderColor
                  : tokens.hairlineBorderColor,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: wholeRow ? null : play,
                child: Row(children: <Widget>[
                  SizedBox(
                    width: 28,
                    child: Text(
                      numStr,
                      style: TextStyle(
                        color: ep.isCurrent
                            ? tokens.statusFg(tokens.accentColor)
                            : tokens.textSecondaryColor,
                        fontSize: VelaTypographyTokens.label,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(child: titleText),
                  if (play == null) Text('暂无可用片源', style: TextStyle(color: tokens.textSecondaryColor, fontSize: 11)),
                  const SizedBox(width: 8),
                  for (final src in ep.sources.where((s) => s.playable).take(2))
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: tokens.controlHoverFillColor,
                          borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                          child: Text(
                            src.protocol.shortLabel,
                            style: TextStyle(
                              color: tokens.textSecondaryColor,
                              fontSize: 10,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (ep.completed)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Icon(
                        Icons.check_rounded,
                        size: 14,
                        color: tokens.accentColor,
                      ),
                    ),
                  if (ep.durationLabel != null)
                    Text(
                      ep.durationLabel!,
                      style: TextStyle(
                        color: tokens.textSecondaryColor,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                ]),
              ),
              if (versions.length > 1)
                for (final version in versions.indexed)
                  Padding(
                    padding: const EdgeInsets.only(top: 5, left: 34),
                    child: InkWell(
                      borderRadius: VelaVisualTokensFlutterX.badgeRadius,
                      onTap: widget.onVersion == null || !version.$2.playable
                          ? null
                          : () => widget.onVersion!(version.$2.sourceKey),
                      child: VelaOverflowText(
                        '版本 ${version.$1 + 1} · ${version.$2.summaryLabel}${version.$2.playable ? '' : ' · 不可用'}',
                        maxLines: 2,
                        style: TextStyle(
                          color: tokens.textSecondaryColor, fontSize: VelaTypographyTokens.caption,
                        ),
                      ),
                    ),
                  ),
              if (progress != null && !ep.completed) ...<Widget>[
                const SizedBox(height: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: progress,
                    semanticsValue: watchProgressLabel(progress),
                    minHeight: 2.5,
                    backgroundColor: tokens.controlFillColor,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      tokens.accentColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return VelaFocusableButton(onActivate: play, selected: ep.isCurrent, child: row);
  }
}
