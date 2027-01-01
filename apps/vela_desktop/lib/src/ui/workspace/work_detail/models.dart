import 'dart:io';

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../../media/bangumi/index.dart';
import '../../../app/playback_orchestrator/index.dart';

export '../../../app/playback_orchestrator/index.dart'
    show WorkChapterKind, WorkPlayRouteViewData, WorkPlaySourceViewData, WorkChapterViewData, formatWorkTime;

enum WorkSourceMode {
  localFirst('本地优先'),
  localOnly('仅本地'),
  onlineOnly('仅在线');

  const WorkSourceMode(this.label);
  final String label;
}

enum WorkSourcePickScope {
  thisTime('仅本次'),
  workPreference('作品偏好');

  const WorkSourcePickScope(this.label);
  final String label;
}

enum WorkSourceImportOutcome {
  /// Only the explicit continue action is allowed to request playback.
  succeeded(null),
  saved('已保存播放来源，已返回原位置。'),
  returned('已返回原位置。'),
  failed('添加播放来源失败，已返回原位置。'),
  cancelled('已取消添加播放来源，已返回原位置。');

  const WorkSourceImportOutcome(this.notice);
  final String? notice;
}

enum WorkPlayReason {
  chapterTap,
  continueWatching,
  explicitNearby,
  startFromBeginning,
  autoContinueAfterImport,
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
