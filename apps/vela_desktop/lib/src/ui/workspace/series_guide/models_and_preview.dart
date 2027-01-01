import 'dart:io';

// ignore: deprecated_member_use
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show immutable;
import 'package:vela_core/vela_core.dart';

import '../../../app/playback_orchestrator/index.dart' as playback;
import '../../../media/bangumi/index.dart';

// Keep the original binding import usable without re-exporting the orchestrator.
typedef SeriesGuideConfirmedWork = playback.SeriesGuideConfirmedWork;
typedef SeriesGuideManualState = playback.SeriesGuideManualState;
typedef SeriesGuideSqliteRepositoryAdapter = playback.SeriesGuideSqliteRepositoryAdapter;

typedef SeriesGuideJsonFilePicker = Future<String?> Function();
typedef SeriesGuideConfirmedLibraryLoader =
    Future<List<SeriesGuideConfirmedWork>> Function();
typedef SeriesGuideFavoriteLoader =
    Future<Map<SeriesGuideScope, bool>> Function();
typedef SeriesGuideProgressLoader =
    Future<SeriesGuideProgress> Function(SeriesGuideScope scope);
typedef SeriesGuideLastPositionLoader =
    Future<SeriesGuidePosition?> Function(SeriesGuideScope scope);
typedef SeriesGuideFavoritePersister =
    Future<bool> Function(SeriesGuideScope scope, bool favorite);
typedef SeriesGuideProgressPersister =
    Future<bool> Function(SeriesGuideScope scope, SeriesGuideProgress progress);
typedef SeriesGuideLastPositionPersister =
    Future<bool> Function(SeriesGuideScope scope, SeriesGuidePosition position);
typedef SeriesGuideManualLoader =
    Future<SeriesGuideManualState> Function(SeriesGuideScope scope);
typedef SeriesGuideManualPersister =
    Future<bool> Function(SeriesGuideScope scope, SeriesGuideManualState state);
typedef SeriesGuideChapterOpenCallback =
    Future<void> Function(SeriesGuideChapterOpenRequest request);
typedef SeriesGuideWorkOpenCallback =
    Future<void> Function(String localWorkId);
typedef SeriesGuideDocumentAcceptedCallback =
    Future<void> Function(
      SeriesGuideDocument document,
      SeriesExceptionReadResult result,
    );

@immutable
final class SeriesGuideChapterOpenRequest {
  const SeriesGuideChapterOpenRequest({
    required this.scope,
    required this.localWorkId,
    required this.segmentId,
    required this.episodeKey,
    required this.explicitCrossWork,
    this.chapter,
    this.routeId,
    this.routeIndex,
  });

  final SeriesGuideScope scope;
  final String localWorkId;
  final String segmentId;
  final String episodeKey;
  final MediaChapter? chapter;
  final String? routeId;
  final int? routeIndex;
  final bool explicitCrossWork;
}

@immutable
final class SeriesGuidePreviewWork {
  const SeriesGuidePreviewWork({
    required this.work,
    required this.guideEpisodeCount,
    required this.confirmedEpisodeCount,
    required this.hasUnknownRelation,
    this.confirmedLocalId,
    this.confirmedTitle,
  });

  final SeriesGuideWork work;
  final String? confirmedLocalId;
  final String? confirmedTitle;
  final int guideEpisodeCount;
  final int confirmedEpisodeCount;
  final bool hasUnknownRelation;

  bool get isConfirmed => confirmedLocalId != null;
}

@immutable
final class SeriesGuidePreview {
  SeriesGuidePreview({
    required this.readResult,
    required this.fileName,
    Iterable<SeriesGuidePreviewWork> works = const <SeriesGuidePreviewWork>[],
    Iterable<SeriesGuideRelation> unknownRelations = const <SeriesGuideRelation>[],
    required this.degradedToWorksList,
    required this.message,
  }) : works = List.unmodifiable(works),
       unknownRelations = List.unmodifiable(unknownRelations);

  final SeriesExceptionReadResult readResult;
  final String fileName;
  final List<SeriesGuidePreviewWork> works;
  final List<SeriesGuideRelation> unknownRelations;
  final bool degradedToWorksList;
  final String message;

  bool get isError => !readResult.isUsable;
  bool get canConfirm => readResult.document != null;
  int get guideWorkCount => works.length;
  int get confirmedWorkCount => works.where((work) => work.isConfirmed).length;
  int get guideSegmentCount =>
      works.fold<int>(0, (sum, work) => sum + work.guideEpisodeCount);
  int get confirmedSegmentCount =>
      works.fold<int>(0, (sum, work) => sum + work.confirmedEpisodeCount);
}

Future<String?> pickGuideFile() async {
  final picked = await openFile(
    acceptedTypeGroups: <XTypeGroup>[
      XTypeGroup(label: 'Vela-Series JSON', extensions: <String>['json']),
    ],
  );
  return picked?.path;
}

SeriesGuidePreview buildGuidePreview(
  List<SeriesGuideConfirmedWork> confirmedWorks,
  SeriesExceptionReadResult result,
  String fileName,
) {
  final document = result.document;
  if (document == null) {
    return SeriesGuidePreview(
      readResult: result,
      fileName: fileName,
      degradedToWorksList: false,
      message: result.message,
    );
  }
  final confirmedById = <String, SeriesGuideConfirmedWork>{
    for (final confirmed in confirmedWorks)
      confirmed.localWorkId: confirmed,
  };
  final segmentsByWork = <String, List<SeriesGuideSegment>>{};
  for (final segment in document.segments) {
    (segmentsByWork[segment.workId] ??= <SeriesGuideSegment>[]).add(segment);
  }
  final segmentById = <String, SeriesGuideSegment>{
    for (final segment in document.segments) segment.id: segment,
  };
  final unknownRelations = document.relations.where((relation) {
    return !confirmedById.containsKey(relation.fromWorkId) ||
        !confirmedById.containsKey(relation.toWorkId);
  }).toList();
  var routeNeedsUnconfirmedWork = false;
  for (final route in document.routes) {
    for (final segmentId in route.segmentIds) {
      final segment = segmentById[segmentId];
      if (segment != null && !confirmedById.containsKey(segment.workId)) {
        routeNeedsUnconfirmedWork = true;
        break;
      }
    }
    if (routeNeedsUnconfirmedWork) break;
  }
  final degraded = unknownRelations.isNotEmpty || routeNeedsUnconfirmedWork;
  final previewWorks = <SeriesGuidePreviewWork>[];
  for (final work in document.works) {
    final local = confirmedById[work.id];
    final segments = segmentsByWork[work.id] ?? const <SeriesGuideSegment>[];
    final confirmedEpisodes = local == null
        ? 0
        : segments
              .where(
                (segment) => local.confirmedEpisodeKeys.contains(
                  segment.episode.episodeKey,
                ),
              )
              .length;
    final hasUnknownRelation = unknownRelations.any(
      (relation) =>
          relation.fromWorkId == work.id || relation.toWorkId == work.id,
    );
    previewWorks.add(
      SeriesGuidePreviewWork(
        work: work,
        confirmedLocalId: local?.localWorkId,
        confirmedTitle: local?.title,
        guideEpisodeCount: segments.length,
        confirmedEpisodeCount: confirmedEpisodes,
        hasUnknownRelation: hasUnknownRelation,
      ),
    );
  }
  final message = degraded
      ? (unknownRelations.isNotEmpty
            ? '作品关系未确认，已退回作品列表。'
            : '部分作品尚未关联本地确认条目，已退回作品列表。')
      : '预览已就绪，确认导入后加载系列指南。';
  return SeriesGuidePreview(
    readResult: result,
    fileName: fileName,
    works: previewWorks,
    unknownRelations: unknownRelations,
    degradedToWorksList: degraded,
    message: message,
  );
}

String guideFileName(File file) {
  final segments = file.uri.pathSegments;
  if (segments.isEmpty) return 'Vela-Series.json';
  final name = segments.last.trim();
  return name.isEmpty ? 'Vela-Series.json' : name;
}

List<SeriesGuideWork> confirmedFallbackWorks(List<SeriesGuideConfirmedWork> confirmedWorks) => <SeriesGuideWork>[
  for (final confirmed in confirmedWorks)
    SeriesGuideWork(
      id: confirmed.localWorkId,
      title: confirmed.title,
      subSeriesId: confirmed.subSeriesId,
      seriesId: confirmed.seriesId,
    ),
];

List<SeriesGuideWork> documentFallbackWorks(SeriesGuideDocument document) =>
    <SeriesGuideWork>[
      for (final work in document.works)
        SeriesGuideWork(
          id: work.id,
          title: work.title,
          subSeriesId: work.subSeriesId,
          seriesId: work.seriesId,
          order: work.order,
        ),
    ];

SeriesGuideLibraryState libraryStateFor(SeriesGuideDocument? document, List<SeriesGuideConfirmedWork> confirmedWorks) {
  if (document == null) return SeriesGuideLibraryState();
  final confirmedById = <String, SeriesGuideConfirmedWork>{
    for (final confirmed in confirmedWorks)
      confirmed.localWorkId: confirmed,
  };
  final owned = <String>{};
  for (final segment in document.segments) {
    final local = confirmedById[segment.workId];
    if (local != null &&
        local.confirmedEpisodeKeys.contains(segment.episode.episodeKey)) {
      owned.add(segment.id);
    }
  }
  return SeriesGuideLibraryState(ownedSegmentIds: owned);
}
