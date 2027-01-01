import 'dart:async';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../../../app/playback_orchestrator/index.dart' show StreamPlayPhaseState;
import '../stream_source_snapshot_binding.dart' show PreferenceIssue;
import '../../../app/stream_play/management_index.dart' show decodeStreamRuleSourceId;
import '../../appearance_tokens_ext.dart';
import '../workspace_transition.dart';

import '../stream_workspace/playback.dart';
import 'models.dart';
import 'source_picker.dart';
import 'view.dart';

enum WorkDetailSectionTab {
  episodes('选集'),
  characters('角色'),
  staff('制作人员'),
  relations('关联系列');

  const WorkDetailSectionTab(this.label);
  final String label;
}

class ResolvedSelection {
  const ResolvedSelection(
    this.source,
    this.route,
    this.scope, {
    required this.explicit,
  });

  final WorkPlaySourceViewData source;
  final WorkPlayRouteViewData route;
  final WorkSourcePickScope scope;
  final bool explicit;

  String? requestSourceId(WorkChapterViewData chapter) =>
      explicit ||
          (source.isLocal && chapter.preferredSourceId == source.sourceId)
      ? source.sourceId
      : null;

  String? get requestRouteId =>
      explicit || source.isLocal ? route.routeId : null;
}

abstract class WorkSelectionState extends State<WorkDetailView> {
  late ScrollController scrollController;
  String? _selectedSeasonKey;
  String? _selectedChapterKey;
  // Keep the picker highlight after returning from an error. Only a
  // freshly confirmed online choice may constrain a playback intent.
  final _sessionChoices = <String, ({WorkSourceChoice choice, bool pending})>{};
  bool handlingImport = false;
  String? localNotice;
  WorkDetailSectionTab sectionTab = WorkDetailSectionTab.episodes;
  Widget buildSectionIndicator(int index, int count) {
    final tokens = VelaAppearanceScope.of(context);
    return WorkspacePill(
      index: index,
      count: count,
      vertical: false,
      padding: const EdgeInsets.symmetric(horizontal: 2),
      decoration: tokens.glassRimDecoration(VelaVisualTokensFlutterX.controlRadius).copyWith(
        color: tokens.cardSurfaceColor,
        border: Border.all(
          color: tokens.isLight ? tokens.hairlineBorderColor : tokens.focusRingColor.withValues(alpha: .48),
        ),
      ),
    );
  }

  bool episodeGridView = true;
  bool synopsisExpanded = false;
  Timer? _phaseTimer;
  final _phaseElapsedSeconds = ValueNotifier<int>(0);
  final GlobalKey activePhaseCardKey = GlobalKey();
  final GlobalKey viewportKey = GlobalKey();

  double get currentScrollOffset => scrollController.hasClients
      ? scrollController.offset
      : widget.model.initialScrollOffset;

  String? get selectedSeasonKey => _selectedSeasonKey;
  String? get selectedChapterKey => _selectedChapterKey;

  WorkSeasonViewData? get selectedSeason =>
      widget.model.seasonByKey(_selectedSeasonKey) ??
      widget.model.seasons.firstOrNull;

  WorkChapterViewData? get selectedChapter =>
      widget.model.chapterByKey(_selectedChapterKey);

  StreamPlayPhaseState? get activePlayPhaseForWork {
    final phase = widget.playPhase;
    if (phase == null || phase.workId != widget.model.workId) return null;
    return phase;
  }

  @override
  void initState() {
    super.initState();
    scrollController = ScrollController(
      initialScrollOffset: widget.model.initialScrollOffset,
    )..addListener(_onScroll);
    _syncSelectionFromModel();
  }

  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _visible = TickerMode.valuesOf(context).enabled;
    _syncPlayPhaseTimer();
  }

  @override
  void didUpdateWidget(covariant WorkDetailView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playPhase != widget.playPhase ||
        oldWidget.model.workId != widget.model.workId) {
      _syncPlayPhaseTimer();
    }
    if (oldWidget.model.workId != widget.model.workId) {
      _sessionChoices.clear();
      handlingImport = false;
      localNotice = null;
      sectionTab = WorkDetailSectionTab.episodes;
      synopsisExpanded = false;
      _syncSelectionFromModel();
      final workId = widget.model.workId;
      final targetOffset = widget.model.initialScrollOffset;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            widget.model.workId != workId ||
            !scrollController.hasClients) {
          return;
        }
        final target = targetOffset.clamp(
          0.0,
          scrollController.position.maxScrollExtent,
        );
        if (scrollController.offset != target) {
          scrollController.jumpTo(target);
        }
      });
      return;
    }

    final model = widget.model;
    if (model.selectedChapterKey != null &&
        model.selectedChapterKey != _selectedChapterKey &&
        model.selectedChapterKey != oldWidget.model.selectedChapterKey) {
      final chapter = model.chapterByKey(model.selectedChapterKey);
      if (chapter != null) {
        _selectedChapterKey = chapter.chapterKey;
        _selectedSeasonKey =
            model.seasonKeyOfChapter(chapter.chapterKey) ??
            model.selectedSeasonKey ??
            _selectedSeasonKey;
        return;
      }
    }
    if (model.selectedSeasonKey != null &&
        model.selectedSeasonKey != _selectedSeasonKey &&
        model.selectedSeasonKey != oldWidget.model.selectedSeasonKey) {
      final season = model.seasonByKey(model.selectedSeasonKey);
      if (season != null) {
        _selectedSeasonKey = season.seasonKey;
        _selectedChapterKey = season.chapters.firstOrNull?.chapterKey;
        return;
      }
    }
    if (model.chapterByKey(_selectedChapterKey) == null) {
      _syncSelectionFromModel();
    }
  }

  @override
  void dispose() {
    _phaseTimer?.cancel();
    _phaseTimer = null;
    _phaseElapsedSeconds.dispose();
    scrollController.removeListener(_onScroll);
    scrollController.dispose();
    super.dispose();
  }

  void _syncPlayPhaseTimer() {
    final phase = activePlayPhaseForWork;
    if (!_visible || phase == null) {
      _phaseTimer?.cancel();
      _phaseTimer = null;
      _phaseElapsedSeconds.value = 0;
      return;
    }
    final elapsed = math.max(
      0,
      DateTime.now().difference(phase.startedAt).inSeconds,
    );
    _phaseElapsedSeconds.value = elapsed;
    _phaseTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final active = activePlayPhaseForWork;
      if (active == null) {
        _phaseTimer?.cancel();
        _phaseTimer = null;
        return;
      }
      final nextSeconds = math.max(
        0,
        DateTime.now().difference(active.startedAt).inSeconds,
      );
      _phaseElapsedSeconds.value = nextSeconds;
    });
  }

  void _syncSelectionFromModel() {
    final model = widget.model;
    final chapter =
        model.chapterByKey(model.selectedChapterKey) ??
        model.chapterByKey(model.resume.chapterKey) ??
        model.chapterByKey(model.currentChapterKey);
    if (chapter != null) {
      _selectedChapterKey = chapter.chapterKey;
      _selectedSeasonKey =
          model.seasonKeyOfChapter(chapter.chapterKey) ??
          model.selectedSeasonKey ??
          model.seasons.firstOrNull?.seasonKey;
      return;
    }
    final season =
        model.seasonByKey(model.selectedSeasonKey) ?? model.seasons.firstOrNull;
    _selectedSeasonKey = season?.seasonKey;
    _selectedChapterKey = season?.chapters.firstOrNull?.chapterKey;
  }

  void _onScroll() {
    _emitIntent();
  }

  void _emitIntent() {
    final callback = widget.onIntentChanged;
    if (callback == null) return;
    callback(
      WorkDetailIntent(
        workId: widget.model.workId,
        seasonKey: _selectedSeasonKey,
        chapterKey: _selectedChapterKey,
        scrollOffset: currentScrollOffset,
      ),
    );
  }

  void selectSeason(WorkSeasonViewData season) {
    context.findAncestorStateOfType<StreamPlaybackState>()?.cancelDirectRead();
    final currentStillInSeason =
        widget.model.seasonKeyOfChapter(_selectedChapterKey) ==
        season.seasonKey;
    setState(() {
      _selectedSeasonKey = season.seasonKey;
      localNotice = null;
      if (!currentStillInSeason) {
        _selectedChapterKey = season.chapters.firstOrNull?.chapterKey;
      }
    });
    _emitIntent();
  }

  void _selectChapter(WorkChapterViewData chapter) {
    context.findAncestorStateOfType<StreamPlaybackState>()?.cancelDirectRead();
    final seasonKey = widget.model.seasonKeyOfChapter(chapter.chapterKey);
    setState(() {
      _selectedChapterKey = chapter.chapterKey;
      localNotice = null;
      if (seasonKey != null) _selectedSeasonKey = seasonKey;
    });
    _emitIntent();
  }

  List<WorkPlaySourceViewData> _sourcesForMode(WorkChapterViewData chapter) {
    final all = chapter.sources;
    switch (widget.model.sourceMode) {
      case WorkSourceMode.localOnly:
        return all.where((source) => source.isLocal).toList(growable: false);
      case WorkSourceMode.onlineOnly:
        return all.where((source) => !source.isLocal).toList(growable: false);
      case WorkSourceMode.localFirst:
        return <WorkPlaySourceViewData>[
          ...all.where((source) => source.isLocal),
          ...all.where((source) => !source.isLocal),
        ];
    }
  }

  bool _sourceUsable(WorkPlaySourceViewData source) =>
      source.isPlayable &&
      source.effectiveRoutes.any((route) => route.available);

  ResolvedSelection? resolveSelection(WorkChapterViewData chapter) {
    final candidates = _sourcesForMode(chapter);
    final pick = _sessionChoices[chapter.chapterKey];
    final session = pick?.choice;
    if (session != null) {
      for (final source in candidates) {
        if (source.sourceId != session.sourceId) continue;
        if (!_sourceUsable(source)) break;
        final index = session.routeId.startsWith('stream-index:')
            ? int.tryParse(session.routeId.split(':').last)
            : null;
        final route = index != null && !source.isLocal
            ? WorkPlayRouteViewData(
                routeId: session.routeId,
                label: '线路 ${index + 1}',
              )
            : source.effectiveRoutes
                  .where(
                    (item) => item.routeId == session.routeId && item.available,
                  )
                  .firstOrNull;
        if (route != null) {
          return ResolvedSelection(
            source,
            route,
            session.scope,
            explicit: pick!.pending,
          );
        }
        break;
      }
    }

    if (chapter.preferredSourceId != null) {
      for (final source in candidates) {
        if (source.sourceId != chapter.preferredSourceId) continue;
        if (!_sourceUsable(source)) break;
        final route =
            source.effectiveRoutes
                .where(
                  (item) =>
                      item.routeId == chapter.preferredRouteId &&
                      item.available,
                )
                .firstOrNull ??
            source.effectiveRoutes.where((item) => item.available).firstOrNull;
        if (route != null) {
          return ResolvedSelection(
            source,
            route,
            WorkSourcePickScope.workPreference,
            explicit: false,
          );
        }
        break;
      }
    }

    for (final source in candidates) {
      if (!_sourceUsable(source)) continue;
      final route = source.effectiveRoutes
          .where((item) => item.available)
          .firstOrNull;
      if (route != null) {
        return ResolvedSelection(
          source,
          route,
          WorkSourcePickScope.thisTime,
          explicit: widget.model.sourceMode == WorkSourceMode.localOnly,
        );
      }
    }
    return null;
  }

  int _defaultStartPositionMs(WorkChapterViewData chapter) {
    final resume = widget.model.resume;
    if (resume.chapterKey != chapter.chapterKey || !resume.hasProgress) {
      return 0;
    }
    return resume.knownCut ? resume.positionMs : 0;
  }

  WorkChapterViewData? get _continueChapter =>
      widget.model.chapterByKey(widget.model.resume.chapterKey) ??
      selectedChapter ??
      widget.model.allChapters.firstOrNull;

  String get continueLabel {
    final chapter = _continueChapter;
    final resume = widget.model.resume;
    if (chapter == null) return '开始播放';
    if (resume.chapterKey == chapter.chapterKey && resume.hasProgress) {
      return resume.knownCut
          ? '继续播放 · ${formatWorkTime(resume.positionMs)}'
          : '从头播放';
    }
    return '开始播放';
  }

  bool get canContinue {
    final chapter = _continueChapter;
    return chapter != null &&
        widget.onPlayChapter != null &&
        resolveSelection(chapter) != null;
  }

  void handleContinue() {
    final chapter = _continueChapter;
    if (chapter == null) return;
    _selectChapter(chapter);
    _playChapter(chapter, reason: WorkPlayReason.continueWatching);
  }

  void handleStartFromBeginning() {
    final chapter = _continueChapter;
    if (chapter == null) return;
    _selectChapter(chapter);
    _playChapter(
      chapter,
      reason: WorkPlayReason.startFromBeginning,
      startPositionMs: 0,
    );
  }

  void handleNearby() {
    final resume = widget.model.resume;
    final chapter = widget.model.chapterByKey(resume.chapterKey);
    final nearby = resume.nearbyPositionMs;
    if (chapter == null || nearby == null) return;
    _selectChapter(chapter);
    _playChapter(
      chapter,
      reason: WorkPlayReason.explicitNearby,
      startPositionMs: nearby,
    );
  }

  void _playChapter(
    WorkChapterViewData chapter, {
    required WorkPlayReason reason,
    int? startPositionMs,
  }) {
    final selection = resolveSelection(chapter);
    if (selection == null) return;
    final request = WorkPlayRequest(
      workId: widget.model.workId,
      seasonKey:
          widget.model.seasonKeyOfChapter(chapter.chapterKey) ??
          _selectedSeasonKey,
      chapterKey: chapter.chapterKey,
      generation: widget.model.generation,
      sourceId: selection.requestSourceId(chapter),
      routeId: selection.requestRouteId,
      startPositionMs: startPositionMs ?? _defaultStartPositionMs(chapter),
      reason: reason,
      scope: selection.scope,
    );
    final pick = _sessionChoices[chapter.chapterKey];
    if (widget.onPlayChapter != null && !selection.source.isLocal && pick != null && pick.pending) {
      setState(() => _sessionChoices[chapter.chapterKey] = (choice: pick.choice, pending: false));
    }
    widget.onPlayChapter?.call(request);
  }

  void tapChapter(WorkChapterViewData chapter) {
    _selectChapter(chapter);
    _playChapter(chapter, reason: WorkPlayReason.chapterTap);
  }

  Future<List<WorkPlayRouteViewData>> chapterRoads(String sourceId, String chapterKey);

  Future<void> openSourcePicker(WorkChapterViewData chapter, {Offset? anchor}) async {
    _selectChapter(chapter);
    final current = resolveSelection(chapter);
    final workspace = context.findAncestorStateOfType<StreamPlaybackState>();
    final generation = widget.model.generation;
    final attempt = workspace?.playAttempt;
    final route = workspace?.ruleRoute;
    bool valid() => mounted && generation == widget.model.generation && selectedChapter?.chapterKey == chapter.chapterKey &&
        (workspace == null || workspace.mounted && workspace.playAttempt == attempt &&
            workspace.ruleRoute == route && widget.model.networkScope == workspace.store.scope);
    final base = await workspace?.snapshotBinding?.read().timeout(
        const Duration(seconds: 2), onTimeout: () => null);
    if (!mounted || !valid()) return;
    final preferred = base?.aggregate.workPreferences['workPreferredRule:${widget.model.workId}'];
    final saved = current?.explicit == true || current?.source.isLocal == true ||
        chapter.resumePreferredRuleId != null || preferred == null ? null :
        _sourcesForMode(chapter).where((s) => _sourceUsable(s) &&
            decodeStreamRuleSourceId(s.sourceId)?.ruleId == preferred).firstOrNull;
    final result = await showSourcePicker(
      context: context,
      builder: (_) => SourcePickerDialog(
        anchor: anchor,
        loadRoads: workspace == null ? null : chapterRoads,
        chapter: chapter,
        sources: _sourcesForMode(chapter),
        initialSourceId: saved?.sourceId ?? current?.source.sourceId ?? chapter.preferredSourceId,
        initialRouteId: saved == null ? current?.route.routeId ?? chapter.preferredRouteId : null,
        initialScope: saved != null || _initialScopeIsWorkPreference(chapter, current)
            ? WorkSourcePickScope.workPreference
            : WorkSourcePickScope.thisTime,
      ),
    );
    if (!valid() || result == null) return;
    if (result.addSource) {
      await handleAddPlaySource();
      return;
    }
    final sourceId = result.sourceId;
    final routeId = result.routeId;
    if (sourceId == null || routeId == null) return;
    final choice = WorkSourceChoice(
      workId: widget.model.workId,
      seasonKey: widget.model.seasonKeyOfChapter(chapter.chapterKey),
      chapterKey: chapter.chapterKey,
      sourceId: sourceId,
      routeId: routeId,
      scope: result.scope,
    );
    setState(() {
      _sessionChoices[chapter.chapterKey] = (choice: choice, pending: true);
    });
    widget.onSourceSelected?.call(choice);
    final rule = decodeStreamRuleSourceId(sourceId);
    if (workspace != null && rule != null && choice.scope == WorkSourcePickScope.workPreference) {
      bool currentChoice() => valid() && workspace.onlineAllowed && choice.workId == widget.model.workId &&
          identical(_sessionChoices[chapter.chapterKey]?.choice, choice);
      setState(() => localNotice = '正在保存偏好…');
      try {
        await workspace.saveWorkPreference(choice.workId, rule.ruleId, rule.version, currentChoice, base);
        if (currentChoice()) setState(() => localNotice = '已保存本作品偏好来源');
      } on PreferenceIssue catch (issue) {
        if (currentChoice()) setState(() => localNotice = '${issue.message}，当前选择仅本次使用');
      } finally {
        if (mounted && localNotice == '正在保存偏好…' && !currentChoice() &&
            identical(_sessionChoices[chapter.chapterKey]?.choice, choice)) {
          setState(() => localNotice = null);
        }
      }
    }
  }

  bool _initialScopeIsWorkPreference(
    WorkChapterViewData chapter,
    ResolvedSelection? current,
  ) =>
      chapter.preferredSourceId != null &&
      current?.source.sourceId == chapter.preferredSourceId;

  Future<void> handleAddPlaySource() async {
    final chapter = selectedChapter;
    final callback = widget.onAddPlaySource;
    if (chapter == null || callback == null || handlingImport) return;

    final workId = widget.model.workId;
    final generation = widget.model.generation;
    final originalSeasonKey = _selectedSeasonKey;
    final originalChapterKey = _selectedChapterKey;
    final originalScrollOffset = currentScrollOffset;
    final startPositionMs = _defaultStartPositionMs(chapter);

    setState(() {
      handlingImport = true;
      localNotice = null;
    });

    WorkSourceImportOutcome outcome;
    try {
      outcome = await callback(
        WorkSourceImportRequest(
          workId: workId,
          seasonKey: originalSeasonKey,
          chapterKey: chapter.chapterKey,
          generation: generation,
        ),
      );
    } catch (_) {
      outcome = WorkSourceImportOutcome.failed;
    }
    if (!mounted) return;

    final sameGeneration =
        widget.model.workId == workId && widget.model.generation == generation;
    if (!sameGeneration) {
      setState(() {
        handlingImport = false;
      });
      return;
    }

    if (outcome == WorkSourceImportOutcome.succeeded) {
      final currentChapter = widget.model.chapterByKey(originalChapterKey);
      setState(() {
        handlingImport = false;
        localNotice = null;
      });
      if (currentChapter != null) {
        final selection = resolveSelection(currentChapter);
        widget.onPlayChapter?.call(
          WorkPlayRequest(
            workId: workId,
            seasonKey:
                widget.model.seasonKeyOfChapter(currentChapter.chapterKey) ??
                originalSeasonKey,
            chapterKey: currentChapter.chapterKey,
            generation: generation,
            sourceId: selection?.requestSourceId(currentChapter),
            routeId: selection?.requestRouteId,
            startPositionMs: startPositionMs,
            reason: WorkPlayReason.autoContinueAfterImport,
            scope: selection?.scope ?? WorkSourcePickScope.thisTime,
          ),
        );
      }
      return;
    }

    setState(() {
      handlingImport = false;
      _selectedSeasonKey = originalSeasonKey;
      _selectedChapterKey = originalChapterKey;
      localNotice = outcome.notice;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (scrollController.hasClients) {
        final target = originalScrollOffset.clamp(
          0.0,
          scrollController.position.maxScrollExtent,
        );
        scrollController.jumpTo(target);
      }
      _emitIntent();
    });
  }

  Widget phaseText(
    StreamPlayPhaseState phase, {
    String prefix = '',
    String suffix = '',
    required TextStyle style,
  }) => ValueListenableBuilder<int>(
    valueListenable: _phaseElapsedSeconds,
    builder: (_, seconds, _) => Text(
      '$prefix${phase.label} · ${seconds}s$suffix',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    ),
  );
}
