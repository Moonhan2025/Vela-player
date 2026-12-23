import 'dart:collection';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi_search_client.dart';
import '../../../media/local_library/library_cover_resolver.dart';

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

// Only lists frozen here are safe to share across all catalogue rows.
final class _ChapterSources
    extends UnmodifiableListView<WorkPlaySourceViewData> {
  _ChapterSources(List<WorkPlaySourceViewData> values)
    : super(List<WorkPlaySourceViewData>.of(values, growable: false));
}

@immutable
class WorkChapterViewData {
  WorkChapterViewData({
    required this.chapterKey,
    required this.title,
    this.episodeNumber,
    this.catalogComplete = false,
    this.year,
    this.originalTitle,
    this.seasonNumber,
    this.absoluteEpisodeNumber,
    this.resumePreferredRuleId,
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
  }) : sources = freezeSources(sources);

  static List<WorkPlaySourceViewData> freezeSources(
    List<WorkPlaySourceViewData> values,
  ) => values.isEmpty
      ? const []
      : values is _ChapterSources
      ? values
      : _ChapterSources(values);

  final String chapterKey;
  final String title;
  final int? episodeNumber;
  final bool catalogComplete;
  final String? year;
  final String? originalTitle;
  final int? seasonNumber;
  final int? absoluteEpisodeNumber;
  final String? resumePreferredRuleId;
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

  WorkChapterViewData copyWith({
    String? stillUrl,
    String? durationLabel,
    double? progress,
    bool? completed,
    bool? isCurrent,
    String? preferredSourceId,
    String? preferredRouteId,
    String? resumePreferredRuleId,
    List<WorkPlaySourceViewData>? sources,
  }) => WorkChapterViewData(
    chapterKey: chapterKey,
    title: title,
    episodeNumber: episodeNumber,
    catalogComplete: catalogComplete,
    year: year,
    originalTitle: originalTitle,
    seasonNumber: seasonNumber,
    absoluteEpisodeNumber: absoluteEpisodeNumber,
    seasonEpisodeNumber: seasonEpisodeNumber,
    kind: kind,
    durationLabel: durationLabel ?? this.durationLabel,
    stillUrl: stillUrl ?? this.stillUrl,
    thumbnailFile: thumbnailFile,
    progress: progress ?? this.progress,
    completed: completed ?? this.completed,
    isCurrent: isCurrent ?? this.isCurrent,
    preferredSourceId: preferredSourceId ?? this.preferredSourceId,
    preferredRouteId: preferredRouteId ?? this.preferredRouteId,
    resumePreferredRuleId: resumePreferredRuleId ?? this.resumePreferredRuleId,
    sources: sources ?? this.sources,
  );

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
  final Map<String, List<BangumiSubjectCandidate>> relatedGroups;
  final bool relatedLoading;
  final bool relatedFailed;

  WorkDetailViewModel({
    this.relatedGroups = const {},
    this.relatedLoading = false,
    this.relatedFailed = false,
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
    this.networkScope,
    this.isLoading = false,
    this.loadingStageLabel,
    this.loadingProgress,
    this.failureMessage,
    this.correction = const WorkCorrectionViewData(),
    this.challenge,
    this.subjectDetail,
  }) : metadata = List.unmodifiable(metadata),
       seasons = List.unmodifiable(seasons) {
    var count = 0;
    String? currentKey;
    for (final season in this.seasons) {
      _seasons.putIfAbsent(season.seasonKey, () => season);
      for (final (index, chapter) in season.chapters.indexed) {
        _locations.putIfAbsent(chapter.chapterKey, () => (season, index));
        if (chapter.isCurrent) currentKey ??= chapter.chapterKey;
        if (chapter.kind != WorkChapterKind.main) continue;
        count++;
        final number = chapter.episodeNumber;
        if (number != null) {
          _mainByNumber.putIfAbsent((season.seasonKey, number), () => chapter);
        }
      }
    }
    mainEpisodeCount = count;
    currentChapterKey = currentKey;
  }

  final _locations = <String, (WorkSeasonViewData, int)>{};
  final _seasons = <String, WorkSeasonViewData>{};
  final _mainByNumber = <(String, int), WorkChapterViewData>{};
  late final int mainEpisodeCount;
  late final String? currentChapterKey;
  bool get isSingleMovie => isMovie && mainEpisodeCount <= 1;
  WorkChapterViewData? mainEpisode(String seasonKey, int number) =>
      _mainByNumber[(seasonKey, number)];
  int? chapterIndex(String? key) => _locations[key]?.$2;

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
  final BangumiDiscoveryScope? networkScope;
  final bool isLoading;
  final String? loadingStageLabel;
  final double? loadingProgress;
  final String? failureMessage;
  final WorkCorrectionViewData correction;
  final WorkChallengeViewData? challenge;
  final BangumiSubjectDetail? subjectDetail;

  WorkDetailViewModel withSeasons(List<WorkSeasonViewData> seasons, {BangumiDiscoveryScope? scope}) =>
      WorkDetailViewModel(
        relatedGroups: relatedGroups,
        relatedLoading: relatedLoading,
        relatedFailed: relatedFailed,
        workId: workId,
        title: title,
        originalTitle: originalTitle,
        subtitle: subtitle,
        metadata: metadata,
        posterFile: posterFile,
        fallbackThumbnailFile: fallbackThumbnailFile,
        posterUrl: posterUrl,
        gradientPlaceholder: gradientPlaceholder,
        isFavorite: isFavorite,
        sourceMode: sourceMode,
        seasons: seasons,
        selectedSeasonKey: selectedSeasonKey,
        selectedChapterKey: selectedChapterKey,
        initialScrollOffset: initialScrollOffset,
        resume: resume,
        isMovie: isMovie,
        generation: generation,
        networkScope: scope ?? networkScope,
        isLoading: isLoading,
        loadingStageLabel: loadingStageLabel,
        loadingProgress: loadingProgress,
        failureMessage: failureMessage,
        correction: correction,
        challenge: challenge,
        subjectDetail: subjectDetail,
      );

  Iterable<WorkChapterViewData> get allChapters =>
      seasons.expand((season) => season.chapters);

  WorkSeasonViewData? seasonByKey(String? key) => _seasons[key];

  WorkChapterViewData? chapterByKey(String? key) {
    final location = _locations[key];
    return location == null ? null : location.$1.chapters[location.$2];
  }

  String? seasonKeyOfChapter(String? chapterKey) =>
      _locations[chapterKey]?.$1.seasonKey;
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
