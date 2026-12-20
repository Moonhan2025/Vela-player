import 'package:meta/meta.dart';

import '../playback/chapter_model.dart';
import 'library_records.dart';
import 'source_selection.dart';

const String seriesGuidePublicOrderRouteId = 'public-order';

enum SeriesGuideScopeKind { work, subSeries, series }

@immutable
final class SeriesGuideScope {
  SeriesGuideScope(this.kind, String id) : id = id.trim() {
    if (this.id.isEmpty) throw ArgumentError('Missing scope id');
  }

  final SeriesGuideScopeKind kind;
  final String id;

  @override
  bool operator ==(Object other) =>
      other is SeriesGuideScope && kind == other.kind && id == other.id;

  @override
  int get hashCode => Object.hash(kind, id);
}

enum SeriesGuideSegmentKind { episode, movie, special }

@immutable
final class SeriesGuideWork {
  SeriesGuideWork({
    required String id,
    required String title,
    this.subSeriesId,
    this.seriesId,
    this.order = 0,
  }) : id = id.trim(),
       title = title.trim() {
    if (this.id.isEmpty || this.title.isEmpty) {
      throw ArgumentError('Incomplete work');
    }
  }

  final String id;
  final String title;
  final String? subSeriesId;
  final String? seriesId;
  final int order;
}

@immutable
final class SeriesGuideSegment {
  SeriesGuideSegment({
    required String id,
    required String workId,
    required this.episode,
    this.chapter,
    this.kind = SeriesGuideSegmentKind.episode,
    this.optional = false,
    this.order = 0,
    this.stream,
  }) : id = id.trim(),
       workId = workId.trim() {
    if (this.id.isEmpty || this.workId.isEmpty) {
      throw ArgumentError('Incomplete segment');
    }
  }

  final String id;
  final String workId;
  final LogicalEpisodeKey episode;
  final MediaChapter? chapter;
  final SeriesGuideSegmentKind kind;
  final bool optional;
  final int order;
  final StreamIdentity? stream;
}

enum SeriesGuideRouteKind { main, alternate, movie }

@immutable
final class SeriesGuideRoute {
  SeriesGuideRoute({
    required String id,
    required this.scope,
    required Iterable<String> segmentIds,
    this.kind = SeriesGuideRouteKind.main,
    this.title,
  }) : id = id.trim(),
       segmentIds = List.unmodifiable(segmentIds) {
    if (this.id.isEmpty) throw ArgumentError('Missing route id');
  }

  final String id;
  final SeriesGuideScope scope;
  final List<String> segmentIds;
  final SeriesGuideRouteKind kind;
  final String? title;
}

enum SeriesGuideRelationKind { sequel, alternate, movie }

@immutable
final class SeriesGuideRelation {
  SeriesGuideRelation({
    required String fromWorkId,
    required String toWorkId,
    required this.kind,
  }) : fromWorkId = fromWorkId.trim(),
       toWorkId = toWorkId.trim() {
    if (this.fromWorkId.isEmpty || this.toWorkId.isEmpty) {
      throw ArgumentError('Incomplete relation');
    }
  }

  final String fromWorkId;
  final String toWorkId;
  final SeriesGuideRelationKind kind;
}

enum SeriesGuideExceptionKind { optional, required, skip, movieAlternate }

@immutable
final class SeriesGuideException {
  SeriesGuideException({
    required String id,
    required String segmentId,
    required this.kind,
  }) : id = id.trim(),
       segmentId = segmentId.trim() {
    if (this.id.isEmpty || this.segmentId.isEmpty) {
      throw ArgumentError('Incomplete exception');
    }
  }

  final String id;
  final String segmentId;
  final SeriesGuideExceptionKind kind;
}

@immutable
final class SeriesGuideLimits {
  const SeriesGuideLimits({
    this.maxWorks = 500,
    this.maxSegments = 2000,
    this.maxRoutes = 200,
    this.maxRouteLength = 1000,
    this.maxExceptions = 2000,
    this.maxRelations = 2000,
    this.maxNavigationSteps = 10000,
  });

  final int maxWorks;
  final int maxSegments;
  final int maxRoutes;
  final int maxRouteLength;
  final int maxExceptions;
  final int maxRelations;
  final int maxNavigationSteps;
}

enum SeriesGuideIssueKind {
  missingReference,
  duplicateId,
  conflictingRelation,
  conflictingException,
  cycle,
  versionRollback,
  versionConflict,
  limitExceeded,
  invalidData,
  currentNotFound,
}

@immutable
final class SeriesGuideIssue {
  const SeriesGuideIssue(this.kind, this.message);

  final SeriesGuideIssueKind kind;
  final String message;
}

@immutable
final class SeriesGuideValidation {
  SeriesGuideValidation(Iterable<SeriesGuideIssue> issues)
    : issues = List.unmodifiable(issues);

  final List<SeriesGuideIssue> issues;
  bool get isValid => issues.isEmpty;
}

@immutable
final class SeriesGuideDocument {
  SeriesGuideDocument({
    required this.version,
    Iterable<SeriesGuideWork> works = const [],
    Iterable<SeriesGuideSegment> segments = const [],
    Iterable<SeriesGuideRoute> routes = const [],
    Iterable<SeriesGuideRelation> relations = const [],
    Iterable<SeriesGuideException> exceptions = const [],
    this.limits = const SeriesGuideLimits(),
  }) : works = List.unmodifiable(works),
       segments = List.unmodifiable(segments),
       routes = List.unmodifiable(routes),
       relations = List.unmodifiable(relations),
       exceptions = List.unmodifiable(exceptions);

  final int version;
  final List<SeriesGuideWork> works;
  final List<SeriesGuideSegment> segments;
  final List<SeriesGuideRoute> routes;
  final List<SeriesGuideRelation> relations;
  final List<SeriesGuideException> exceptions;
  final SeriesGuideLimits limits;

  SeriesGuideValidation validate({int? previousVersion}) =>
      validateSeriesGuide(this, previousVersion: previousVersion);
}

SeriesGuideValidation validateSeriesGuide(
  SeriesGuideDocument document, {
  int? previousVersion,
}) {
  final issues = <SeriesGuideIssue>[];
  void add(SeriesGuideIssueKind kind, String message) {
    issues.add(SeriesGuideIssue(kind, message));
  }

  if (document.version <= 0) add(SeriesGuideIssueKind.invalidData, '指南版本无效');
  if (previousVersion != null) {
    if (document.version < previousVersion) {
      add(SeriesGuideIssueKind.versionRollback, '指南版本不能回退');
    } else if (document.version == previousVersion) {
      add(SeriesGuideIssueKind.versionConflict, '指南版本冲突，必须递增');
    }
  }
  final limits = document.limits;
  if (document.works.length > limits.maxWorks) {
    add(SeriesGuideIssueKind.limitExceeded, '作品数量超过上限');
  }
  if (document.segments.length > limits.maxSegments) {
    add(SeriesGuideIssueKind.limitExceeded, '分段数量超过上限');
  }
  if (document.routes.length > limits.maxRoutes) {
    add(SeriesGuideIssueKind.limitExceeded, '路线数量超过上限');
  }
  if (document.exceptions.length > limits.maxExceptions) {
    add(SeriesGuideIssueKind.limitExceeded, '例外数量超过上限');
  }
  if (document.relations.length > limits.maxRelations) {
    add(SeriesGuideIssueKind.limitExceeded, '关系数量超过上限');
  }

  final workIds = <String>{};
  for (final work in document.works) {
    if (!workIds.add(work.id)) {
      add(SeriesGuideIssueKind.duplicateId, '作品 ID 重复：${work.id}');
    }
  }

  final segmentIds = <String>{};
  for (final segment in document.segments) {
    if (!segmentIds.add(segment.id)) {
      add(SeriesGuideIssueKind.duplicateId, '分段 ID 重复：${segment.id}');
    }
    if (!workIds.contains(segment.workId)) {
      add(
        SeriesGuideIssueKind.missingReference,
        '分段 ${segment.id} 引用不存在的作品 ${segment.workId}',
      );
    }
    if (segment.stream != null && segment.stream!.episode != segment.episode) {
      add(SeriesGuideIssueKind.invalidData, '分段 ${segment.id} 的流身份与章节不一致');
    }
  }

  final routeIds = <String>{};
  for (final route in document.routes) {
    if (route.id == seriesGuidePublicOrderRouteId) {
      add(SeriesGuideIssueKind.invalidData, '路线 ID 与公开顺序保留标识冲突');
    }
    if (!routeIds.add(route.id)) {
      add(SeriesGuideIssueKind.duplicateId, '路线 ID 重复：${route.id}');
    }
    if (route.segmentIds.length > limits.maxRouteLength) {
      add(SeriesGuideIssueKind.limitExceeded, '路线 ${route.id} 长度超过上限');
    }
    switch (route.scope.kind) {
      case SeriesGuideScopeKind.work:
        if (!workIds.contains(route.scope.id)) {
          add(
            SeriesGuideIssueKind.missingReference,
            '路线 ${route.id} 引用不存在的作品范围 ${route.scope.id}',
          );
        }
      case SeriesGuideScopeKind.subSeries:
        if (!document.works.any((work) => work.subSeriesId == route.scope.id)) {
          add(
            SeriesGuideIssueKind.missingReference,
            '路线 ${route.id} 引用不存在的子系列范围 ${route.scope.id}',
          );
        }
      case SeriesGuideScopeKind.series:
        if (!document.works.any((work) => work.seriesId == route.scope.id)) {
          add(
            SeriesGuideIssueKind.missingReference,
            '路线 ${route.id} 引用不存在的系列范围 ${route.scope.id}',
          );
        }
    }
    for (final segmentId in route.segmentIds) {
      if (!segmentIds.contains(segmentId)) {
        add(
          SeriesGuideIssueKind.missingReference,
          '路线 ${route.id} 引用不存在的分段 $segmentId',
        );
      }
    }
  }

  final relationKinds = <String, SeriesGuideRelationKind>{};
  for (final relation in document.relations) {
    if (!workIds.contains(relation.fromWorkId)) {
      add(
        SeriesGuideIssueKind.missingReference,
        '关系引用不存在的作品 ${relation.fromWorkId}',
      );
    }
    if (!workIds.contains(relation.toWorkId)) {
      add(
        SeriesGuideIssueKind.missingReference,
        '关系引用不存在的作品 ${relation.toWorkId}',
      );
    }
    final low = relation.fromWorkId.compareTo(relation.toWorkId) <= 0
        ? relation.fromWorkId
        : relation.toWorkId;
    final high = relation.fromWorkId.compareTo(relation.toWorkId) <= 0
        ? relation.toWorkId
        : relation.fromWorkId;
    final pairKey = '$low\u0000$high';
    if (relationKinds.containsKey(pairKey)) {
      add(SeriesGuideIssueKind.conflictingRelation, '作品关系冲突：$low / $high');
    } else {
      relationKinds[pairKey] = relation.kind;
    }
  }

  final adjacency = <String, Set<String>>{
    for (final id in workIds) id: <String>{},
  };
  final indegree = <String, int>{for (final id in workIds) id: 0};
  for (final relation in document.relations) {
    if (relation.kind != SeriesGuideRelationKind.sequel ||
        !workIds.contains(relation.fromWorkId) ||
        !workIds.contains(relation.toWorkId)) {
      continue;
    }
    if (adjacency[relation.fromWorkId]!.add(relation.toWorkId)) {
      indegree[relation.toWorkId] = indegree[relation.toWorkId]! + 1;
    }
  }
  final queue = <String>[
    for (final entry in indegree.entries)
      if (entry.value == 0) entry.key,
  ];
  var processed = 0;
  var head = 0;
  while (head < queue.length) {
    final node = queue[head++];
    processed++;
    for (final next in adjacency[node]!) {
      final remaining = indegree[next]! - 1;
      indegree[next] = remaining;
      if (remaining == 0) queue.add(next);
    }
  }
  if (processed < workIds.length) {
    add(SeriesGuideIssueKind.cycle, '作品续接关系存在循环');
  }

  final exceptionIds = <String>{};
  final exceptionKinds = <String, SeriesGuideExceptionKind>{};
  for (final exception in document.exceptions) {
    if (!exceptionIds.add(exception.id)) {
      add(SeriesGuideIssueKind.duplicateId, '例外 ID 重复：${exception.id}');
    }
    if (!segmentIds.contains(exception.segmentId)) {
      add(
        SeriesGuideIssueKind.missingReference,
        '例外 ${exception.id} 引用不存在的分段 ${exception.segmentId}',
      );
    }
    if (exceptionKinds.containsKey(exception.segmentId)) {
      add(
        SeriesGuideIssueKind.conflictingException,
        '分段 ${exception.segmentId} 的例外冲突',
      );
    } else {
      exceptionKinds[exception.segmentId] = exception.kind;
    }
  }
  return SeriesGuideValidation(issues);
}

@immutable
final class SeriesGuideProgress {
  SeriesGuideProgress({
    Map<SeriesGuideScope, Set<String>> watched = const {},
    Map<SeriesGuideScope, String> selectedRoutes = const {},
  }) : _watched = Map.unmodifiable({
         for (final entry in watched.entries)
           entry.key: Set<String>.unmodifiable(entry.value),
       }),
       _selectedRoutes = Map.unmodifiable(selectedRoutes);

  final Map<SeriesGuideScope, Set<String>> _watched;
  final Map<SeriesGuideScope, String> _selectedRoutes;

  Set<String> watchedIn(SeriesGuideScope scope) =>
      _watched[scope] ?? const <String>{};

  bool isWatched(SeriesGuideScope scope, String segmentId) =>
      watchedIn(scope).contains(segmentId);

  String? selectedRouteFor(SeriesGuideScope scope) => _selectedRoutes[scope];

  bool hasHistory(SeriesGuideScope scope) =>
      watchedIn(scope).isNotEmpty || _selectedRoutes.containsKey(scope);

  SeriesGuideProgress markWatched(SeriesGuideScope scope, String segmentId) {
    final next = <SeriesGuideScope, Set<String>>{
      for (final entry in _watched.entries) entry.key: {...entry.value},
    };
    (next[scope] ??= <String>{}).add(segmentId);
    return SeriesGuideProgress(watched: next, selectedRoutes: _selectedRoutes);
  }

  SeriesGuideProgress selectRoute(SeriesGuideScope scope, String routeId) =>
      SeriesGuideProgress(
        watched: _watched,
        selectedRoutes: {..._selectedRoutes, scope: routeId},
      );
}

@immutable
final class SeriesGuideLibraryState {
  SeriesGuideLibraryState({Iterable<String> ownedSegmentIds = const []})
    : ownedSegmentIds = Set.unmodifiable(ownedSegmentIds);

  final Set<String> ownedSegmentIds;

  bool owns(String segmentId) => ownedSegmentIds.contains(segmentId);
}

@immutable
final class SeriesGuidePosition {
  SeriesGuidePosition({
    required this.scope,
    required String segmentId,
    this.routeId,
    this.routeIndex,
    this.chapter,
  }) : segmentId = segmentId.trim() {
    if (this.segmentId.isEmpty) throw ArgumentError('Missing segment id');
    if (routeIndex != null && routeIndex! < 0) {
      throw ArgumentError('Invalid route index');
    }
  }

  final SeriesGuideScope scope;
  final String segmentId;
  final String? routeId;
  final int? routeIndex;
  final MediaChapter? chapter;
}

@immutable
final class SeriesGuideCandidate {
  const SeriesGuideCandidate({
    required this.index,
    required this.segmentId,
    required this.workId,
    required this.episode,
    required this.chapter,
    required this.kind,
    required this.optional,
    required this.watched,
    required this.owned,
    required this.admissible,
    required this.candidate,
    required this.movieAlternate,
  });

  final int index;
  final String segmentId;
  final String workId;
  final LogicalEpisodeKey episode;
  final MediaChapter? chapter;
  final SeriesGuideSegmentKind kind;
  final bool optional;
  final bool watched;
  final bool owned;
  final bool admissible;
  final bool candidate;
  final bool movieAlternate;
}

@immutable
final class SeriesGuideRouteOption {
  const SeriesGuideRouteOption({
    required this.routeId,
    required this.kind,
    this.title,
    this.isPublicOrderFallback = false,
  });

  final String routeId;
  final SeriesGuideRouteKind? kind;
  final String? title;
  final bool isPublicOrderFallback;
}

@immutable
final class SeriesGuideJumpTarget {
  const SeriesGuideJumpTarget({
    required this.scope,
    required this.routeId,
    required this.routeIndex,
    required this.segmentId,
    required this.workId,
    required this.episode,
    required this.chapter,
    required this.crossWork,
    required this.movieAlternate,
    required this.requiresExplicitConfirmation,
    required this.autoAdvanceAllowed,
    required this.ordinaryNextEpisode,
  });

  final SeriesGuideScope scope;
  final String routeId;
  final int routeIndex;
  final String segmentId;
  final String workId;
  final LogicalEpisodeKey episode;
  final MediaChapter? chapter;
  final bool crossWork;
  final bool movieAlternate;
  final bool requiresExplicitConfirmation;
  final bool autoAdvanceAllowed;
  final bool ordinaryNextEpisode;
}

enum SeriesGuideNavigationKind { next, routeReview, completed, blocked }

@immutable
final class SeriesGuideNavigationResult {
  SeriesGuideNavigationResult({
    required this.kind,
    this.target,
    Iterable<SeriesGuideCandidate> candidates = const [],
    Iterable<SeriesGuideRouteOption> routeOptions = const [],
    this.returnToCurrentChapter,
    this.crossWork = false,
    this.requiresExplicitConfirmation = false,
    this.autoAdvanceAllowed = false,
    this.usedPublicOrderFallback = false,
    this.routeId,
    Iterable<SeriesGuideIssue> issues = const [],
  }) : candidates = List.unmodifiable(candidates),
       routeOptions = List.unmodifiable(routeOptions),
       issues = List.unmodifiable(issues);

  final SeriesGuideNavigationKind kind;
  final SeriesGuideJumpTarget? target;
  final List<SeriesGuideCandidate> candidates;
  final List<SeriesGuideRouteOption> routeOptions;
  final SeriesGuideJumpTarget? returnToCurrentChapter;
  final bool crossWork;
  final bool requiresExplicitConfirmation;
  final bool autoAdvanceAllowed;
  final bool usedPublicOrderFallback;
  final String? routeId;
  final List<SeriesGuideIssue> issues;
}

List<String> seriesGuidePublicOrder(
  SeriesGuideDocument document,
  SeriesGuideScope scope,
) {
  final works =
      document.works.where((work) {
        return switch (scope.kind) {
          SeriesGuideScopeKind.work => work.id == scope.id,
          SeriesGuideScopeKind.subSeries => work.subSeriesId == scope.id,
          SeriesGuideScopeKind.series => work.seriesId == scope.id,
        };
      }).toList()..sort((a, b) {
        final order = a.order.compareTo(b.order);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
  final byWork = <String, List<SeriesGuideSegment>>{};
  for (final segment in document.segments) {
    (byWork[segment.workId] ??= <SeriesGuideSegment>[]).add(segment);
  }
  for (final segments in byWork.values) {
    segments.sort((a, b) {
      final order = a.order.compareTo(b.order);
      return order != 0 ? order : a.id.compareTo(b.id);
    });
  }
  return [
    for (final work in works)
      for (final segment in byWork[work.id] ?? const <SeriesGuideSegment>[])
        segment.id,
  ];
}

SeriesGuideNavigationResult navigateSeriesGuide({
  required SeriesGuideDocument document,
  required SeriesGuideScope scope,
  SeriesGuideProgress? progress,
  SeriesGuideLibraryState? library,
  SeriesGuidePosition? current,
  String? selectedRouteId,
  StreamAdmissionPolicy? admission,
  int? maxSteps,
}) {
  final validation = validateSeriesGuide(document);
  if (!validation.isValid) {
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.blocked,
      issues: validation.issues,
    );
  }
  final state = progress ?? SeriesGuideProgress();
  final owned = library ?? SeriesGuideLibraryState();
  final policy = admission ?? StreamAdmissionPolicy();
  final stepLimit = maxSteps ?? document.limits.maxNavigationSteps;
  if (stepLimit <= 0) {
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.blocked,
      issues: const [
        SeriesGuideIssue(SeriesGuideIssueKind.limitExceeded, '导航步数上限无效'),
      ],
    );
  }
  if (current != null && current.scope != scope) {
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.blocked,
      issues: const [
        SeriesGuideIssue(SeriesGuideIssueKind.currentNotFound, '当前章节不属于所选追踪范围'),
      ],
    );
  }

  final routes = document.routes
      .where((route) => route.scope == scope)
      .toList();
  final chosenRouteRaw = selectedRouteId ?? state.selectedRouteFor(scope);
  final firstTime = !state.hasHistory(scope) && current == null;
  if (firstTime &&
      chosenRouteRaw == null &&
      (routes.length > 1 ||
          routes.any((route) => route.kind != SeriesGuideRouteKind.main))) {
    final options = <SeriesGuideRouteOption>[
      for (final route in routes)
        SeriesGuideRouteOption(
          routeId: route.id,
          kind: route.kind,
          title: route.title,
        ),
      const SeriesGuideRouteOption(
        routeId: seriesGuidePublicOrderRouteId,
        kind: null,
        title: '公开顺序',
        isPublicOrderFallback: true,
      ),
    ];
    final publicSequence = seriesGuidePublicOrder(document, scope);
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.routeReview,
      candidates: _buildCandidates(
        document,
        publicSequence,
        state,
        owned,
        policy,
        scope,
      ),
      routeOptions: options,
      autoAdvanceAllowed: false,
    );
  }

  final routeOptions = <SeriesGuideRouteOption>[
    for (final route in routes)
      SeriesGuideRouteOption(
        routeId: route.id,
        kind: route.kind,
        title: route.title,
      ),
    const SeriesGuideRouteOption(
      routeId: seriesGuidePublicOrderRouteId,
      kind: null,
      title: '公开顺序',
      isPublicOrderFallback: true,
    ),
  ];

  String resolvedRouteId;
  bool usedPublicOrder;
  List<String> sequence;
  if (chosenRouteRaw == null ||
      chosenRouteRaw == seriesGuidePublicOrderRouteId) {
    resolvedRouteId = seriesGuidePublicOrderRouteId;
    usedPublicOrder = true;
    sequence = seriesGuidePublicOrder(document, scope);
  } else {
    SeriesGuideRoute? route;
    for (final candidate in routes) {
      if (candidate.id == chosenRouteRaw) {
        route = candidate;
        break;
      }
    }
    if (route == null) {
      return SeriesGuideNavigationResult(
        kind: SeriesGuideNavigationKind.blocked,
        routeOptions: routeOptions,
        issues: [
          SeriesGuideIssue(
            SeriesGuideIssueKind.missingReference,
            '路线不存在：$chosenRouteRaw',
          ),
        ],
      );
    }
    resolvedRouteId = route.id;
    usedPublicOrder = false;
    sequence = route.segmentIds;
  }
  if (sequence.length > stepLimit) {
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.blocked,
      routeOptions: routeOptions,
      routeId: resolvedRouteId,
      usedPublicOrderFallback: usedPublicOrder,
      issues: const [
        SeriesGuideIssue(SeriesGuideIssueKind.limitExceeded, '路线长度超过导航上限'),
      ],
    );
  }

  final segmentById = {
    for (final segment in document.segments) segment.id: segment,
  };
  final candidates = _buildCandidates(
    document,
    sequence,
    state,
    owned,
    policy,
    scope,
  );
  final candidateByIndex = {
    for (final candidate in candidates) candidate.index: candidate,
  };

  int? currentIndex;
  if (current != null) {
    final resolved = _resolveCurrentIndex(sequence, current, resolvedRouteId);
    if (resolved == null) {
      return SeriesGuideNavigationResult(
        kind: SeriesGuideNavigationKind.blocked,
        candidates: candidates,
        routeOptions: routeOptions,
        routeId: resolvedRouteId,
        usedPublicOrderFallback: usedPublicOrder,
        issues: const [
          SeriesGuideIssue(SeriesGuideIssueKind.currentNotFound, '当前章节不在导航序列中'),
        ],
      );
    }
    currentIndex = resolved;
  }

  SeriesGuideJumpTarget? returnTarget;
  if (current != null && currentIndex != null) {
    final segment = segmentById[sequence[currentIndex]]!;
    final flags = _effectiveFlags(segment, document);
    returnTarget = SeriesGuideJumpTarget(
      scope: scope,
      routeId: resolvedRouteId,
      routeIndex: currentIndex,
      segmentId: segment.id,
      workId: segment.workId,
      episode: segment.episode,
      chapter: current.chapter ?? segment.chapter,
      crossWork: false,
      movieAlternate: flags.movieAlternate,
      requiresExplicitConfirmation: false,
      autoAdvanceAllowed: false,
      ordinaryNextEpisode: false,
    );
  }

  final start = currentIndex == null ? 0 : currentIndex + 1;
  SeriesGuideCandidate? nextCandidate;
  for (var index = start; index < sequence.length; index++) {
    final candidate = candidateByIndex[index];
    if (candidate != null && candidate.candidate) {
      nextCandidate = candidate;
      break;
    }
  }
  if (nextCandidate == null) {
    return SeriesGuideNavigationResult(
      kind: SeriesGuideNavigationKind.completed,
      candidates: candidates,
      routeOptions: routeOptions,
      returnToCurrentChapter: returnTarget,
      routeId: resolvedRouteId,
      usedPublicOrderFallback: usedPublicOrder,
    );
  }

  final targetSegment = segmentById[nextCandidate.segmentId]!;
  final sourceWorkId = currentIndex != null
      ? segmentById[sequence[currentIndex]]!.workId
      : (scope.kind == SeriesGuideScopeKind.work ? scope.id : null);
  final crossWork =
      sourceWorkId != null && sourceWorkId != targetSegment.workId;
  final movieAlternate = nextCandidate.movieAlternate;
  final requiresExplicit = crossWork || movieAlternate;
  final autoAdvance = !requiresExplicit;
  final ordinaryNext =
      autoAdvance &&
      !crossWork &&
      !movieAlternate &&
      nextCandidate.kind == SeriesGuideSegmentKind.episode;
  final target = SeriesGuideJumpTarget(
    scope: scope,
    routeId: resolvedRouteId,
    routeIndex: nextCandidate.index,
    segmentId: nextCandidate.segmentId,
    workId: targetSegment.workId,
    episode: targetSegment.episode,
    chapter: targetSegment.chapter,
    crossWork: crossWork,
    movieAlternate: movieAlternate,
    requiresExplicitConfirmation: requiresExplicit,
    autoAdvanceAllowed: autoAdvance,
    ordinaryNextEpisode: ordinaryNext,
  );
  return SeriesGuideNavigationResult(
    kind: SeriesGuideNavigationKind.next,
    target: target,
    candidates: candidates,
    routeOptions: routeOptions,
    returnToCurrentChapter: returnTarget,
    crossWork: crossWork,
    requiresExplicitConfirmation: requiresExplicit,
    autoAdvanceAllowed: autoAdvance,
    routeId: resolvedRouteId,
    usedPublicOrderFallback: usedPublicOrder,
  );
}

List<SeriesGuideCandidate> _buildCandidates(
  SeriesGuideDocument document,
  List<String> sequence,
  SeriesGuideProgress progress,
  SeriesGuideLibraryState library,
  StreamAdmissionPolicy admission,
  SeriesGuideScope scope,
) {
  final segmentById = {
    for (final segment in document.segments) segment.id: segment,
  };
  final result = <SeriesGuideCandidate>[];
  for (var index = 0; index < sequence.length; index++) {
    final segment = segmentById[sequence[index]];
    if (segment == null) continue;
    final flags = _effectiveFlags(segment, document);
    if (flags.skip) continue;
    final stream = segment.stream;
    final admissible =
        stream == null ||
        (stream.episode == segment.episode && admission.isAdmissible(stream));
    final watched = progress.isWatched(scope, segment.id);
    final owned = library.owns(segment.id);
    final isCandidate = admissible && !watched && !flags.optional;
    result.add(
      SeriesGuideCandidate(
        index: index,
        segmentId: segment.id,
        workId: segment.workId,
        episode: segment.episode,
        chapter: segment.chapter,
        kind: segment.kind,
        optional: flags.optional,
        watched: watched,
        owned: owned,
        admissible: admissible,
        candidate: isCandidate,
        movieAlternate: flags.movieAlternate,
      ),
    );
  }
  return result;
}

({bool skip, bool optional, bool movieAlternate}) _effectiveFlags(
  SeriesGuideSegment segment,
  SeriesGuideDocument document,
) {
  SeriesGuideException? exception;
  for (final item in document.exceptions) {
    if (item.segmentId == segment.id) {
      exception = item;
      break;
    }
  }
  final skip = exception?.kind == SeriesGuideExceptionKind.skip;
  final required = exception?.kind == SeriesGuideExceptionKind.required;
  final optional =
      (segment.optional ||
          exception?.kind == SeriesGuideExceptionKind.optional) &&
      !required;
  final movieAlternate =
      segment.kind == SeriesGuideSegmentKind.movie ||
      exception?.kind == SeriesGuideExceptionKind.movieAlternate;
  return (skip: skip, optional: optional, movieAlternate: movieAlternate);
}

int? _resolveCurrentIndex(
  List<String> sequence,
  SeriesGuidePosition current,
  String resolvedRouteId,
) {
  final routeMatches =
      current.routeId == null || current.routeId == resolvedRouteId;
  final index = current.routeIndex;
  if (routeMatches &&
      index != null &&
      index >= 0 &&
      index < sequence.length &&
      sequence[index] == current.segmentId) {
    return index;
  }
  final matches = <int>[
    for (var i = 0; i < sequence.length; i++)
      if (sequence[i] == current.segmentId) i,
  ];
  return matches.length == 1 ? matches.single : null;
}
