import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../app/stream_session_binding.dart';
import '../../media/bangumi_search_client.dart';
import '../../media/local_library/library_cover_resolver.dart';
import '../../media/stream_cover_cache.dart';
import 'stream_cover_image.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';

enum WorkSourceMode {
  localFirst('本地优先'),
  localOnly('仅本地'),
  onlineOnly('仅在线');

  const WorkSourceMode(this.label);
  final String label;
}

enum WorkChapterKind {
  main('正片'),
  recap('总集篇'),
  special('特典');

  const WorkChapterKind(this.label);
  final String label;
}

enum WorkSourcePickScope {
  thisTime('仅本次'),
  workPreference('作品偏好');

  const WorkSourcePickScope(this.label);
  final String label;
}

enum WorkSourceImportOutcome { succeeded, failed, cancelled }

enum WorkPlayReason {
  chapterTap,
  continueWatching,
  explicitNearby,
  startFromBeginning,
  autoContinueAfterImport,
}

@immutable
class WorkPlayRouteViewData {
  const WorkPlayRouteViewData({
    required this.routeId,
    required this.label,
    this.detailLabel,
    this.available = true,
  });

  final String routeId;
  final String label;
  final String? detailLabel;
  final bool available;

  String get displayLabel {
    final detail = detailLabel?.trim();
    return detail == null || detail.isEmpty ? label : '$label · $detail';
  }
}

@immutable
class WorkPlaySourceViewData {
  const WorkPlaySourceViewData({
    required this.sourceId,
    required this.displayName,
    this.detailLabel,
    this.isLocal = false,
    this.availability = SourceItemAvailability.available,
    this.routes = const <WorkPlayRouteViewData>[],
  });

  final String sourceId;
  final String displayName;
  final String? detailLabel;
  final bool isLocal;
  final SourceItemAvailability availability;
  final List<WorkPlayRouteViewData> routes;

  bool get isPlayable => availability == SourceItemAvailability.available;

  List<WorkPlayRouteViewData> get effectiveRoutes => routes.isEmpty
      ? const <WorkPlayRouteViewData>[
          WorkPlayRouteViewData(routeId: 'default', label: '默认线路'),
        ]
      : routes;

  String get availabilityLabel => switch (availability) {
    SourceItemAvailability.available => '可用',
    SourceItemAvailability.offline => '离线',
    SourceItemAvailability.missing => '缺失',
    SourceItemAvailability.authenticationRequired => '需要认证',
    SourceItemAvailability.disabled => '已禁用',
    SourceItemAvailability.unknown => '待检测',
  };
}

@immutable
class WorkResumeViewData {
  const WorkResumeViewData({
    this.chapterKey,
    this.positionMs = 0,
    this.durationMs,
    this.knownCut = true,
    this.nearbyPositionMs,
  });

  final String? chapterKey;
  final int positionMs;
  final int? durationMs;
  final bool knownCut;
  final int? nearbyPositionMs;

  bool get hasProgress => chapterKey != null && positionMs > 0;
  bool get unknownCutWithProgress => !knownCut && hasProgress;
}

@immutable
class WorkCorrectionViewData {
  const WorkCorrectionViewData({
    this.locked = false,
    this.canUndo = false,
    this.label = '资料与来源纠错',
  });

  final bool locked;
  final bool canUndo;
  final String label;
}

@immutable
class WorkChallengeViewData {
  const WorkChallengeViewData({
    required this.sessionId,
    required this.url,
    this.message = '目标站点需要手动人机验证',
  });

  final String sessionId;
  final String url;
  final String message;
}

@immutable
class WorkChapterViewData {
  WorkChapterViewData({
    required this.chapterKey,
    required this.title,
    this.episodeNumber,
    this.seasonEpisodeNumber,
    this.kind = WorkChapterKind.main,
    this.durationLabel,
    this.stillUrl,
    this.thumbnailFile,
    this.progress,
    this.completed = false,
    this.isCurrent = false,
    this.preferredSourceId,
    this.preferredRouteId,
    List<WorkPlaySourceViewData> sources = const <WorkPlaySourceViewData>[],
  }) : sources = List.unmodifiable(sources);

  final String chapterKey;
  final String title;
  final int? episodeNumber;
  final int? seasonEpisodeNumber;
  final WorkChapterKind kind;
  final String? durationLabel;
  final String? stillUrl;
  final File? thumbnailFile;
  final double? progress;
  final bool completed;
  final bool isCurrent;
  final String? preferredSourceId;
  final String? preferredRouteId;
  final List<WorkPlaySourceViewData> sources;

  String get displayTitle => title.trim().isEmpty ? kind.label : title.trim();
}

@immutable
class WorkSeasonViewData {
  WorkSeasonViewData({
    required this.seasonKey,
    required this.label,
    List<WorkChapterViewData> chapters = const <WorkChapterViewData>[],
  }) : chapters = List.unmodifiable(chapters);

  final String seasonKey;
  final String label;
  final List<WorkChapterViewData> chapters;
}

@immutable
class WorkDetailViewModel {
  WorkDetailViewModel({
    required this.workId,
    required this.title,
    this.originalTitle,
    this.subtitle = '',
    List<String> metadata = const <String>[],
    this.posterFile,
    this.fallbackThumbnailFile,
    this.posterUrl,
    this.gradientPlaceholder,
    this.isFavorite = false,
    this.sourceMode = WorkSourceMode.localFirst,
    List<WorkSeasonViewData> seasons = const <WorkSeasonViewData>[],
    this.selectedSeasonKey,
    this.selectedChapterKey,
    this.initialScrollOffset = 0,
    this.resume = const WorkResumeViewData(),
    this.isMovie = false,
    this.generation = 0,
    this.isLoading = false,
    this.loadingStageLabel,
    this.loadingProgress,
    this.failureMessage,
    this.correction = const WorkCorrectionViewData(),
    this.challenge,
    this.subjectDetail,
  }) : metadata = List.unmodifiable(metadata),
       seasons = List.unmodifiable(seasons);

  final String workId;
  final String title;
  final String? originalTitle;
  final String subtitle;
  final List<String> metadata;
  final File? posterFile;
  final File? fallbackThumbnailFile;
  final String? posterUrl;
  final CoverGradientSpec? gradientPlaceholder;
  final bool isFavorite;
  final WorkSourceMode sourceMode;
  final List<WorkSeasonViewData> seasons;
  final String? selectedSeasonKey;
  final String? selectedChapterKey;
  final double initialScrollOffset;
  final WorkResumeViewData resume;
  final bool isMovie;
  final int generation;
  final bool isLoading;
  final String? loadingStageLabel;
  final double? loadingProgress;
  final String? failureMessage;
  final WorkCorrectionViewData correction;
  final WorkChallengeViewData? challenge;
  final BangumiSubjectDetail? subjectDetail;

  Iterable<WorkChapterViewData> get allChapters =>
      seasons.expand((season) => season.chapters);

  WorkSeasonViewData? seasonByKey(String? key) {
    if (key == null) return null;
    for (final season in seasons) {
      if (season.seasonKey == key) return season;
    }
    return null;
  }

  WorkChapterViewData? chapterByKey(String? key) {
    if (key == null) return null;
    for (final chapter in allChapters) {
      if (chapter.chapterKey == key) return chapter;
    }
    return null;
  }

  String? seasonKeyOfChapter(String? chapterKey) {
    if (chapterKey == null) return null;
    for (final season in seasons) {
      for (final chapter in season.chapters) {
        if (chapter.chapterKey == chapterKey) return season.seasonKey;
      }
    }
    return null;
  }
}

@immutable
class WorkDetailIntent {
  const WorkDetailIntent({
    required this.workId,
    required this.seasonKey,
    required this.chapterKey,
    required this.scrollOffset,
  });

  final String workId;
  final String? seasonKey;
  final String? chapterKey;
  final double scrollOffset;
}

@immutable
class WorkSourceChoice {
  const WorkSourceChoice({
    required this.workId,
    required this.seasonKey,
    required this.chapterKey,
    required this.sourceId,
    required this.routeId,
    required this.scope,
  });

  final String workId;
  final String? seasonKey;
  final String chapterKey;
  final String sourceId;
  final String routeId;
  final WorkSourcePickScope scope;
}

@immutable
class WorkSourceImportRequest {
  const WorkSourceImportRequest({
    required this.workId,
    required this.seasonKey,
    required this.chapterKey,
    required this.generation,
  });

  final String workId;
  final String? seasonKey;
  final String chapterKey;
  final int generation;
}

@immutable
class WorkPlayRequest {
  const WorkPlayRequest({
    required this.workId,
    required this.seasonKey,
    required this.chapterKey,
    required this.generation,
    required this.startPositionMs,
    required this.reason,
    this.sourceId,
    this.routeId,
    this.scope = WorkSourcePickScope.thisTime,
  });

  final String workId;
  final String? seasonKey;
  final String chapterKey;
  final int generation;
  final String? sourceId;
  final String? routeId;
  final int startPositionMs;
  final WorkPlayReason reason;
  final WorkSourcePickScope scope;
}

String formatWorkTime(int milliseconds) {
  final totalSeconds = (milliseconds / 1000).round();
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '${hours.toString().padLeft(2, '0')}:$mm:$ss';
  }
  return '$mm:$ss';
}

enum _WorkDetailSectionTab {
  episodes('选集'),
  characters('角色'),
  staff('制作人员'),
  relations('关联系列');

  const _WorkDetailSectionTab(this.label);
  final String label;
}

class WorkDetailView extends StatefulWidget {
  const WorkDetailView({
    super.key,
    required this.model,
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

class WorkDetailViewState extends State<WorkDetailView> {
  late ScrollController _scrollController;
  String? _selectedSeasonKey;
  String? _selectedChapterKey;
  final Map<String, WorkSourceChoice> _sessionChoices =
      <String, WorkSourceChoice>{};
  bool _handlingImport = false;
  String? _localNotice;
  _WorkDetailSectionTab _sectionTab = _WorkDetailSectionTab.episodes;
  bool _episodeGridView = true;
  bool _synopsisExpanded = false;
  Timer? _phaseTimer;
  int _phaseElapsedSeconds = 0;
  String? _hoveredChapterKey;
  final GlobalKey _activePhaseCardKey = GlobalKey();
  final GlobalKey _viewportKey = GlobalKey();

  double get currentScrollOffset => _scrollController.hasClients
      ? _scrollController.offset
      : widget.model.initialScrollOffset;

  String? get selectedSeasonKey => _selectedSeasonKey;
  String? get selectedChapterKey => _selectedChapterKey;

  WorkSeasonViewData? get _selectedSeason =>
      widget.model.seasonByKey(_selectedSeasonKey) ??
      widget.model.seasons.firstOrNull;

  WorkChapterViewData? get _selectedChapter =>
      widget.model.chapterByKey(_selectedChapterKey);

  StreamPlayPhaseState? get _activePlayPhaseForWork {
    final phase = widget.playPhase;
    if (phase == null || phase.workId != widget.model.workId) return null;
    return phase;
  }

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController(
      initialScrollOffset: widget.model.initialScrollOffset,
    )..addListener(_onScroll);
    _syncSelectionFromModel();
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
      _handlingImport = false;
      _localNotice = null;
      _sectionTab = _WorkDetailSectionTab.episodes;
      _synopsisExpanded = false;
      _syncSelectionFromModel();
      final workId = widget.model.workId;
      final targetOffset = widget.model.initialScrollOffset;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            widget.model.workId != workId ||
            !_scrollController.hasClients) {
          return;
        }
        final target = targetOffset.clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        );
        if (_scrollController.offset != target) {
          _scrollController.jumpTo(target);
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
      final season = model.seasonByKey(_selectedSeasonKey) ?? model.seasons.firstOrNull;
      _selectedSeasonKey = season?.seasonKey;
      _selectedChapterKey = season?.chapters.firstOrNull?.chapterKey;
    }
  }

  @override
  void dispose() {
    _phaseTimer?.cancel();
    _phaseTimer = null;
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    super.dispose();
  }

  void _syncPlayPhaseTimer() {
    final phase = _activePlayPhaseForWork;
    if (phase == null) {
      _phaseTimer?.cancel();
      _phaseTimer = null;
      _phaseElapsedSeconds = 0;
      return;
    }
    final elapsed = math.max(
      0,
      DateTime.now().difference(phase.startedAt).inSeconds,
    );
    _phaseElapsedSeconds = elapsed;
    _phaseTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final active = _activePlayPhaseForWork;
      if (active == null) {
        _phaseTimer?.cancel();
        _phaseTimer = null;
        return;
      }
      final nextSeconds = math.max(
        0,
        DateTime.now().difference(active.startedAt).inSeconds,
      );
      if (nextSeconds != _phaseElapsedSeconds) {
        setState(() => _phaseElapsedSeconds = nextSeconds);
      }
    });
  }

  void _syncSelectionFromModel() {
    final model = widget.model;
    final chapter = model.chapterByKey(model.selectedChapterKey);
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

  void _selectSeason(WorkSeasonViewData season) {
    final currentStillInSeason = season.chapters.any(
      (chapter) => chapter.chapterKey == _selectedChapterKey,
    );
    setState(() {
      _selectedSeasonKey = season.seasonKey;
      if (!currentStillInSeason) {
        _selectedChapterKey = season.chapters.firstOrNull?.chapterKey;
      }
    });
    _emitIntent();
  }

  void _selectChapter(WorkChapterViewData chapter) {
    final seasonKey = widget.model.seasonKeyOfChapter(chapter.chapterKey);
    setState(() {
      _selectedChapterKey = chapter.chapterKey;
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
      source.isPlayable && source.effectiveRoutes.any((route) => route.available);

  _ResolvedSelection? _resolveSelection(WorkChapterViewData chapter) {
    final candidates = _sourcesForMode(chapter);
    final session = _sessionChoices[chapter.chapterKey];
    if (session != null) {
      for (final source in candidates) {
        if (source.sourceId != session.sourceId) continue;
        if (!_sourceUsable(source)) break;
        final route = source.effectiveRoutes
            .where((item) => item.routeId == session.routeId && item.available)
            .firstOrNull;
        if (route != null) {
          return _ResolvedSelection(
            source,
            route,
            session.scope,
            explicit: true,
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
          return _ResolvedSelection(
            source,
            route,
            WorkSourcePickScope.workPreference,
            explicit: true,
          );
        }
        break;
      }
    }

    for (final source in candidates) {
      if (!_sourceUsable(source)) continue;
      final route =
          source.effectiveRoutes.where((item) => item.available).firstOrNull;
      if (route != null) {
        return _ResolvedSelection(
          source,
          route,
          WorkSourcePickScope.thisTime,
          explicit: false,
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
      _selectedChapter ??
      widget.model.allChapters.firstOrNull;

  String get _continueLabel {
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

  bool get _canContinue {
    final chapter = _continueChapter;
    return chapter != null &&
        widget.onPlayChapter != null &&
        _resolveSelection(chapter) != null;
  }

  void _handleContinue() {
    final chapter = _continueChapter;
    if (chapter == null) return;
    _selectChapter(chapter);
    _playChapter(chapter, reason: WorkPlayReason.continueWatching);
  }

  void _handleStartFromBeginning() {
    final chapter = _continueChapter;
    if (chapter == null) return;
    _selectChapter(chapter);
    _playChapter(
      chapter,
      reason: WorkPlayReason.startFromBeginning,
      startPositionMs: 0,
    );
  }

  void _handleNearby() {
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
    final selection = _resolveSelection(chapter);
    if (selection == null) return;
    final request = WorkPlayRequest(
      workId: widget.model.workId,
      seasonKey:
          widget.model.seasonKeyOfChapter(chapter.chapterKey) ??
          _selectedSeasonKey,
      chapterKey: chapter.chapterKey,
      generation: widget.model.generation,
      sourceId: selection.explicit ? selection.source.sourceId : null,
      routeId: selection.route.routeId,
      startPositionMs: startPositionMs ?? _defaultStartPositionMs(chapter),
      reason: reason,
      scope: selection.scope,
    );
    widget.onPlayChapter?.call(request);
  }

  void _tapChapter(WorkChapterViewData chapter) {
    _selectChapter(chapter);
    _playChapter(chapter, reason: WorkPlayReason.chapterTap);
  }

  Future<void> _openSourcePicker(WorkChapterViewData chapter) async {
    _selectChapter(chapter);
    final current = _resolveSelection(chapter);
    final result = await showControlCenterDialog<_SourcePickerResult>(
      context: context,
      builder: (_) => _SourcePickerDialog(
        chapter: chapter,
        sources: _sourcesForMode(chapter),
        initialSourceId: current?.source.sourceId ?? chapter.preferredSourceId,
        initialRouteId: current?.route.routeId ?? chapter.preferredRouteId,
        initialScope:
            _initialScopeIsWorkPreference(chapter, current)
            ? WorkSourcePickScope.workPreference
            : WorkSourcePickScope.thisTime,
      ),
    );
    if (!mounted || result == null) return;
    if (result.addSource) {
      await _handleAddPlaySource();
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
      _sessionChoices[chapter.chapterKey] = choice;
    });
    widget.onSourceSelected?.call(choice);
  }

  bool _initialScopeIsWorkPreference(
    WorkChapterViewData chapter,
    _ResolvedSelection? current,
  ) =>
      chapter.preferredSourceId != null &&
      current?.source.sourceId == chapter.preferredSourceId;

  Future<void> _handleAddPlaySource() async {
    final chapter = _selectedChapter;
    final callback = widget.onAddPlaySource;
    if (chapter == null || callback == null || _handlingImport) return;

    final workId = widget.model.workId;
    final generation = widget.model.generation;
    final originalSeasonKey = _selectedSeasonKey;
    final originalChapterKey = _selectedChapterKey;
    final originalScrollOffset = currentScrollOffset;
    final startPositionMs = _defaultStartPositionMs(chapter);

    setState(() {
      _handlingImport = true;
      _localNotice = null;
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
        _handlingImport = false;
      });
      return;
    }

    if (outcome == WorkSourceImportOutcome.succeeded) {
      final currentChapter = widget.model.chapterByKey(originalChapterKey);
      setState(() {
        _handlingImport = false;
        _localNotice = null;
      });
      if (currentChapter != null) {
        final selection = _resolveSelection(currentChapter);
        widget.onPlayChapter?.call(
          WorkPlayRequest(
            workId: workId,
            seasonKey:
                widget.model.seasonKeyOfChapter(currentChapter.chapterKey) ??
                originalSeasonKey,
            chapterKey: currentChapter.chapterKey,
            generation: generation,
            sourceId: selection != null && selection.explicit
                ? selection.source.sourceId
                : null,
            routeId: selection?.route.routeId,
            startPositionMs: startPositionMs,
            reason: WorkPlayReason.autoContinueAfterImport,
            scope: selection?.scope ?? WorkSourcePickScope.thisTime,
          ),
        );
      }
      return;
    }

    setState(() {
      _handlingImport = false;
      _selectedSeasonKey = originalSeasonKey;
      _selectedChapterKey = originalChapterKey;
      _localNotice = outcome == WorkSourceImportOutcome.cancelled
          ? '已取消添加播放来源，已返回原位置。'
          : '添加播放来源失败，已返回原位置。';
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_scrollController.hasClients) {
        final target = originalScrollOffset.clamp(
          0.0,
          _scrollController.position.maxScrollExtent,
        );
        _scrollController.jumpTo(target);
      }
      _emitIntent();
    });
  }

  String _chapterLeadingLabel(WorkChapterViewData chapter) {
    final mainCount = widget.model.allChapters
        .where((item) => item.kind == WorkChapterKind.main)
        .length;
    final singleMovie = widget.model.isMovie && mainCount <= 1;
    switch (chapter.kind) {
      case WorkChapterKind.recap:
        return '总';
      case WorkChapterKind.special:
        return '特';
      case WorkChapterKind.main:
        if (singleMovie) return '';
    }
    final number = chapter.episodeNumber;
    return number == null ? '--' : number.toString().padLeft(2, '0');
  }

  String _sourceSummary(WorkChapterViewData chapter) {
    final selection = _resolveSelection(chapter);
    if (selection != null) {
      return '来源：${selection.source.displayName} · ${selection.route.label}';
    }
    if (chapter.sources.isEmpty) return '暂无播放来源';
    if (_sourcesForMode(chapter).isEmpty) return '当前来源策略下无可用来源';
    return '当前来源暂不可用';
  }

  String _formatCount(int value) {
    if (value >= 10000) {
      return '${(value / 10000).toStringAsFixed(1)}万';
    }
    return '$value';
  }

  String _phaseProgressText(StreamPlayPhaseState phase) =>
      '${phase.label} · ${_phaseElapsedSeconds}s';

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final model = widget.model;
    final selectedSeason = _selectedSeason;
    final selectedChapter = _selectedChapter;
    final chapters =
        selectedSeason?.chapters ?? const <WorkChapterViewData>[];
    final activePhase = _activePlayPhaseForWork;

    return Material(
      key: _viewportKey,
      color: tokens.surfaceColor,
      child: Stack(
        children: <Widget>[
          SingleChildScrollView(
            key: const ValueKey<String>('work-detail-scroll'),
            controller: _scrollController,
            padding: const EdgeInsets.only(bottom: 48),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                _buildAtmosphericHeroSection(tokens, model),
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 8, 28, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      if (model.isLoading) ...<Widget>[
                        _buildLoadingCard(tokens, model),
                        const SizedBox(height: 14),
                      ],
                      if (model.failureMessage != null) ...<Widget>[
                        _buildFailureCard(tokens, model),
                        const SizedBox(height: 14),
                      ],
                      _buildMiddleControlBar(tokens, model),
                      const SizedBox(height: 14),
                      if (_sectionTab == _WorkDetailSectionTab.episodes) ...<Widget>[
                        if (model.seasons.isNotEmpty) ...<Widget>[
                          _buildSeasonSection(tokens, model, selectedSeason),
                          const SizedBox(height: 14),
                        ],
                        _buildChaptersSection(
                          tokens,
                          model,
                          chapters,
                          selectedChapter,
                          activePhase,
                        ),
                      ] else
                        _buildSecondaryTabPlaceholder(tokens, _sectionTab),
                      const SizedBox(height: 20),
                      _buildFooterToolsStrip(tokens, model, selectedChapter),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (activePhase != null)
            Positioned(
              left: 20,
              right: 20,
              bottom: 20,
              child: Center(
                child: _buildFloatingPlayPhaseCapsule(tokens, activePhase),
              ),
            ),
          if (model.challenge != null)
            Positioned.fill(
              child: _buildChallengeOverlay(tokens, model.challenge!),
            ),
        ],
      ),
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
          border: Border.all(
            color: tokens.accentColor.withValues(alpha: 0.55),
          ),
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
              child: CircularProgressIndicator(
                strokeWidth: 2,
                valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              '$epPrefix${_phaseProgressText(phase)}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (widget.onCancelPlayPhase != null) ...<Widget>[
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey<String>('work-detail-floating-cancel-phase'),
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

  Widget _buildAtmosphericHeroSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    final backdropUrl = model.subjectDetail?.coverUrl ?? model.posterUrl;
    final backdropFile = model.posterFile ?? model.fallbackThumbnailFile;

    return Stack(
      children: <Widget>[
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: 460,
          child: _AtmosphericBackdrop(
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
                        Expanded(
                          child: _buildHeroRightColumn(tokens, model),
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
                          Expanded(
                            child: _buildHeroRightColumn(tokens, model),
                          ),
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
              Icon(
                Icons.arrow_back_rounded,
                size: 16,
                color: Colors.white,
              ),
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
    final detail = model.subjectDetail;
    final collection = detail?.collection;
    final hasStats = collection != null &&
        (collection.collect > 0 ||
            collection.doing > 0 ||
            collection.wish > 0);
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
              child: _buildPoster(model, tokens),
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
          onPressed: _canContinue ? _handleContinue : null,
          icon: const Icon(Icons.play_arrow_rounded, size: 19),
          label: Text(
            _continueLabel,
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
                  child: _CollectionStatCell(
                    label: '看过',
                    value: _formatCount(collection.collect),
                  ),
                ),
                Container(
                  width: 1,
                  height: 22,
                  color: tokens.hairlineBorderColor,
                ),
                Expanded(
                  child: _CollectionStatCell(
                    label: '在看',
                    value: _formatCount(collection.doing),
                  ),
                ),
                Container(
                  width: 1,
                  height: 22,
                  color: tokens.hairlineBorderColor,
                ),
                Expanded(
                  child: _CollectionStatCell(
                    label: '想看',
                    value: _formatCount(collection.wish),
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
            _handleStartFromBeginning();
          case 'series_guide':
            widget.onOpenSeriesGuide?.call();
          case 'add_source':
            unawaited(_handleAddPlaySource());
        }
      },
      itemBuilder: (_) => <PopupMenuEntry<String>>[
        if (_canContinue)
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

    final synopsis = (detail != null && detail.summary.trim().isNotEmpty)
        ? detail.summary.trim()
        : model.subtitle.trim();
    final canExpandSynopsis = synopsis.length > 110 || synopsis.contains('\n');
    final topTags = detail?.tags.take(8).toList(growable: false) ??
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
        _resolveSelection(resumeChapter) != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          model.title,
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
            maxLines: _synopsisExpanded ? null : 3,
            overflow: _synopsisExpanded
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
              onTap: () =>
                  setState(() => _synopsisExpanded = !_synopsisExpanded),
              child: Text(
                _synopsisExpanded ? '收起简介' : '展开全部',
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
                    onPressed: canNearby ? _handleNearby : null,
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
                        rating.score > 0 ? rating.score.toStringAsFixed(1) : '--',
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
                    '${_formatCount(rating.total)} 人评分',
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
              if (hasCounts) ...<Widget>[
                const SizedBox(width: 26),
                Flexible(
                  child: SizedBox(
                    width: 256,
                    height: 58,
                    child: CustomPaint(
                      key: const ValueKey<String>(
                        'work-detail-rating-histogram',
                      ),
                      painter: _RatingDistributionPainter(
                        counts: rating.counts,
                        barColor: tokens.accentColor,
                      ),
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

  Widget _buildMiddleControlBar(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: tokens.hairlineBorderColor),
        ),
      ),
      child: Wrap(
        spacing: 12,
        runSpacing: 10,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final tab in _WorkDetailSectionTab.values) ...<Widget>[
                _buildSectionTabButton(tokens, tab),
                const SizedBox(width: 4),
              ],
            ],
          ),
          if (_sectionTab == _WorkDetailSectionTab.episodes)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                for (final mode in WorkSourceMode.values)
                  ChoiceChip(
                    key: ValueKey<String>('work-detail-mode-${mode.name}'),
                    label: Text(
                      mode.label,
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: model.sourceMode == mode,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    chipAnimationStyle: controlCenterChipAnimation(tokens),
                    selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                    checkmarkColor: tokens.accentColor,
                    onSelected: widget.onSourceModeChanged == null
                        ? null
                        : (_) => widget.onSourceModeChanged!(mode),
                  ),
                const SizedBox(width: 4),
                Container(
                  decoration: BoxDecoration(
                    color: tokens.insetSurfaceColor,
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                    border: Border.all(color: tokens.hairlineBorderColor),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      IconButton(
                        key: const ValueKey<String>('work-detail-view-grid'),
                        tooltip: '网格视图',
                        iconSize: 16,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 30,
                        ),
                        padding: EdgeInsets.zero,
                        color: _episodeGridView
                            ? tokens.accentSoftColor
                            : Colors.white54,
                        onPressed: () {
                          if (!_episodeGridView) {
                            setState(() => _episodeGridView = true);
                          }
                        },
                        icon: const Icon(Icons.grid_view_rounded),
                      ),
                      IconButton(
                        key: const ValueKey<String>('work-detail-view-list'),
                        tooltip: '列表视图',
                        iconSize: 16,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 30,
                        ),
                        padding: EdgeInsets.zero,
                        color: !_episodeGridView
                            ? tokens.accentSoftColor
                            : Colors.white54,
                        onPressed: () {
                          if (_episodeGridView) {
                            setState(() => _episodeGridView = false);
                          }
                        },
                        icon: const Icon(Icons.view_list_rounded),
                      ),
                    ],
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildSectionTabButton(
    VelaVisualTokens tokens,
    _WorkDetailSectionTab tab,
  ) {
    final active = _sectionTab == tab;
    return InkWell(
      key: ValueKey<String>('work-detail-tab-${tab.name}'),
      onTap: () {
        if (_sectionTab == tab) return;
        setState(() => _sectionTab = tab);
      },
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: active
              ? tokens.accentColor.withValues(alpha: 0.16)
              : Colors.transparent,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: active
                ? tokens.accentColor.withValues(alpha: 0.48)
                : Colors.transparent,
          ),
        ),
        child: Text(
          tab.label,
          style: TextStyle(
            color: active ? Colors.white : Colors.white60,
            fontSize: VelaTypographyTokens.body,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _buildSecondaryTabPlaceholder(
    VelaVisualTokens tokens,
    _WorkDetailSectionTab tab,
  ) {
    final message = switch (tab) {
      _WorkDetailSectionTab.episodes => '',
      _WorkDetailSectionTab.characters => '角色资料将在后续版本同步 Bangumi 角色条目。',
      _WorkDetailSectionTab.staff => '制作人员表将在后续版本同步 Bangumi 职员信息。',
      _WorkDetailSectionTab.relations => '关联系列信息可通过「系列与观看指南」查看或后续自动关联。',
    };
    return Container(
      key: ValueKey<String>('work-detail-tab-empty-${tab.name}'),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor.withValues(alpha: 0.72),
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.auto_awesome_outlined,
            size: 18,
            color: Colors.white.withValues(alpha: 0.45),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: controlCenterSecondaryText,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChallengeOverlay(
    VelaVisualTokens tokens,
    WorkChallengeViewData challenge,
  ) {
    return ColoredBox(
      color: Colors.black.withValues(alpha: 0.58),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            key: const ValueKey<String>('work-detail-challenge-dialog'),
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 14),
            decoration: BoxDecoration(
              color: tokens.surfaceColor,
              borderRadius: VelaVisualTokensFlutterX.dialogRadius,
              border: Border.all(color: tokens.hairlineBorderColor),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text(
                  '需要手动验证',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  challenge.message,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  '请点击下方按钮打开独立验证窗口，完成验证后将自动继续播放。',
                  style: controlCenterSecondaryText,
                ),
                const SizedBox(height: 16),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    TextButton(
                      key: const ValueKey<String>(
                        'work-detail-cancel-challenge',
                      ),
                      onPressed: widget.onCancelChallenge,
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      key: const ValueKey<String>(
                        'work-detail-open-challenge-window',
                      ),
                      onPressed: widget.onOpenChallengeWindow,
                      child: const Text('打开验证窗口'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingCard(VelaVisualTokens tokens, WorkDetailViewModel model) {
    return ControlCenterCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  model.loadingStageLabel ?? '正在加载…',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (widget.onCancelLoading != null)
                TextButton(
                  key: const ValueKey<String>('work-detail-cancel-loading'),
                  onPressed: widget.onCancelLoading,
                  child: const Text('取消加载'),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(3),
            child: LinearProgressIndicator(
              value: model.loadingProgress,
              minHeight: 4,
              backgroundColor: Colors.white12,
              valueColor: AlwaysStoppedAnimation<Color>(tokens.accentColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFailureCard(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
  ) {
    return Container(
      key: const ValueKey<String>('work-detail-failure'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: kControlCenterDanger.withValues(alpha: 0.10),
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(
          color: kControlCenterDanger.withValues(alpha: 0.38),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.error_outline_rounded,
            size: 16,
            color: kControlCenterDanger,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              model.failureMessage!,
              style: const TextStyle(
                color: Colors.white,
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ),
          if (widget.onRetryLoading != null)
            TextButton(
              key: const ValueKey<String>('work-detail-retry'),
              onPressed: widget.onRetryLoading,
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }

  Widget _buildPoster(WorkDetailViewModel model, VelaVisualTokens tokens) {
    final file = model.posterFile ?? model.fallbackThumbnailFile;
    final spec = model.gradientPlaceholder;
    final fallback = _posterFallback(spec, tokens);
    if (file != null) {
      return Image.file(
        file,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => fallback,
      );
    }
    final posterUrl = model.subjectDetail?.coverUrl?.trim().isNotEmpty == true
        ? model.subjectDetail!.coverUrl!.trim()
        : (model.posterUrl?.trim() ?? '');
    if (posterUrl.isNotEmpty) {
      return StreamCoverImage(
        url: posterUrl,
        cacheWidth: 480,
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        borderRadius: VelaVisualTokensFlutterX.posterRadius,
        placeholder: fallback,
      );
    }
    return fallback;
  }

  Widget _posterFallback(CoverGradientSpec? spec, VelaVisualTokens tokens) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: spec != null
              ? <Color>[Color(spec.startColorArgb), Color(spec.endColorArgb)]
              : <Color>[tokens.insetSurfaceColor, tokens.surfaceColor],
        ),
      ),
      child: const Center(
        child: Icon(Icons.movie_outlined, color: Colors.white24, size: 28),
      ),
    );
  }

  Widget _buildSeasonSection(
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
          ChoiceChip(
            key: ValueKey<String>('work-detail-season-${season.seasonKey}'),
            label: Text(season.label),
            selected: selectedSeason?.seasonKey == season.seasonKey,
            chipAnimationStyle: controlCenterChipAnimation(tokens),
            selectedColor: tokens.accentColor.withValues(alpha: 0.24),
            checkmarkColor: tokens.accentColor,
            onSelected: (_) => _selectSeason(season),
          ),
      ],
    );
  }

  Widget _buildChaptersSection(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
    List<WorkChapterViewData> chapters,
    WorkChapterViewData? selectedChapter,
    StreamPlayPhaseState? activePhase,
  ) {
    if (chapters.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.cardRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: const Text(
          '当前季度暂无可显示的章节。',
          style: controlCenterSecondaryText,
        ),
      );
    }

    if (!_episodeGridView) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          for (final chapter in chapters) ...<Widget>[
            _buildChapterListRow(
              tokens,
              chapter,
              selected: selectedChapter?.chapterKey == chapter.chapterKey,
              activePhase: activePhase?.chapterKey == chapter.chapterKey
                  ? activePhase
                  : null,
            ),
            const SizedBox(height: 4),
          ],
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final columns = width >= 1060
            ? 5
            : (width >= 780 ? 4 : (width >= 520 ? 3 : 2));
        const spacing = 10.0;
        final cardWidth = (width - spacing * (columns - 1)) / columns;
        return Wrap(
          spacing: spacing,
          runSpacing: spacing,
          children: <Widget>[
            for (final chapter in chapters)
              SizedBox(
                width: cardWidth,
                child: _buildChapterGridCard(
                  tokens,
                  chapter,
                  selected: selectedChapter?.chapterKey == chapter.chapterKey,
                  activePhase: activePhase?.chapterKey == chapter.chapterKey
                      ? activePhase
                      : null,
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildChapterGridCard(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = _chapterLeadingLabel(chapter);
    final summary = _sourceSummary(chapter);
    final isLoadingPhase = activePhase != null;
    final stillUrl = chapter.stillUrl?.trim();
    final hasRemoteStill = stillUrl != null && stillUrl.isNotEmpty;
    final localThumb = chapter.thumbnailFile;
    final hasStill = hasRemoteStill || localThumb != null;

    final isHovered = _hoveredChapterKey == chapter.chapterKey;
    final Widget card;
    if (hasStill) {
      card = MouseRegion(
        onEnter: (_) => setState(() => _hoveredChapterKey = chapter.chapterKey),
        onExit: (_) {
          if (_hoveredChapterKey == chapter.chapterKey) {
            setState(() => _hoveredChapterKey = null);
          }
        },
        child: GestureDetector(
          key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
          behavior: HitTestBehavior.opaque,
          onTap: isLoadingPhase
              ? () => widget.onCancelPlayPhase?.call()
              : () => _tapChapter(chapter),
          onSecondaryTapUp: (_) => unawaited(_openSourcePicker(chapter)),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: Container(
              decoration: BoxDecoration(
                color: tokens.insetSurfaceColor,
                borderRadius: VelaVisualTokensFlutterX.cardRadius,
                border: Border.all(
                  color: isLoadingPhase
                      ? tokens.accentColor
                      : (selected
                            ? tokens.accentColor.withValues(alpha: 0.72)
                            : (isHovered
                                  ? Colors.white.withValues(alpha: 0.24)
                                  : tokens.hairlineBorderColor)),
                  width: isLoadingPhase || selected ? 1.4 : 1.0,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  if (hasRemoteStill)
                    StreamCoverImage(
                      key: ValueKey<String>(
                        'work-detail-chapter-still-${chapter.chapterKey}',
                      ),
                      url: stillUrl,
                      fit: BoxFit.cover,
                      borderRadius: BorderRadius.zero,
                      placeholder: localThumb != null
                          ? Image.file(
                              localThumb,
                              fit: BoxFit.cover,
                              cacheWidth: 400,
                              gaplessPlayback: true,
                              errorBuilder: (_, _, _) =>
                                  ColoredBox(color: tokens.insetSurfaceColor),
                            )
                          : ColoredBox(color: tokens.insetSurfaceColor),
                    )
                  else if (localThumb != null)
                    Image.file(
                      localThumb,
                      key: ValueKey<String>(
                        'work-detail-chapter-still-${chapter.chapterKey}',
                      ),
                      fit: BoxFit.cover,
                      cacheWidth: 400,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) =>
                          ColoredBox(color: tokens.insetSurfaceColor),
                    ),
                  const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: <Color>[
                          Color(0x00000000),
                          Color(0x00000000),
                          Color(0xD90A0B0F),
                        ],
                        stops: <double>[0.0, 0.52, 1.0],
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
                          _WorkTag(label: chapter.kind.label),
                        if (chapter.isCurrent) ...<Widget>[
                          if (chapter.kind != WorkChapterKind.main)
                            const SizedBox(width: 6),
                          _WorkTag(label: '当前', color: tokens.accentSoftColor),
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
                          duration: tokens.effectiveDuration(
                            const Duration(milliseconds: 120),
                          ),
                          opacity: isHovered ? 1.0 : 0.0,
                          alwaysIncludeSemantics: true,
                          child: IgnorePointer(
                            ignoring: !isHovered,
                            child: IconButton(
                              key: ValueKey<String>(
                                'work-detail-chapter-more-${chapter.chapterKey}',
                              ),
                              tooltip: '选择来源与线路',
                              iconSize: 16,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              onPressed: () =>
                                  unawaited(_openSourcePicker(chapter)),
                              icon: const Icon(
                                Icons.more_horiz_rounded,
                                color: Colors.white,
                              ),
                            ),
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
                                      ? tokens.accentColor.withValues(alpha: 0.90)
                                      : const Color(0xB80A0B0F),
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
                                        ? tokens.onAccentColor
                                        : Colors.white,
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
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: VelaTypographyTokens.label,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (chapter.durationLabel != null &&
                                chapter.durationLabel!.trim().isNotEmpty) ...<Widget>[
                              const SizedBox(width: 6),
                              Text(
                                chapter.durationLabel!.trim(),
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (isLoadingPhase) ...<Widget>[
                          const SizedBox(height: 4),
                          Row(
                            key: ValueKey<String>(
                              'work-detail-play-phase-${chapter.chapterKey}',
                            ),
                            children: <Widget>[
                              SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    tokens.accentColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  _phaseProgressText(activePhase),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: tokens.accentSoftColor,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const Text(
                                '取消',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 10.5,
                                ),
                              ),
                            ],
                          ),
                        ],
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
                            backgroundColor: Colors.white24,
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
    } else {
      card = GestureDetector(
        key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
        behavior: HitTestBehavior.opaque,
        onTap: isLoadingPhase
            ? () => widget.onCancelPlayPhase?.call()
            : () => _tapChapter(chapter),
        onSecondaryTapUp: (_) => unawaited(_openSourcePicker(chapter)),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
          decoration: BoxDecoration(
            color: isLoadingPhase
                ? tokens.accentColor.withValues(alpha: 0.18)
                : (selected
                      ? tokens.accentColor.withValues(alpha: 0.13)
                      : tokens.insetSurfaceColor),
            borderRadius: VelaVisualTokensFlutterX.cardRadius,
            border: Border.all(
              color: isLoadingPhase
                  ? tokens.accentColor
                  : (selected
                        ? tokens.accentColor.withValues(alpha: 0.55)
                        : tokens.hairlineBorderColor),
              width: isLoadingPhase ? 1.4 : 1.0,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                children: <Widget>[
                  if (leading.isNotEmpty)
                    Text(
                      leading,
                      key: ValueKey<String>(
                        'work-detail-chapter-number-${chapter.chapterKey}',
                      ),
                      style: TextStyle(
                        color: isLoadingPhase || selected
                            ? tokens.accentSoftColor
                            : Colors.white70,
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  if (chapter.kind != WorkChapterKind.main) ...<Widget>[
                    const SizedBox(width: 6),
                    _WorkTag(label: chapter.kind.label),
                  ],
                  if (chapter.isCurrent) ...<Widget>[
                    const SizedBox(width: 6),
                    _WorkTag(label: '当前', color: tokens.accentSoftColor),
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
                  IconButton(
                    key: ValueKey<String>(
                      'work-detail-chapter-more-${chapter.chapterKey}',
                    ),
                    tooltip: '选择来源与线路',
                    iconSize: 16,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 26,
                      minHeight: 26,
                    ),
                    onPressed: () => unawaited(_openSourcePicker(chapter)),
                    icon: const Icon(
                      Icons.more_horiz_rounded,
                      color: Colors.white54,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                chapter.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected || isLoadingPhase
                      ? Colors.white
                      : Colors.white.withValues(alpha: 0.9),
                  fontSize: VelaTypographyTokens.body,
                  fontWeight: selected || isLoadingPhase
                      ? FontWeight.w700
                      : FontWeight.w500,
                ),
              ),
              const SizedBox(height: 6),
              if (isLoadingPhase)
                Row(
                  key: ValueKey<String>(
                    'work-detail-play-phase-${chapter.chapterKey}',
                  ),
                  children: <Widget>[
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          tokens.accentColor,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        _phaseProgressText(activePhase),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: tokens.accentSoftColor,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const Text(
                      '取消',
                      style: TextStyle(
                        color: Colors.white60,
                        fontSize: 10.5,
                      ),
                    ),
                  ],
                )
              else
                Text(
                  summary,
                  key: ValueKey<String>(
                    'work-detail-source-summary-${chapter.chapterKey}',
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white54,
                    fontSize: 11,
                  ),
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
                    backgroundColor: Colors.white12,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      tokens.accentColor,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    if (isLoadingPhase) {
      return KeyedSubtree(key: _activePhaseCardKey, child: card);
    }
    return card;
  }

  Widget _buildChapterListRow(
    VelaVisualTokens tokens,
    WorkChapterViewData chapter, {
    required bool selected,
    StreamPlayPhaseState? activePhase,
  }) {
    final progress = chapter.progress?.clamp(0.0, 1.0);
    final leading = _chapterLeadingLabel(chapter);
    final summary = _sourceSummary(chapter);
    final isLoadingPhase = activePhase != null;

    final row = GestureDetector(
      key: ValueKey<String>('work-detail-chapter-${chapter.chapterKey}'),
      behavior: HitTestBehavior.opaque,
      onTap: isLoadingPhase
          ? () => widget.onCancelPlayPhase?.call()
          : () => _tapChapter(chapter),
      onSecondaryTapUp: (_) => unawaited(_openSourcePicker(chapter)),
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        decoration: BoxDecoration(
          color: isLoadingPhase
              ? tokens.accentColor.withValues(alpha: 0.16)
              : (selected
                    ? tokens.accentColor.withValues(alpha: 0.11)
                    : Colors.white.withValues(alpha: 0.025)),
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: isLoadingPhase
              ? Border.all(color: tokens.accentColor, width: 1.3)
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
                            ? tokens.accentSoftColor
                            : Colors.white54,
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
                                color: selected || isLoadingPhase
                                    ? Colors.white
                                    : Colors.white.withValues(alpha: 0.9),
                                fontSize: VelaTypographyTokens.body,
                                fontWeight: selected || isLoadingPhase
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          if (chapter.kind != WorkChapterKind.main) ...<Widget>[
                            const SizedBox(width: 6),
                            _WorkTag(label: chapter.kind.label),
                          ],
                          if (chapter.isCurrent) ...<Widget>[
                            const SizedBox(width: 4),
                            _WorkTag(
                              label: '当前',
                              color: tokens.accentSoftColor,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 3),
                      if (isLoadingPhase)
                        Row(
                          key: ValueKey<String>(
                            'work-detail-play-phase-${chapter.chapterKey}',
                          ),
                          children: <Widget>[
                            SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(
                                strokeWidth: 1.8,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  tokens.accentColor,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              '${_phaseProgressText(activePhase)} · 点击取消',
                              style: TextStyle(
                                color: tokens.accentSoftColor,
                                fontSize: VelaTypographyTokens.caption,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        )
                      else
                        Text(
                          summary,
                          key: ValueKey<String>(
                            'work-detail-source-summary-${chapter.chapterKey}',
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white54,
                            fontSize: VelaTypographyTokens.caption,
                          ),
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
                      color: tokens.accentColor,
                    ),
                  ),
                if (chapter.durationLabel != null)
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: Text(
                      chapter.durationLabel!,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: VelaTypographyTokens.caption,
                      ),
                    ),
                  ),
                IconButton(
                  key: ValueKey<String>(
                    'work-detail-chapter-more-${chapter.chapterKey}',
                  ),
                  tooltip: '选择来源与线路',
                  iconSize: 18,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  onPressed: () => unawaited(_openSourcePicker(chapter)),
                  icon: const Icon(
                    Icons.more_horiz_rounded,
                    color: Colors.white60,
                  ),
                ),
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
                  backgroundColor: Colors.white12,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    tokens.accentColor,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (isLoadingPhase) {
      return KeyedSubtree(key: _activePhaseCardKey, child: row);
    }
    return row;
  }

  Widget _buildFooterToolsStrip(
    VelaVisualTokens tokens,
    WorkDetailViewModel model,
    WorkChapterViewData? chapter,
  ) {
    final canAdd =
        chapter != null &&
        widget.onAddPlaySource != null &&
        !_handlingImport;
    final hasPlayable = chapter == null
        ? false
        : _resolveSelection(chapter) != null;
    final addLabel = _handlingImport ? '正在添加…' : '添加播放来源';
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
              if (_canContinue)
                OutlinedButton.icon(
                  key: const ValueKey<String>('work-detail-start-over'),
                  style: _smallOutlinedStyle(tokens),
                  onPressed: _handleStartFromBeginning,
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
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.accentSoftColor,
                  side: BorderSide(
                    color: tokens.accentColor.withValues(alpha: 0.55),
                  ),
                  minimumSize: const Size(0, 30),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: canAdd ? () => unawaited(_handleAddPlaySource()) : null,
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
            const Text(
              '当前集暂无播放来源，可添加来源后继续播放。',
              style: controlCenterSecondaryText,
            ),
          ],
          if (_localNotice != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              _localNotice!,
              key: const ValueKey<String>('work-detail-import-notice'),
              style: const TextStyle(
                color: kControlCenterWarning,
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
        foregroundColor: Colors.white70,
        side: BorderSide(color: tokens.hairlineBorderColor),
        minimumSize: const Size(0, 30),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
        ),
      );
}

class _CollectionStatCell extends StatelessWidget {
  const _CollectionStatCell({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          style: const TextStyle(
            color: Colors.white54,
            fontSize: 10.5,
          ),
        ),
      ],
    );
  }
}

/// Zero-BackdropFilter soft-focus atmospheric header using a downsampled
/// [ResizeImage] (`width: 64`, [FilterQuality.medium]) under a multi-stop dark
/// scrim so Plan B transparency and idle GPU budgets remain untouched.
class _AtmosphericBackdrop extends StatefulWidget {
  const _AtmosphericBackdrop({
    required this.file,
    required this.url,
    required this.gradientPlaceholder,
    required this.surfaceColor,
    required this.insetSurfaceColor,
  });

  final File? file;
  final String? url;
  final CoverGradientSpec? gradientPlaceholder;
  final Color surfaceColor;
  final Color insetSurfaceColor;

  @override
  State<_AtmosphericBackdrop> createState() => _AtmosphericBackdropState();
}

class _AtmosphericBackdropState extends State<_AtmosphericBackdrop> {
  File? _resolvedFile;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant _AtmosphericBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file?.path != widget.file?.path ||
        oldWidget.url != widget.url) {
      _syncSource();
    }
  }

  void _syncSource() {
    final generation = ++_generation;
    if (widget.file != null) {
      _resolvedFile = widget.file;
      return;
    }
    final rawUrl = widget.url?.trim() ?? '';
    if (rawUrl.isEmpty) {
      _resolvedFile = null;
      return;
    }
    final cache = StreamCoverCache.instance;
    final hit = cache.peek(rawUrl);
    _resolvedFile = hit;
    if (hit != null) return;
    unawaited(
      cache.resolve(rawUrl).then((file) {
        if (!mounted || generation != _generation || file == null) return;
        setState(() => _resolvedFile = file);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final file = _resolvedFile;
    final spec = widget.gradientPlaceholder;
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          if (file != null)
            Opacity(
              opacity: 0.50,
              child: ImageFiltered(
                imageFilter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                child: Image(
                  image: ResizeImage(FileImage(file), width: 240),
                  fit: BoxFit.cover,
                  alignment: const Alignment(0, -0.25),
                  filterQuality: FilterQuality.medium,
                  gaplessPlayback: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            )
          else
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: spec != null
                      ? <Color>[
                          Color(spec.startColorArgb).withValues(alpha: 0.46),
                          Color(spec.endColorArgb).withValues(alpha: 0.26),
                        ]
                      : <Color>[
                          widget.insetSurfaceColor,
                          widget.surfaceColor,
                        ],
                ),
              ),
            ),
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: const <double>[0.0, 0.58, 1.0],
                colors: <Color>[
                  widget.surfaceColor.withValues(alpha: 0.36),
                  widget.surfaceColor.withValues(alpha: 0.78),
                  widget.surfaceColor,
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _RatingDistributionPainter extends CustomPainter {
  const _RatingDistributionPainter({
    required this.counts,
    required this.barColor,
  });

  final Map<int, int> counts;
  final Color barColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    const buckets = 10;
    final slotWidth = size.width / buckets;
    if (slotWidth <= 2) return;
    final barWidth = math.min(11.0, slotWidth * 0.46).clamp(4.0, 12.0);

    var maxCount = 0;
    for (var i = 1; i <= buckets; i++) {
      final count = counts[i] ?? 0;
      if (count > maxCount) maxCount = count;
    }
    if (maxCount <= 0) return;

    const labelAreaHeight = 14.0;
    final chartHeight = math.max(8.0, size.height - labelAreaHeight);

    for (var i = 1; i <= buckets; i++) {
      final index = i - 1;
      final slotLeft = index * slotWidth;
      final barLeft = slotLeft + (slotWidth - barWidth) / 2;
      final count = counts[i] ?? 0;
      final ratio = count / maxCount;
      final isPeak = count == maxCount && count > 0;
      final barHeight = count > 0 ? math.max(3.5, chartHeight * ratio) : 2.5;

      final fillPaint = Paint()
        ..color = isPeak
            ? barColor
            : (count > 0
                  ? Color.lerp(
                      Colors.white.withValues(alpha: 0.24),
                      barColor.withValues(alpha: 0.54),
                      ratio,
                    )!
                  : Colors.white.withValues(alpha: 0.10));
      final fillRect = RRect.fromRectAndCorners(
        Rect.fromLTWH(barLeft, chartHeight - barHeight, barWidth, barHeight),
        topLeft: const Radius.circular(4),
        topRight: const Radius.circular(4),
      );
      canvas.drawRRect(fillRect, fillPaint);

      final tp = TextPainter(
        text: TextSpan(
          text: '$i',
          style: TextStyle(
            color: isPeak ? Colors.white70 : Colors.white38,
            fontSize: 9.5,
            fontWeight: isPeak ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
        canvas,
        Offset(slotLeft + (slotWidth - tp.width) / 2, chartHeight + 2),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _RatingDistributionPainter oldDelegate) =>
      oldDelegate.barColor != barColor || oldDelegate.counts != counts;
}

class _WorkTag extends StatelessWidget {
  const _WorkTag({required this.label, this.color});

  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color == null
            ? const Color(0x14FFFFFF)
            : color!.withValues(alpha: 0.14),
        borderRadius: VelaVisualTokensFlutterX.badgeRadius,
        border: Border.all(
          color: color == null
              ? const Color(0x26FFFFFF)
              : color!.withValues(alpha: 0.5),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Text(
          label,
          style: TextStyle(
            color: color ?? Colors.white70,
            fontSize: 10,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _ResolvedSelection {
  const _ResolvedSelection(
    this.source,
    this.route,
    this.scope, {
    required this.explicit,
  });

  final WorkPlaySourceViewData source;
  final WorkPlayRouteViewData route;
  final WorkSourcePickScope scope;
  final bool explicit;
}

class _SourcePickerResult {
  const _SourcePickerResult({
    this.sourceId,
    this.routeId,
    this.scope = WorkSourcePickScope.thisTime,
    this.addSource = false,
  });

  final String? sourceId;
  final String? routeId;
  final WorkSourcePickScope scope;
  final bool addSource;
}

class _SourcePickerDialog extends StatefulWidget {
  const _SourcePickerDialog({
    required this.chapter,
    required this.sources,
    this.initialSourceId,
    this.initialRouteId,
    this.initialScope = WorkSourcePickScope.thisTime,
  });

  final WorkChapterViewData chapter;
  final List<WorkPlaySourceViewData> sources;
  final String? initialSourceId;
  final String? initialRouteId;
  final WorkSourcePickScope initialScope;

  @override
  State<_SourcePickerDialog> createState() => _SourcePickerDialogState();
}

class _SourcePickerDialogState extends State<_SourcePickerDialog> {
  String? _sourceId;
  String _routeId = '';
  WorkSourcePickScope _scope = WorkSourcePickScope.thisTime;

  bool _sourceUsable(WorkPlaySourceViewData source) =>
      source.isPlayable &&
      source.effectiveRoutes.any((route) => route.available);

  WorkPlaySourceViewData? get _selectedSource {
    for (final source in widget.sources) {
      if (source.sourceId == _sourceId) return source;
    }
    return null;
  }

  List<WorkPlayRouteViewData> get _routes =>
      _selectedSource?.effectiveRoutes ??
      const <WorkPlayRouteViewData>[];

  bool get _canConfirm {
    final source = _selectedSource;
    if (source == null || !source.isPlayable) return false;
    final route = _routes
        .where((item) => item.routeId == _routeId && item.available)
        .firstOrNull;
    return route != null;
  }

  @override
  void initState() {
    super.initState();
    _scope = widget.initialScope;
    final usable = widget.sources.where(_sourceUsable).toList(growable: false);
    final initial =
        usable
            .where((source) => source.sourceId == widget.initialSourceId)
            .firstOrNull ??
        usable.firstOrNull;
    _sourceId = initial?.sourceId;
    if (initial != null) {
      final routes = initial.effectiveRoutes;
      final route =
          routes
              .where(
                (item) =>
                    item.routeId == widget.initialRouteId && item.available,
              )
              .firstOrNull ??
          routes.where((item) => item.available).firstOrNull;
      _routeId = route?.routeId ?? '';
    }
  }

  void _chooseSource(WorkPlaySourceViewData source) {
    if (!_sourceUsable(source)) return;
    setState(() {
      _sourceId = source.sourceId;
      final route = source.effectiveRoutes
          .where((item) => item.available)
          .firstOrNull;
      _routeId = route?.routeId ?? '';
    });
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    return AlertDialog(
      key: const ValueKey<String>('work-detail-source-dialog'),
      backgroundColor: tokens.surfaceColor,
      shape: RoundedRectangleBorder(
        borderRadius: VelaVisualTokensFlutterX.dialogRadius,
        side: BorderSide(color: tokens.hairlineBorderColor),
      ),
      title: const Text(
        '选择来源与线路',
        style: TextStyle(
          color: Colors.white,
          fontSize: VelaTypographyTokens.display,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: SizedBox(
        width: 420,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 460),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  '章节：${widget.chapter.displayTitle}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: VelaTypographyTokens.label,
                  ),
                ),
                const SizedBox(height: 10),
                if (widget.sources.isEmpty)
                  const Text(
                    '当前没有符合来源策略的可用来源',
                    style: controlCenterSecondaryText,
                  )
                else ...<Widget>[
                  const Text(
                    '来源',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final source in widget.sources) ...<Widget>[
                    _buildSourceTile(tokens, source),
                    const SizedBox(height: 6),
                  ],
                  const SizedBox(height: 6),
                  const Text(
                    '线路',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (_selectedSource == null)
                    const Text(
                      '请选择可用来源',
                      style: controlCenterSecondaryText,
                    )
                  else
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final route in _routes)
                          ChoiceChip(
                            key: ValueKey<String>(
                              'work-detail-route-option-${route.routeId}',
                            ),
                            label: Text(route.displayLabel),
                            selected: _routeId == route.routeId,
                            chipAnimationStyle: controlCenterChipAnimation(
                              tokens,
                            ),
                            selectedColor: tokens.accentColor.withValues(
                              alpha: 0.24,
                            ),
                            checkmarkColor: tokens.accentColor,
                            onSelected: route.available
                                ? (_) => setState(() => _routeId = route.routeId)
                                : null,
                          ),
                      ],
                    ),
                  const SizedBox(height: 12),
                  const Text(
                    '应用范围',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: VelaTypographyTokens.label,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      ChoiceChip(
                        key: const ValueKey<String>(
                          'work-detail-scope-thisTime',
                        ),
                        label: Text(WorkSourcePickScope.thisTime.label),
                        selected: _scope == WorkSourcePickScope.thisTime,
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
                        selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => setState(
                          () => _scope = WorkSourcePickScope.thisTime,
                        ),
                      ),
                      ChoiceChip(
                        key: const ValueKey<String>(
                          'work-detail-scope-workPreference',
                        ),
                        label: Text(WorkSourcePickScope.workPreference.label),
                        selected: _scope == WorkSourcePickScope.workPreference,
                        chipAnimationStyle: controlCenterChipAnimation(tokens),
                        selectedColor: tokens.accentColor.withValues(alpha: 0.24),
                        checkmarkColor: tokens.accentColor,
                        onSelected: (_) => setState(
                          () => _scope = WorkSourcePickScope.workPreference,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: <Widget>[
        if (widget.sources.isEmpty)
          TextButton(
            key: const ValueKey<String>('work-detail-dialog-add-source'),
            onPressed: () => Navigator.of(
              context,
            ).pop(const _SourcePickerResult(addSource: true)),
            child: const Text('添加播放来源'),
          ),
        TextButton(
          key: const ValueKey<String>('work-detail-source-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey<String>('work-detail-source-confirm'),
          style: FilledButton.styleFrom(
            backgroundColor: tokens.accentColor,
            foregroundColor: tokens.onAccentColor,
            shape: const RoundedRectangleBorder(
              borderRadius: VelaVisualTokensFlutterX.controlRadius,
            ),
          ),
          onPressed: _canConfirm
              ? () => Navigator.of(context).pop(
                  _SourcePickerResult(
                    sourceId: _sourceId,
                    routeId: _routeId,
                    scope: _scope,
                  ),
                )
              : null,
          child: const Text('应用来源'),
        ),
      ],
    );
  }

  Widget _buildSourceTile(
    VelaVisualTokens tokens,
    WorkPlaySourceViewData source,
  ) {
    final usable = _sourceUsable(source);
    final selected = _sourceId == source.sourceId;
    final details = <String>[
      if (source.detailLabel != null && source.detailLabel!.trim().isNotEmpty)
        source.detailLabel!.trim(),
      source.isLocal ? '本地' : '在线',
      source.availabilityLabel,
    ];
    return InkWell(
      key: ValueKey<String>('work-detail-source-option-${source.sourceId}'),
      borderRadius: VelaVisualTokensFlutterX.controlRadius,
      onTap: usable ? () => _chooseSource(source) : null,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? tokens.accentColor.withValues(alpha: 0.14)
              : tokens.insetSurfaceColor,
          borderRadius: VelaVisualTokensFlutterX.controlRadius,
          border: Border.all(
            color: selected ? tokens.accentColor : tokens.hairlineBorderColor,
          ),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_unchecked_rounded,
              size: 16,
              color: selected ? tokens.accentColor : Colors.white54,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    source.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: usable ? Colors.white : Colors.white38,
                      fontSize: VelaTypographyTokens.body,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    details.join(' · '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: usable ? Colors.white60 : Colors.white38,
                      fontSize: VelaTypographyTokens.caption,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
