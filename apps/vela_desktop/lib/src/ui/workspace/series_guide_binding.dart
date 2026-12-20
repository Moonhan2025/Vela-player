import 'dart:async';
import 'dart:io';

// ignore: deprecated_member_use
import 'package:file_selector/file_selector.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';
// ignore: implementation_imports
import 'package:vela_core/src/library/series_guide.dart';

import '../../media/bangumi_search_client.dart';
import '../../media/series_exception_reader.dart';
import '../../storage/sqlite_library_repository.dart';
import '../appearance_tokens_ext.dart';
import '../control_center/control_center_widgets.dart';
import 'series_guide_view.dart';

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

/// Confirmed entry already present in the user's local library. [externalIds]
/// are metadata only; association uses [localWorkId] and confirmed episode
/// keys, never external identifiers.
@immutable
final class SeriesGuideConfirmedWork {
  SeriesGuideConfirmedWork({
    required String localWorkId,
    required String title,
    Iterable<String> confirmedEpisodeKeys = const <String>[],
    Map<String, String> externalIds = const <String, String>{},
    Map<String, int> seasonByEpisodeKey = const <String, int>{},
    Map<String, int> episodeNumberByEpisodeKey = const <String, int>{},
    Map<String, String> episodeTitleByEpisodeKey = const <String, String>{},
    this.subSeriesId,
    this.seriesId,
  }) : localWorkId = localWorkId.trim(),
       title = title.trim(),
       confirmedEpisodeKeys = Set.unmodifiable(confirmedEpisodeKeys),
       externalIds = Map.unmodifiable(externalIds),
       seasonByEpisodeKey = Map.unmodifiable(seasonByEpisodeKey),
       episodeNumberByEpisodeKey = Map.unmodifiable(
         episodeNumberByEpisodeKey,
       ),
       episodeTitleByEpisodeKey = Map.unmodifiable(episodeTitleByEpisodeKey) {
    if (this.localWorkId.isEmpty || this.title.isEmpty) {
      throw ArgumentError('Incomplete confirmed work');
    }
  }

  final String localWorkId;
  final String title;
  final Set<String> confirmedEpisodeKeys;
  final Map<String, String> externalIds;
  final Map<String, int> seasonByEpisodeKey;
  final Map<String, int> episodeNumberByEpisodeKey;
  final Map<String, String> episodeTitleByEpisodeKey;
  final String? subSeriesId;
  final String? seriesId;
}

@immutable
final class SeriesGuideManualState {
  SeriesGuideManualState({
    Iterable<String> workOrder = const <String>[],
    Map<String, Iterable<String>> segmentOrderByWork =
        const <String, Iterable<String>>{},
  }) : workOrder = List.unmodifiable(workOrder),
       segmentOrderByWork = Map.unmodifiable(<String, List<String>>{
         for (final entry in segmentOrderByWork.entries)
           entry.key: List<String>.unmodifiable(entry.value),
       });

  final List<String> workOrder;
  final Map<String, List<String>> segmentOrderByWork;

  bool get isEmpty => workOrder.isEmpty && segmentOrderByWork.isEmpty;
}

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

class SeriesGuideBindingView extends StatefulWidget {
  const SeriesGuideBindingView({
    super.key,
    required this.scope,
    this.pickJsonFile,
    this.loadConfirmedLibrary,
    this.loadFavorites,
    this.loadProgress,
    this.loadLastPosition,
    this.persistFavorite,
    this.persistProgress,
    this.persistLastPosition,
    this.loadManualOrganization,
    this.persistManualOrganization,
    this.onOpenChapter,
    this.onOpenWork,
    this.onDocumentAccepted,
    this.onClose,
    this.previousVersion = 0,
    this.initialFavorites = const <SeriesGuideScope, bool>{},
    this.initialProgress,
    this.initialLastPosition,
    this.initialManualOrganization,
    this.initialDocument,
    this.maxBytes = 256 * 1024,
  });

  final SeriesGuideScope scope;
  final SeriesGuideJsonFilePicker? pickJsonFile;
  final SeriesGuideConfirmedLibraryLoader? loadConfirmedLibrary;
  final SeriesGuideFavoriteLoader? loadFavorites;
  final SeriesGuideProgressLoader? loadProgress;
  final SeriesGuideLastPositionLoader? loadLastPosition;
  final SeriesGuideFavoritePersister? persistFavorite;
  final SeriesGuideProgressPersister? persistProgress;
  final SeriesGuideLastPositionPersister? persistLastPosition;
  final SeriesGuideManualLoader? loadManualOrganization;
  final SeriesGuideManualPersister? persistManualOrganization;
  final SeriesGuideChapterOpenCallback? onOpenChapter;
  final SeriesGuideWorkOpenCallback? onOpenWork;
  final SeriesGuideDocumentAcceptedCallback? onDocumentAccepted;
  final VoidCallback? onClose;
  final int previousVersion;
  final Map<SeriesGuideScope, bool> initialFavorites;
  final SeriesGuideProgress? initialProgress;
  final SeriesGuidePosition? initialLastPosition;
  final SeriesGuideManualState? initialManualOrganization;
  final SeriesGuideDocument? initialDocument;
  final int maxBytes;

  @override
  State<SeriesGuideBindingView> createState() => _SeriesGuideBindingViewState();
}

class _SeriesGuideBindingViewState extends State<SeriesGuideBindingView> {
  late Map<SeriesGuideScope, bool> _favorites;
  late SeriesGuideProgress _progress;
  final Map<SeriesGuideScope, SeriesGuidePosition> _positions =
      <SeriesGuideScope, SeriesGuidePosition>{};
  final Map<SeriesGuideScope, SeriesGuideManualState> _manualByScope =
      <SeriesGuideScope, SeriesGuideManualState>{};
  final List<_ManualUndoEntry> _manualUndoStack = <_ManualUndoEntry>[];
  List<SeriesGuideConfirmedWork> _confirmedWorks = const <SeriesGuideConfirmedWork>[];
  SeriesGuideDocument? _document;
  SeriesExceptionReadResult? _activeReadResult;
  String? _activeMessage;
  List<SeriesGuideWork> _fallbackWorks = const <SeriesGuideWork>[];
  int _acceptedVersion = 0;
  int _viewRevision = 0;
  SeriesGuidePreview? _preview;
  String? _notice;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _acceptedVersion = widget.previousVersion > 0 ? widget.previousVersion : 0;
    _favorites = Map<SeriesGuideScope, bool>.of(widget.initialFavorites);
    _progress = widget.initialProgress ?? SeriesGuideProgress();
    final initialPosition = widget.initialLastPosition;
    if (initialPosition != null) {
      _positions[widget.scope] = initialPosition;
    }
    final initialManual = widget.initialManualOrganization;
    if (initialManual != null) {
      _manualByScope[widget.scope] = initialManual;
    }
    final initialDocument = widget.initialDocument;
    if (initialDocument != null &&
        validateSeriesGuide(initialDocument).isValid) {
      _document = initialDocument;
    }
    unawaited(_loadInitialState());
  }

  @override
  void didUpdateWidget(covariant SeriesGuideBindingView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope) {
      _preview = null;
      _notice = null;
      final initialPosition = widget.initialLastPosition;
      if (initialPosition != null &&
          !_positions.containsKey(widget.scope)) {
        _positions[widget.scope] = initialPosition;
      }
      final initialManual = widget.initialManualOrganization;
      if (initialManual != null && !_manualByScope.containsKey(widget.scope)) {
        _manualByScope[widget.scope] = initialManual;
      }
      _manualUndoStack.clear();
      _viewRevision++;
      unawaited(_loadScopeState(widget.scope));
    } else if (oldWidget.initialDocument != widget.initialDocument &&
        _document == null &&
        _activeMessage == null &&
        _fallbackWorks.isEmpty &&
        _preview == null) {
      final initialDocument = widget.initialDocument;
      if (initialDocument != null &&
          validateSeriesGuide(initialDocument).isValid) {
        _document = initialDocument;
        _viewRevision++;
      }
    }
  }

  Future<void> _loadInitialState() async {
    try {
      var confirmed = _confirmedWorks;
      var favorites = _favorites;
      var progress = _progress;
      SeriesGuidePosition? position;
      SeriesGuideManualState? manual;
      final confirmedLoader = widget.loadConfirmedLibrary;
      if (confirmedLoader != null) {
        confirmed = await confirmedLoader();
      }
      final favoritesLoader = widget.loadFavorites;
      if (favoritesLoader != null) {
        favorites = await favoritesLoader();
      }
      final progressLoader = widget.loadProgress;
      if (progressLoader != null) {
        progress = await progressLoader(widget.scope);
      }
      final positionLoader = widget.loadLastPosition;
      if (positionLoader != null) {
        position = await positionLoader(widget.scope);
      }
      final manualLoader = widget.loadManualOrganization;
      if (manualLoader != null) {
        manual = await manualLoader(widget.scope);
      }
      if (!mounted) return;
      setState(() {
        _confirmedWorks = List.unmodifiable(confirmed);
        _favorites = Map<SeriesGuideScope, bool>.of(favorites);
        _progress = progress;
        if (position != null) _positions[widget.scope] = position;
        if (manual != null) _manualByScope[widget.scope] = manual;
        _viewRevision++;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '读取本地系列状态失败';
      });
    }
  }

  Future<void> _loadScopeState(SeriesGuideScope scope) async {
    try {
      final progressLoader = widget.loadProgress;
      final progress = progressLoader == null
          ? null
          : await progressLoader(scope);
      final positionLoader = widget.loadLastPosition;
      final position = positionLoader == null
          ? null
          : await positionLoader(scope);
      final manualLoader = widget.loadManualOrganization;
      final manual = manualLoader == null ? null : await manualLoader(scope);
      if (!mounted) return;
      setState(() {
        if (progress != null) _progress = progress;
        if (position != null) _positions[scope] = position;
        if (manual != null) {
          _manualByScope[scope] = manual;
        } else {
          _manualByScope.remove(scope);
        }
        _viewRevision++;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _notice = '读取本地系列状态失败';
      });
    }
  }

  Future<String?> _pickWithFileSelector() async {
    final picked = await openFile(
      acceptedTypeGroups: <XTypeGroup>[
        XTypeGroup(label: 'Vela-Series JSON', extensions: <String>['json']),
      ],
    );
    return picked?.path;
  }

  Future<void> _pickAndPreview() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _notice = null;
    });
    String? path;
    try {
      final picker = widget.pickJsonFile;
      path = picker != null ? await picker() : await _pickWithFileSelector();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _notice = '选择本地 JSON 文件失败，请重试';
      });
      return;
    }
    if (!mounted) return;
    if (path == null || path.trim().isEmpty) {
      setState(() {
        _loading = false;
      });
      return;
    }
    final file = File(path);
    final fileName = _safeFileName(file);
    final result = await SeriesExceptionReader(
      maxBytes: widget.maxBytes,
    ).readFile(
      file,
      previousVersion: _acceptedVersion > 0 ? _acceptedVersion : null,
    );
    if (!mounted) return;
    final preview = _buildPreview(result, fileName);
    setState(() {
      _loading = false;
      _preview = preview;
      if (!result.isUsable) {
        _document = null;
        _activeReadResult = result;
        _activeMessage = result.message;
        _fallbackWorks = _confirmedFallbackWorks();
        _viewRevision++;
      }
    });
  }

  SeriesGuidePreview _buildPreview(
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
      for (final confirmed in _confirmedWorks)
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

  void _confirmPreview() {
    final preview = _preview;
    final document = preview?.readResult.document;
    if (preview == null || document == null) return;
    setState(() {
      _preview = null;
      _acceptedVersion = document.version;
      _activeReadResult = preview.readResult;
      if (preview.degradedToWorksList) {
        _document = null;
        _activeMessage = preview.message;
        _fallbackWorks = _documentFallbackWorks(document);
      } else {
        _document = document;
        _activeMessage = null;
        _fallbackWorks = const <SeriesGuideWork>[];
      }
      _viewRevision++;
      _notice = null;
    });
    final accepted = widget.onDocumentAccepted;
    if (accepted != null) {
      unawaited(accepted(document, preview.readResult));
    }
  }

  void _cancelPreview() {
    setState(() {
      _preview = null;
    });
  }

  String _safeFileName(File file) {
    final segments = file.uri.pathSegments;
    if (segments.isEmpty) return 'Vela-Series.json';
    final name = segments.last.trim();
    return name.isEmpty ? 'Vela-Series.json' : name;
  }

  List<SeriesGuideWork> _confirmedFallbackWorks() => <SeriesGuideWork>[
    for (final confirmed in _confirmedWorks)
      SeriesGuideWork(
        id: confirmed.localWorkId,
        title: confirmed.title,
        subSeriesId: confirmed.subSeriesId,
        seriesId: confirmed.seriesId,
      ),
  ];

  List<SeriesGuideWork> _documentFallbackWorks(SeriesGuideDocument document) =>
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

  SeriesGuideLibraryState _libraryStateFor(SeriesGuideDocument? document) {
    if (document == null) return SeriesGuideLibraryState();
    final confirmedById = <String, SeriesGuideConfirmedWork>{
      for (final confirmed in _confirmedWorks)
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

  SeriesGuideConfirmedWork? _confirmedForWork(String guideWorkId) {
    for (final confirmed in _confirmedWorks) {
      if (confirmed.localWorkId == guideWorkId) return confirmed;
    }
    return null;
  }

  SeriesGuideSegment? _segmentById(String segmentId) {
    final document = _document;
    if (document == null) return null;
    for (final segment in document.segments) {
      if (segment.id == segmentId) return segment;
    }
    return null;
  }

  void _showNotice(String message) {
    if (!mounted) return;
    setState(() {
      _notice = message;
    });
  }

  void _handleFavoriteChanged(SeriesGuideScope scope, bool favorite) {
    final previous = _favorites[scope];
    setState(() {
      _favorites[scope] = favorite;
      _notice = null;
    });
    final persister = widget.persistFavorite;
    if (persister == null) return;
    unawaited(_persistFavorite(scope, favorite, previous));
  }

  Future<void> _persistFavorite(
    SeriesGuideScope scope,
    bool favorite,
    bool? previous,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistFavorite!(scope, favorite);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      if (previous == null) {
        _favorites.remove(scope);
      } else {
        _favorites[scope] = previous;
      }
      _notice = '收藏保存失败，已恢复原状态';
      _viewRevision++;
    });
  }

  void _handleRouteSelected(SeriesGuideScope scope, String routeId) {
    final previous = _progress;
    final next = _progress.selectRoute(scope, routeId);
    setState(() {
      _progress = next;
      _notice = null;
    });
    final persister = widget.persistProgress;
    if (persister == null) return;
    unawaited(_persistProgress(scope, next, previous));
  }

  Future<void> _persistProgress(
    SeriesGuideScope scope,
    SeriesGuideProgress next,
    SeriesGuideProgress previous,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistProgress!(scope, next);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      _progress = previous;
      _notice = '进度保存失败，已恢复原状态';
      _viewRevision++;
    });
  }

  void _handlePlayCandidate(SeriesGuideCandidate candidate) {
    final localWorkId = _resolveChapterWorkId(
      candidate.workId,
      candidate.episode.episodeKey,
    );
    if (localWorkId == null) {
      _showNotice('该章节尚未关联本地已确认条目');
      return;
    }
    final segment = _segmentById(candidate.segmentId);
    final chapter = candidate.chapter ?? segment?.chapter;
    final request = SeriesGuideChapterOpenRequest(
      scope: widget.scope,
      localWorkId: localWorkId,
      segmentId: candidate.segmentId,
      episodeKey: candidate.episode.episodeKey,
      chapter: chapter,
      explicitCrossWork: false,
    );
    _recordPosition(
      SeriesGuidePosition(
        scope: widget.scope,
        segmentId: candidate.segmentId,
        chapter: chapter,
      ),
    );
    unawaited(_openChapter(request));
  }

  void _handlePlayTarget(SeriesGuideJumpTarget target) {
    final localWorkId = _resolveChapterWorkId(
      target.workId,
      target.episode.episodeKey,
    );
    if (localWorkId == null) {
      _showNotice('该章节尚未关联本地已确认条目');
      return;
    }
    final request = SeriesGuideChapterOpenRequest(
      scope: widget.scope,
      localWorkId: localWorkId,
      segmentId: target.segmentId,
      episodeKey: target.episode.episodeKey,
      chapter: target.chapter,
      routeId: target.routeId,
      routeIndex: target.routeIndex,
      explicitCrossWork: target.requiresExplicitConfirmation,
    );
    _recordPosition(
      SeriesGuidePosition(
        scope: widget.scope,
        segmentId: target.segmentId,
        routeId: target.routeId,
        routeIndex: target.routeIndex,
        chapter: target.chapter,
      ),
    );
    unawaited(_openChapter(request));
  }

  String? _resolveChapterWorkId(String guideWorkId, String episodeKey) {
    final confirmed = _confirmedForWork(guideWorkId);
    if (confirmed != null) {
      return confirmed.confirmedEpisodeKeys.contains(episodeKey)
          ? confirmed.localWorkId
          : null;
    }
    final followed =
        _favorites[SeriesGuideScope(SeriesGuideScopeKind.work, guideWorkId)] ??
        false;
    if (!followed) return null;
    final document = _document;
    if (document == null ||
        !document.works.any((work) => work.id == guideWorkId)) {
      return null;
    }
    return guideWorkId;
  }

  void _recordPosition(SeriesGuidePosition position) {
    if (!mounted) return;
    setState(() {
      _positions[position.scope] = position;
    });
    final persister = widget.persistLastPosition;
    if (persister == null) return;
    unawaited(_persistPosition(position));
  }

  Future<void> _persistPosition(SeriesGuidePosition position) async {
    var ok = false;
    try {
      ok = await widget.persistLastPosition!(position.scope, position);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      _notice = '上次位置保存失败';
    });
  }

  SeriesGuideManualState _manualStateFor(SeriesGuideScope scope) =>
      _manualByScope[scope] ?? SeriesGuideManualState();

  SeriesGuideDocument _applyManual(
    SeriesGuideDocument document,
    SeriesGuideScope scope,
    SeriesGuideManualState manual,
  ) {
    if (manual.isEmpty) return document;
    final workRanks = <String, int>{
      for (var i = 0; i < manual.workOrder.length; i++)
        manual.workOrder[i]: i,
    };
    final works = <SeriesGuideWork>[];
    for (final work in document.works) {
      final inScope = switch (scope.kind) {
        SeriesGuideScopeKind.work => work.id == scope.id,
        SeriesGuideScopeKind.subSeries => work.subSeriesId == scope.id,
        SeriesGuideScopeKind.series => work.seriesId == scope.id,
      };
      if (!inScope) {
        works.add(work);
        continue;
      }
      final rank = workRanks[work.id];
      works.add(
        SeriesGuideWork(
          id: work.id,
          title: work.title,
          subSeriesId: work.subSeriesId,
          seriesId: work.seriesId,
          order: rank ?? (manual.workOrder.length + work.order),
        ),
      );
    }
    final segments = <SeriesGuideSegment>[];
    for (final segment in document.segments) {
      final orderList = manual.segmentOrderByWork[segment.workId];
      final rank = orderList?.indexOf(segment.id);
      segments.add(
        SeriesGuideSegment(
          id: segment.id,
          workId: segment.workId,
          episode: segment.episode,
          chapter: segment.chapter,
          kind: segment.kind,
          optional: segment.optional,
          order: rank != null && rank >= 0 ? rank : segment.order,
          stream: segment.stream,
        ),
      );
    }
    return SeriesGuideDocument(
      version: document.version,
      works: works,
      segments: segments,
      routes: document.routes,
      relations: document.relations,
      exceptions: document.exceptions,
      limits: document.limits,
    );
  }

  List<SeriesGuideWork> _scopeWorksOrdered(
    SeriesGuideDocument document,
    SeriesGuideScope scope,
  ) {
    final works = document.works.where((work) {
      return switch (scope.kind) {
        SeriesGuideScopeKind.work => work.id == scope.id,
        SeriesGuideScopeKind.subSeries => work.subSeriesId == scope.id,
        SeriesGuideScopeKind.series => work.seriesId == scope.id,
      };
    }).toList()
      ..sort((a, b) {
        final order = a.order.compareTo(b.order);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    return works;
  }

  List<SeriesGuideSegment> _workSegmentsOrdered(
    SeriesGuideDocument document,
    String workId,
  ) {
    final segments = document.segments
        .where((segment) => segment.workId == workId)
        .toList()
      ..sort((a, b) {
        final order = a.order.compareTo(b.order);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    return segments;
  }

  void _moveWork(String workId, int delta) {
    final document = _document;
    if (document == null) return;
    final current = _manualStateFor(widget.scope);
    final effective = _applyManual(document, widget.scope, current);
    final ids = _scopeWorksOrdered(
      effective,
      widget.scope,
    ).map((work) => work.id).toList();
    final index = ids.indexOf(workId);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= ids.length) return;
    final moved = ids.removeAt(index);
    ids.insert(target, moved);
    _applyManualChange(
      SeriesGuideManualState(
        workOrder: ids,
        segmentOrderByWork: current.segmentOrderByWork,
      ),
    );
  }

  void _moveSegment(String workId, String segmentId, int delta) {
    final document = _document;
    if (document == null) return;
    final current = _manualStateFor(widget.scope);
    final effective = _applyManual(document, widget.scope, current);
    final ids = _workSegmentsOrdered(
      effective,
      workId,
    ).map((segment) => segment.id).toList();
    final index = ids.indexOf(segmentId);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= ids.length) return;
    final moved = ids.removeAt(index);
    ids.insert(target, moved);
    final orderByWork = <String, Iterable<String>>{
      ...current.segmentOrderByWork,
      workId: ids,
    };
    _applyManualChange(
      SeriesGuideManualState(
        workOrder: current.workOrder,
        segmentOrderByWork: orderByWork,
      ),
    );
  }

  void _applyManualChange(SeriesGuideManualState next) {
    final scope = widget.scope;
    final previous = _manualStateFor(scope);
    final entry = _ManualUndoEntry(scope: scope, previous: previous);
    setState(() {
      _manualByScope[scope] = next;
      _manualUndoStack.add(entry);
      _notice = null;
    });
    final persister = widget.persistManualOrganization;
    if (persister == null) return;
    unawaited(_persistManual(scope, next, previous, entry));
  }

  Future<void> _persistManual(
    SeriesGuideScope scope,
    SeriesGuideManualState next,
    SeriesGuideManualState previous,
    _ManualUndoEntry entry,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistManualOrganization!(scope, next);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    if (!identical(_manualByScope[scope], next)) return;
    setState(() {
      if (previous.isEmpty) {
        _manualByScope.remove(scope);
      } else {
        _manualByScope[scope] = previous;
      }
      _manualUndoStack.remove(entry);
      _notice = '整理保存失败，已恢复原状态';
    });
  }

  void _undoManual() {
    if (_manualUndoStack.isEmpty) return;
    final entry = _manualUndoStack.removeLast();
    final scope = entry.scope;
    final current = _manualStateFor(scope);
    setState(() {
      if (entry.previous.isEmpty) {
        _manualByScope.remove(scope);
      } else {
        _manualByScope[scope] = entry.previous;
      }
      _notice = null;
    });
    final persister = widget.persistManualOrganization;
    if (persister == null) return;
    unawaited(_persistManualUndo(scope, entry.previous, current, entry));
  }

  Future<void> _persistManualUndo(
    SeriesGuideScope scope,
    SeriesGuideManualState previous,
    SeriesGuideManualState revertedFrom,
    _ManualUndoEntry entry,
  ) async {
    var ok = false;
    try {
      ok = await widget.persistManualOrganization!(scope, previous);
    } catch (_) {
      ok = false;
    }
    if (!mounted || ok) return;
    setState(() {
      _manualByScope[scope] = revertedFrom;
      _manualUndoStack.add(entry);
      _notice = '撤销保存失败，已恢复原状态';
    });
  }

  Future<void> _openChapter(SeriesGuideChapterOpenRequest request) async {
    final callback = widget.onOpenChapter;
    if (callback == null) return;
    try {
      await callback(request);
    } catch (_) {
      _showNotice('打开章节失败，请重试');
    }
  }

  void _handleOpenWork(String guideWorkId) {
    final confirmed = _confirmedForWork(guideWorkId);
    final followed =
        _favorites[SeriesGuideScope(SeriesGuideScopeKind.work, guideWorkId)] ??
        false;
    final localWorkId = confirmed != null
        ? confirmed.localWorkId
        : (followed &&
              _document != null &&
              _document!.works.any((work) => work.id == guideWorkId))
        ? guideWorkId
        : null;
    if (localWorkId == null) {
      _showNotice('该作品尚未关联本地已确认条目');
      return;
    }
    final callback = widget.onOpenWork;
    if (callback == null) return;
    unawaited(_openWork(localWorkId));
  }

  Future<void> _openWork(String localWorkId) async {
    try {
      await widget.onOpenWork!(localWorkId);
    } catch (_) {
      _showNotice('打开作品失败，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    final preview = _preview;
    return ColoredBox(
      color: tokens.stageMaskColor,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildToolbar(tokens),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 8),
              child: Container(
                key: const ValueKey<String>('series-guide-binding-notice'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: kControlCenterWarning.withValues(alpha: 0.10),
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  border: Border.all(
                    color: kControlCenterWarning.withValues(alpha: 0.42),
                  ),
                ),
                child: Text(
                  _notice!,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.label,
                  ),
                ),
              ),
            ),
          if (preview != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 0, 28, 8),
              child: _buildPreviewCard(tokens, preview),
            ),
          Expanded(child: _buildActiveContent(tokens)),
        ],
      ),
    );
  }

  Widget _buildToolbar(VelaVisualTokens tokens) {
    final hasContent = _document != null ||
        _activeMessage != null ||
        _fallbackWorks.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.auto_stories_outlined,
            size: 22,
            color: tokens.accentColor,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Text(
                  '系列指南',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: VelaTypographyTokens.display,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '仅从你明确选择的本机 Vela-Series JSON 文件加载；文档自述来源不等同官方审核。',
                  style: controlCenterSecondaryText,
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          OutlinedButton.icon(
            key: const ValueKey<String>('series-guide-binding-pick-file'),
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.accentSoftColor,
              side: BorderSide(color: tokens.accentColor),
              minimumSize: const Size(0, 34),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: const RoundedRectangleBorder(
                borderRadius: VelaVisualTokensFlutterX.controlRadius,
              ),
            ),
            onPressed: _loading ? null : _pickAndPreview,
            icon: const Icon(Icons.file_open_outlined, size: 16),
            label: Text(hasContent ? '重新选择 JSON 文件' : '选择 Vela-Series JSON 文件'),
          ),
          if (_manualUndoStack.isNotEmpty) ...<Widget>[
            const SizedBox(width: 8),
            OutlinedButton.icon(
              key: const ValueKey<String>(
                'series-guide-binding-undo-manual',
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: Colors.white70,
                side: BorderSide(color: tokens.hairlineBorderColor),
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: _undoManual,
              icon: const Icon(Icons.undo_rounded, size: 16),
              label: const Text('撤销整理'),
            ),
          ],
          if (widget.onClose != null) ...<Widget>[
            const SizedBox(width: 8),
            TextButton(
              key: const ValueKey<String>('series-guide-binding-close'),
              onPressed: widget.onClose,
              child: const Text('返回'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPreviewCard(
    VelaVisualTokens tokens,
    SeriesGuidePreview preview,
  ) {
    final document = preview.readResult.document;
    final reviewSource = preview.readResult.reviewSource?.trim();
    final reviewedAt = preview.readResult.reviewedAt;
    final children = <Widget>[
      Row(
        children: <Widget>[
          Icon(Icons.fact_check_outlined, size: 18, color: tokens.accentColor),
          const SizedBox(width: 8),
          const Text(
            '导入前预览',
            style: TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.title,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
      const SizedBox(height: 8),
      Text(
        '文件：${preview.fileName}',
        style: const TextStyle(
          color: Colors.white70,
          fontSize: VelaTypographyTokens.label,
        ),
      ),
      if (preview.isError)
        Container(
          key: const ValueKey<String>('series-guide-binding-preview-error'),
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: kControlCenterDanger.withValues(alpha: 0.10),
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            border: Border.all(
              color: kControlCenterDanger.withValues(alpha: 0.40),
            ),
          ),
          child: Text(
            preview.readResult.message,
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        )
      else if (document != null) ...<Widget>[
        const SizedBox(height: 4),
        Text(
          '文档版本 v${document.version} · 文档自述来源：'
          '${reviewSource == null || reviewSource.isEmpty ? '未声明' : reviewSource}'
          '（非官方审核）',
          style: controlCenterSecondaryText,
        ),
        if (reviewedAt != null)
          Text(
            '文档自述时间：${_formatDateTime(reviewedAt.toUtc())}',
            style: controlCenterSecondaryText,
          ),
        const SizedBox(height: 4),
        Text(
          '关联本地确认：${preview.confirmedWorkCount}/${preview.guideWorkCount} 部作品 · '
          '${preview.confirmedSegmentCount}/${preview.guideSegmentCount} 个分段',
          style: const TextStyle(
            color: Colors.white,
            fontSize: VelaTypographyTokens.label,
            fontWeight: FontWeight.w600,
          ),
        ),
        if (preview.unknownRelations.isNotEmpty) ...<Widget>[
          const SizedBox(height: 4),
          const Text(
            '存在未确认关系，确认导入后将退回作品列表。',
            key: ValueKey<String>('series-guide-preview-unknown-relations'),
            style: TextStyle(
              color: kControlCenterWarning,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
        ],
        if (preview.degradedToWorksList) ...<Widget>[
          const SizedBox(height: 4),
          Text(preview.message, style: controlCenterSecondaryText),
        ],
        const SizedBox(height: 8),
        for (final work in preview.works) ...<Widget>[
          _buildPreviewWorkRow(tokens, work),
          const SizedBox(height: 6),
        ],
      ],
      const SizedBox(height: 8),
      Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: <Widget>[
          if (preview.canConfirm) ...<Widget>[
            FilledButton(
              key: const ValueKey<String>('series-guide-binding-confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: tokens.accentColor,
                foregroundColor: tokens.onAccentColor,
                shape: const RoundedRectangleBorder(
                  borderRadius: VelaVisualTokensFlutterX.controlRadius,
                ),
              ),
              onPressed: _confirmPreview,
              child: const Text('确认导入'),
            ),
            const SizedBox(width: 8),
          ],
          TextButton(
            key: const ValueKey<String>('series-guide-binding-cancel'),
            onPressed: _cancelPreview,
            child: const Text('取消'),
          ),
        ],
      ),
    ];
    return Container(
      key: const ValueKey<String>('series-guide-binding-preview'),
      constraints: const BoxConstraints(maxHeight: 420),
      decoration: BoxDecoration(
        color: tokens.surfaceColor,
        borderRadius: VelaVisualTokensFlutterX.cardRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  Widget _buildPreviewWorkRow(
    VelaVisualTokens tokens,
    SeriesGuidePreviewWork previewWork,
  ) {
    return Container(
      key: ValueKey<String>(
        'series-guide-preview-work-${previewWork.work.id}',
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tokens.insetSurfaceColor,
        borderRadius: VelaVisualTokensFlutterX.controlRadius,
        border: Border.all(color: tokens.hairlineBorderColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            previewWork.work.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white,
              fontSize: VelaTypographyTokens.body,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            previewWork.isConfirmed
                ? '已关联本地：${previewWork.confirmedTitle ?? previewWork.confirmedLocalId}'
                      '（${previewWork.confirmedEpisodeCount}/${previewWork.guideEpisodeCount} 集）'
                : '未关联本地已确认条目',
            style: const TextStyle(
              color: Colors.white60,
              fontSize: VelaTypographyTokens.caption,
            ),
          ),
          if (previewWork.hasUnknownRelation) ...<Widget>[
            const SizedBox(height: 2),
            const Text(
              '关系未确认',
              style: TextStyle(
                color: kControlCenterWarning,
                fontSize: VelaTypographyTokens.caption,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActiveContent(VelaVisualTokens tokens) {
    final rawDocument = _document;
    final scope = widget.scope;
    final document = rawDocument == null
        ? null
        : _applyManual(rawDocument, scope, _manualStateFor(scope));
    final hasActive = document != null ||
        _activeMessage != null ||
        _fallbackWorks.isNotEmpty;
    if (!hasActive) {
      if (_preview != null) return const SizedBox.shrink();
      return _buildEmptyState(tokens);
    }
    final subSeriesFavorites = <String, bool>{
      for (final entry in _favorites.entries)
        if (entry.key.kind == SeriesGuideScopeKind.subSeries)
          entry.key.id: entry.value,
    };
    final seriesFavorite = scope.kind == SeriesGuideScopeKind.series
        ? (_favorites[scope] ?? false)
        : false;
    final workFavorite = scope.kind == SeriesGuideScopeKind.work
        ? (_favorites[scope] ?? false)
        : false;
    return SeriesGuideView(
      key: ValueKey<String>('series-guide-view-$_viewRevision'),
      scope: scope,
      document: document,
      fallbackWorks: _fallbackWorks,
      fallbackMessage: _activeMessage,
      progress: _progress,
      library: _libraryStateFor(document),
      current: _positions[scope],
      seriesFavorite: seriesFavorite,
      subSeriesFavorites: subSeriesFavorites,
      workFavorite: workFavorite,
      reviewSource: document != null ? _activeReadResult?.reviewSource : null,
      reviewedAt: document != null ? _activeReadResult?.reviewedAt : null,
      onFavoriteChanged: _handleFavoriteChanged,
      onRouteSelected: _handleRouteSelected,
      onPlayCandidate: _handlePlayCandidate,
      onPlayTarget: _handlePlayTarget,
      onOpenWork: _handleOpenWork,
      onUndo: () {},
      onMoveWork: document != null ? _moveWork : null,
      onMoveSegment: document != null ? _moveSegment : null,
    );
  }

  Widget _buildEmptyState(VelaVisualTokens tokens) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 8, 28, 28),
      child: Container(
        key: const ValueKey<String>('series-guide-binding-empty'),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: tokens.surfaceColor,
          borderRadius: VelaVisualTokensFlutterX.cardRadius,
          border: Border.all(color: tokens.hairlineBorderColor),
        ),
        child: const Text(
          '请选择本机 Vela-Series JSON 文件加载系列指南；加载前会先显示导入预览。',
          style: controlCenterSecondaryText,
        ),
      ),
    );
  }

  String _formatDateTime(DateTime value) {
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '$month-$day $hour:$minute';
  }
}

final class _ManualUndoEntry {
  const _ManualUndoEntry({required this.scope, required this.previous});

  final SeriesGuideScope scope;
  final SeriesGuideManualState previous;
}

/// Adapter over existing SQLite contracts (`stream_favorites` and read-only
/// `series_preferences`) plus the in-memory Bangumi cache. It never uses rule
/// snapshots and never alters DDL; guide metadata is namespaced in existing
/// favorite payloads within existing validation limits.
final class SeriesGuideSqliteRepositoryAdapter {
  SeriesGuideSqliteRepositoryAdapter({
    required this.repository,
    this.bangumiStore,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final SqliteLibraryRepository repository;
  final BangumiDiscoveryStore? bangumiStore;
  final DateTime Function() _clock;
  final Map<String, String> _bangumiTitles = <String, String>{};

  static const String _prefix = 'series-guide:';

  String _recordWorkId(String record, SeriesGuideScope scope) =>
      '$_prefix$record:${scope.kind.name}:${Uri.encodeComponent(scope.id)}';

  String _titleFromFavorite(StreamFavorite favorite) {
    final payload = favorite.payload;
    String text(Object? raw) => raw is String ? raw.trim() : '';
    final nameCn = text(payload['nameCn']).isNotEmpty
        ? text(payload['nameCn'])
        : text(payload['name_cn']);
    if (nameCn.isNotEmpty) return nameCn;
    final name = text(payload['name']);
    if (name.isNotEmpty) return name;
    final label = text(favorite.label);
    if (label.isNotEmpty) return label;
    return favorite.workId;
  }

  void _rememberBangumiTitle(StreamFavorite favorite) {
    _bangumiTitles[favorite.workId] = _titleFromFavorite(favorite);
  }

  SeriesGuideScope? _scopeFromPayload(Map<String, Object?> payload) {
    final kindRaw = payload['scope_kind'];
    final idRaw = payload['scope_id'];
    if (kindRaw is! String || idRaw is! String) return null;
    final id = idRaw.trim();
    if (id.isEmpty) return null;
    for (final kind in SeriesGuideScopeKind.values) {
      if (kind.name == kindRaw) return SeriesGuideScope(kind, id);
    }
    return null;
  }

  Future<List<SeriesGuideConfirmedWork>> loadConfirmedLibrary() {
    return repository.readSnapshot((view) async {
      final series = await view.series();
      final result = <SeriesGuideConfirmedWork>[];
      for (final item in series) {
        final episodes = await view.episodes(item.canonicalId);
        result.add(
          SeriesGuideConfirmedWork(
            localWorkId: item.canonicalId,
            title: item.displayTitle,
            confirmedEpisodeKeys: episodes.map((episode) => episode.episodeKey),
            externalIds: item.externalIds,
            seasonByEpisodeKey: <String, int>{
              for (final episode in episodes)
                if (episode.seasonNumber != null)
                  episode.episodeKey: episode.seasonNumber!,
            },
            episodeNumberByEpisodeKey: <String, int>{
              for (final episode in episodes)
                if (episode.episodeNumber != null)
                  episode.episodeKey: episode.episodeNumber!,
            },
            episodeTitleByEpisodeKey: <String, String>{
              for (final episode in episodes)
                episode.episodeKey: episode.title,
            },
          ),
        );
      }
      return List<SeriesGuideConfirmedWork>.unmodifiable(result);
    });
  }

  Future<Map<SeriesGuideScope, bool>> loadFavorites() async {
    final favorites = await repository.listStreamFavorites(limit: 100000);
    final result = <SeriesGuideScope, bool>{};
    for (final favorite in favorites) {
      if (favorite.chapterKey.isNotEmpty) continue;
      if (favorite.workId.startsWith('bangumi:')) {
        _rememberBangumiTitle(favorite);
        result[SeriesGuideScope(SeriesGuideScopeKind.work, favorite.workId)] =
            true;
        continue;
      }
      if (!favorite.workId.startsWith('${_prefix}scope:')) continue;
      final payload = favorite.payload;
      if (payload['kind'] != 'scope' || payload['tracked'] != true) continue;
      final scope = _scopeFromPayload(payload);
      if (scope != null) result[scope] = true;
    }
    return result;
  }

  Future<bool> persistFavorite(SeriesGuideScope scope, bool favorite) async {
    try {
      if (scope.kind == SeriesGuideScopeKind.work &&
          scope.id.startsWith('bangumi:')) {
        if (!favorite) {
          await repository.removeStreamFavorite(scope.id);
          return true;
        }
        final existing = await repository.readStreamFavorite(scope.id);
        if (existing != null) {
          _rememberBangumiTitle(existing);
          return true;
        }
        final title = _bangumiTitles[scope.id] ?? scope.id;
        final subjectId = int.tryParse(scope.id.substring('bangumi:'.length));
        await repository.addStreamFavorite(
          workId: scope.id,
          label: title,
          payload: <String, Object?>{
            if (subjectId != null && subjectId > 0) 'bangumiId': subjectId,
            'name': title,
            'nameCn': title,
          },
          now: _clock(),
        );
        _bangumiTitles[scope.id] = title;
        return true;
      }
      final workId = _recordWorkId('scope', scope);
      if (!favorite) {
        await repository.removeStreamFavorite(workId);
        return true;
      }
      await repository.addStreamFavorite(
        workId: workId,
        label: '系列跟踪 ${scope.id}',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'scope',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'tracked': true,
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuideProgress> loadProgress(SeriesGuideScope scope) async {
    try {
      final favorites = await repository.listStreamFavorites(limit: 100000);
      final segmentWorkId = _recordWorkId('segment', scope);
      final routeWorkId = _recordWorkId('route', scope);
      final watched = <String>{};
      String? selectedRoute;
      for (final favorite in favorites) {
        if (favorite.workId == segmentWorkId &&
            favorite.chapterKey.isNotEmpty &&
            favorite.payload['kind'] == 'segment' &&
            favorite.payload['watched'] == true) {
          watched.add(favorite.chapterKey);
        } else if (favorite.workId == routeWorkId &&
            favorite.chapterKey.isEmpty &&
            favorite.payload['kind'] == 'route') {
          final raw = favorite.payload['selected_route'];
          if (raw is String && raw.trim().isNotEmpty) {
            selectedRoute = raw.trim();
          }
        }
      }
      return SeriesGuideProgress(
        watched: watched.isEmpty
            ? const <SeriesGuideScope, Set<String>>{}
            : <SeriesGuideScope, Set<String>>{scope: watched},
        selectedRoutes: selectedRoute == null
            ? const <SeriesGuideScope, String>{}
            : <SeriesGuideScope, String>{scope: selectedRoute},
      );
    } catch (_) {
      return SeriesGuideProgress();
    }
  }

  Future<bool> persistProgress(
    SeriesGuideScope scope,
    SeriesGuideProgress progress,
  ) async {
    try {
      final favorites = await repository.listStreamFavorites(limit: 100000);
      final segmentWorkId = _recordWorkId('segment', scope);
      final desired = progress.watchedIn(scope);
      for (final favorite in favorites) {
        if (favorite.workId == segmentWorkId &&
            !desired.contains(favorite.chapterKey)) {
          await repository.removeStreamFavorite(
            segmentWorkId,
            chapterKey: favorite.chapterKey,
          );
        }
      }
      for (final segmentId in desired) {
        await repository.addStreamFavorite(
          workId: segmentWorkId,
          chapterKey: segmentId,
          label: '分段跟踪',
          payload: <String, Object?>{
            'schema': 1,
            'kind': 'segment',
            'scope_kind': scope.kind.name,
            'scope_id': scope.id,
            'segment_id': segmentId,
            'watched': true,
          },
          now: _clock(),
        );
      }
      final routeWorkId = _recordWorkId('route', scope);
      final selectedRoute = progress.selectedRouteFor(scope);
      if (selectedRoute == null || selectedRoute.trim().isEmpty) {
        await repository.removeStreamFavorite(routeWorkId);
      } else {
        await repository.addStreamFavorite(
          workId: routeWorkId,
          label: '已选路线',
          payload: <String, Object?>{
            'schema': 1,
            'kind': 'route',
            'scope_kind': scope.kind.name,
            'scope_id': scope.id,
            'selected_route': selectedRoute,
          },
          now: _clock(),
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuidePosition?> loadLastPosition(SeriesGuideScope scope) async {
    try {
      final favorites = await repository.listStreamFavorites(limit: 100000);
      final workId = _recordWorkId('position', scope);
      for (final favorite in favorites) {
        if (favorite.workId != workId ||
            favorite.chapterKey.isNotEmpty ||
            favorite.payload['kind'] != 'position') {
          continue;
        }
        final segmentId = favorite.payload['segment_id'];
        if (segmentId is! String || segmentId.trim().isEmpty) return null;
        final rawRoute = favorite.payload['route_id'];
        final rawIndex = favorite.payload['route_index'];
        return SeriesGuidePosition(
          scope: scope,
          segmentId: segmentId,
          routeId: rawRoute is String && rawRoute.trim().isNotEmpty
              ? rawRoute.trim()
              : null,
          routeIndex: rawIndex is int && rawIndex >= 0 ? rawIndex : null,
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> persistLastPosition(
    SeriesGuideScope scope,
    SeriesGuidePosition position,
  ) async {
    try {
      await repository.addStreamFavorite(
        workId: _recordWorkId('position', scope),
        label: '上次位置',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'position',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'segment_id': position.segmentId,
          if (position.routeId != null) 'route_id': position.routeId,
          if (position.routeIndex != null) 'route_index': position.routeIndex,
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesGuideManualState> loadManualOrganization(
    SeriesGuideScope scope,
  ) async {
    try {
      final favorites = await repository.listStreamFavorites(limit: 100000);
      final workId = _recordWorkId('manual', scope);
      for (final favorite in favorites) {
        if (favorite.workId != workId ||
            favorite.chapterKey.isNotEmpty ||
            favorite.payload['kind'] != 'manual') {
          continue;
        }
        final rawOrder = favorite.payload['work_order'];
        final workOrder = rawOrder is List
            ? rawOrder.whereType<String>().toList()
            : const <String>[];
        final rawSegments = favorite.payload['segment_order_by_work'];
        final segmentOrderByWork = <String, Iterable<String>>{};
        if (rawSegments is Map) {
          for (final entry in rawSegments.entries) {
            final key = entry.key;
            final value = entry.value;
            if (key is String && value is List) {
              segmentOrderByWork[key] = value.whereType<String>().toList();
            }
          }
        }
        return SeriesGuideManualState(
          workOrder: workOrder,
          segmentOrderByWork: segmentOrderByWork,
        );
      }
      return SeriesGuideManualState();
    } catch (_) {
      return SeriesGuideManualState();
    }
  }

  Future<bool> persistManualOrganization(
    SeriesGuideScope scope,
    SeriesGuideManualState state,
  ) async {
    try {
      final workId = _recordWorkId('manual', scope);
      if (state.isEmpty) {
        await repository.removeStreamFavorite(workId);
        return true;
      }
      await repository.addStreamFavorite(
        workId: workId,
        label: '手动整理',
        payload: <String, Object?>{
          'schema': 1,
          'kind': 'manual',
          'scope_kind': scope.kind.name,
          'scope_id': scope.id,
          'work_order': List<Object?>.from(state.workOrder),
          'segment_order_by_work': <String, Object?>{
            for (final entry in state.segmentOrderByWork.entries)
              entry.key: List<Object?>.from(entry.value),
          },
        },
        now: _clock(),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<SeriesPreference?> loadSeriesPreference(String localWorkId) {
    return repository.readSnapshot((view) => view.preference(localWorkId));
  }

  Future<SeriesGuideDocument?> buildInitialDocument(
    SeriesGuideScope scope,
  ) async {
    final confirmed = await loadConfirmedLibrary();
    final favorites = await repository.listStreamFavorites(limit: 100000);
    final works = <SeriesGuideWork>[];
    final segments = <SeriesGuideSegment>[];
    final seenWorkIds = <String>{};
    final seriesId = scope.kind == SeriesGuideScopeKind.series
        ? scope.id
        : null;
    final subSeriesId = scope.kind == SeriesGuideScopeKind.subSeries
        ? scope.id
        : null;
    bool included(String workId) =>
        scope.kind != SeriesGuideScopeKind.work || workId == scope.id;

    for (final work in confirmed) {
      if (!included(work.localWorkId) || !seenWorkIds.add(work.localWorkId)) {
        continue;
      }
      works.add(
        SeriesGuideWork(
          id: work.localWorkId,
          title: work.title,
          seriesId: seriesId,
          subSeriesId: subSeriesId,
          order: works.length,
        ),
      );
      final keys = work.confirmedEpisodeKeys.toList()
        ..sort((a, b) {
          final seasonA = work.seasonByEpisodeKey[a] ?? 1;
          final seasonB = work.seasonByEpisodeKey[b] ?? 1;
          if (seasonA != seasonB) return seasonA.compareTo(seasonB);
          final episodeA = work.episodeNumberByEpisodeKey[a] ?? (1 << 30);
          final episodeB = work.episodeNumberByEpisodeKey[b] ?? (1 << 30);
          if (episodeA != episodeB) return episodeA.compareTo(episodeB);
          return a.compareTo(b);
        });
      var order = 0;
      for (final episodeKey in keys) {
        if (!LogicalEpisodeKey.isValid(work.localWorkId, episodeKey)) {
          continue;
        }
        final title = work.episodeTitleByEpisodeKey[episodeKey]?.trim();
        final label = title == null || title.isEmpty ? episodeKey : title;
        segments.add(
          SeriesGuideSegment(
            id: '${work.localWorkId}::$episodeKey',
            workId: work.localWorkId,
            episode: LogicalEpisodeKey(work.localWorkId, episodeKey),
            chapter: MediaChapter(
              index: order,
              title: label,
              start: Duration.zero,
            ),
            kind: episodeKey.startsWith('sp_') ||
                    episodeKey.startsWith('sp-')
                ? SeriesGuideSegmentKind.special
                : SeriesGuideSegmentKind.episode,
            order: order,
          ),
        );
        order++;
      }
    }

    for (final favorite in favorites) {
      if (!favorite.workId.startsWith('bangumi:') ||
          favorite.chapterKey.isNotEmpty) {
        continue;
      }
      _rememberBangumiTitle(favorite);
      if (!included(favorite.workId) || !seenWorkIds.add(favorite.workId)) {
        continue;
      }
      final workId = favorite.workId;
      works.add(
        SeriesGuideWork(
          id: workId,
          title: _titleFromFavorite(favorite),
          seriesId: seriesId,
          subSeriesId: subSeriesId,
          order: works.length,
        ),
      );
      final subjectId = int.tryParse(workId.substring('bangumi:'.length));
      final catalog = subjectId == null
          ? null
          : bangumiStore?.readEpisodeCatalog(subjectId)?.value;
      final entries = catalog == null
          ? const <BangumiEpisodeEntry>[]
          : List<BangumiEpisodeEntry>.of(catalog.episodes)
        ..sort((a, b) {
          final order = a.order.compareTo(b.order);
          return order != 0 ? order : a.rawSort.compareTo(b.rawSort);
        });
      var order = 0;
      for (final entry in entries) {
        final segmentId = 'bangumi:$subjectId:ep:${entry.externalId}';
        if (!LogicalEpisodeKey.isValid(workId, segmentId)) continue;
        final title = entry.title.trim();
        final label = title.isEmpty ? entry.displayNumber : title;
        segments.add(
          SeriesGuideSegment(
            id: segmentId,
            workId: workId,
            episode: LogicalEpisodeKey(workId, segmentId),
            chapter: MediaChapter(
              index: order,
              title: label,
              start: Duration.zero,
            ),
            kind: entry.type == 0
                ? SeriesGuideSegmentKind.episode
                : SeriesGuideSegmentKind.special,
            order: order,
          ),
        );
        order++;
      }
    }
    if (works.isEmpty) return null;
    final document = SeriesGuideDocument(
      version: 1,
      works: works,
      segments: segments,
    );
    return validateSeriesGuide(document).isValid ? document : null;
  }
}

class SeriesGuideProductionView extends StatefulWidget {
  const SeriesGuideProductionView({
    super.key,
    required this.scope,
    required this.repository,
    this.bangumiStore,
    this.pickJsonFile,
    this.onOpenChapter,
    this.onOpenWork,
    this.onDocumentAccepted,
    this.onClose,
    this.previousVersion = 0,
    this.maxBytes = 256 * 1024,
    this.clock,
  });

  final SeriesGuideScope scope;
  final SqliteLibraryRepository repository;
  final BangumiDiscoveryStore? bangumiStore;
  final SeriesGuideJsonFilePicker? pickJsonFile;
  final SeriesGuideChapterOpenCallback? onOpenChapter;
  final SeriesGuideWorkOpenCallback? onOpenWork;
  final SeriesGuideDocumentAcceptedCallback? onDocumentAccepted;
  final VoidCallback? onClose;
  final int previousVersion;
  final int maxBytes;
  final DateTime Function()? clock;

  @override
  State<SeriesGuideProductionView> createState() =>
      _SeriesGuideProductionViewState();
}

class _SeriesGuideProductionViewState extends State<SeriesGuideProductionView> {
  late SeriesGuideSqliteRepositoryAdapter _adapter;
  SeriesGuideDocument? _initialDocument;
  bool _ready = false;
  String? _loadError;

  @override
  void initState() {
    super.initState();
    _adapter = SeriesGuideSqliteRepositoryAdapter(
      repository: widget.repository,
      bangumiStore: widget.bangumiStore,
      clock: widget.clock,
    );
    unawaited(_loadInitial());
  }

  @override
  void didUpdateWidget(covariant SeriesGuideProductionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.repository != widget.repository ||
        oldWidget.bangumiStore != widget.bangumiStore ||
        oldWidget.scope != widget.scope) {
      _adapter = SeriesGuideSqliteRepositoryAdapter(
        repository: widget.repository,
        bangumiStore: widget.bangumiStore,
        clock: widget.clock,
      );
      _ready = false;
      _initialDocument = null;
      _loadError = null;
      unawaited(_loadInitial());
    }
  }

  Future<void> _loadInitial() async {
    try {
      final document = await _adapter.buildInitialDocument(widget.scope);
      if (!mounted) return;
      setState(() {
        _initialDocument = document;
        _ready = true;
        _loadError = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _initialDocument = null;
        _ready = true;
        _loadError = '读取本机系列指南数据失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = VelaAppearanceScope.of(context);
    if (!_ready) {
      return ColoredBox(
        color: tokens.stageMaskColor,
        child: const Center(
          child: Text(
            '正在读取本机系列数据…',
            key: ValueKey<String>('series-guide-production-loading'),
            style: controlCenterSecondaryText,
          ),
        ),
      );
    }
    final binding = SeriesGuideBindingView(
      key: ValueKey<String>(
        'series-guide-production-${widget.scope.kind.name}-${widget.scope.id}',
      ),
      scope: widget.scope,
      pickJsonFile: widget.pickJsonFile,
      loadConfirmedLibrary: _adapter.loadConfirmedLibrary,
      loadFavorites: _adapter.loadFavorites,
      loadProgress: _adapter.loadProgress,
      loadLastPosition: _adapter.loadLastPosition,
      persistFavorite: _adapter.persistFavorite,
      persistProgress: _adapter.persistProgress,
      persistLastPosition: _adapter.persistLastPosition,
      loadManualOrganization: _adapter.loadManualOrganization,
      persistManualOrganization: _adapter.persistManualOrganization,
      onOpenChapter: widget.onOpenChapter,
      onOpenWork: widget.onOpenWork,
      onDocumentAccepted: widget.onDocumentAccepted,
      onClose: widget.onClose,
      previousVersion: widget.previousVersion,
      initialDocument: _initialDocument,
      maxBytes: widget.maxBytes,
    );
    if (_loadError == null) return binding;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
          child: Text(
            _loadError!,
            style: const TextStyle(
              color: kControlCenterWarning,
              fontSize: VelaTypographyTokens.label,
            ),
          ),
        ),
        Expanded(child: binding),
      ],
    );
  }
}
