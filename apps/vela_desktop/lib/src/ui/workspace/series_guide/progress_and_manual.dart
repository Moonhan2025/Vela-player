import 'dart:async';

import 'package:flutter/foundation.dart' show ValueChanged, VoidCallback;
import 'package:vela_core/vela_core.dart';

import 'models_and_preview.dart';

/// Resolves a tap against the current document and local confirmations.
/// Created at dispatch time so scope changes cannot leave stale callbacks.
final class GuidePlayback {
  const GuidePlayback({
    required this.scope,
    required this.document,
    required this.confirmedWorks,
    required this.favorites,
    required this.recordPosition,
    required this.showNotice,
    required this.onOpenChapter,
    required this.onOpenWork,
  });

  final SeriesGuideScope scope;
  final SeriesGuideDocument? document;
  final List<SeriesGuideConfirmedWork> confirmedWorks;
  final Map<SeriesGuideScope, bool> favorites;
  final ValueChanged<SeriesGuidePosition> recordPosition;
  final ValueChanged<String> showNotice;
  final SeriesGuideChapterOpenCallback? onOpenChapter;
  final SeriesGuideWorkOpenCallback? onOpenWork;

  SeriesGuideConfirmedWork? _confirmedForWork(String guideWorkId) {
    for (final confirmed in confirmedWorks) {
      if (confirmed.localWorkId == guideWorkId) return confirmed;
    }
    return null;
  }

  SeriesGuideSegment? _segmentById(String segmentId) {
    final document = this.document;
    if (document == null) return null;
    for (final segment in document.segments) {
      if (segment.id == segmentId) return segment;
    }
    return null;
  }

  void handlePlayCandidate(SeriesGuideCandidate candidate) {
    final localWorkId = _resolveChapterWorkId(
      candidate.workId,
      candidate.episode.episodeKey,
    );
    if (localWorkId == null) {
      showNotice('该章节尚未关联本地已确认条目');
      return;
    }
    final segment = _segmentById(candidate.segmentId);
    final chapter = candidate.chapter ?? segment?.chapter;
    final request = SeriesGuideChapterOpenRequest(
      scope: scope,
      localWorkId: localWorkId,
      segmentId: candidate.segmentId,
      episodeKey: candidate.episode.episodeKey,
      chapter: chapter,
      explicitCrossWork: false,
    );
    recordPosition(
      SeriesGuidePosition(
        scope: scope,
        segmentId: candidate.segmentId,
        chapter: chapter,
      ),
    );
    unawaited(_openChapter(request));
  }

  void handlePlayTarget(SeriesGuideJumpTarget target) {
    final localWorkId = _resolveChapterWorkId(
      target.workId,
      target.episode.episodeKey,
    );
    if (localWorkId == null) {
      showNotice('该章节尚未关联本地已确认条目');
      return;
    }
    final request = SeriesGuideChapterOpenRequest(
      scope: scope,
      localWorkId: localWorkId,
      segmentId: target.segmentId,
      episodeKey: target.episode.episodeKey,
      chapter: target.chapter,
      routeId: target.routeId,
      routeIndex: target.routeIndex,
      explicitCrossWork: target.requiresExplicitConfirmation,
    );
    recordPosition(
      SeriesGuidePosition(
        scope: scope,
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
        favorites[SeriesGuideScope(SeriesGuideScopeKind.work, guideWorkId)] ??
        false;
    if (!followed) return null;
    final document = this.document;
    if (document == null ||
        !document.works.any((work) => work.id == guideWorkId)) {
      return null;
    }
    return guideWorkId;
  }

  Future<void> _openChapter(SeriesGuideChapterOpenRequest request) async {
    final callback = onOpenChapter;
    if (callback == null) return;
    try {
      await callback(request);
    } catch (_) {
      showNotice('打开章节失败，请重试');
    }
  }

  void handleOpenWork(String guideWorkId) {
    final confirmed = _confirmedForWork(guideWorkId);
    final followed =
        favorites[SeriesGuideScope(SeriesGuideScopeKind.work, guideWorkId)] ??
        false;
    final localWorkId = confirmed != null
        ? confirmed.localWorkId
        : (followed &&
              document != null &&
              document!.works.any((work) => work.id == guideWorkId))
        ? guideWorkId
        : null;
    if (localWorkId == null) {
      showNotice('该作品尚未关联本地已确认条目');
      return;
    }
    final callback = onOpenWork;
    if (callback == null) return;
    unawaited(_openWork(localWorkId));
  }

  Future<void> _openWork(String localWorkId) async {
    try {
      await onOpenWork!(localWorkId);
    } catch (_) {
      showNotice('打开作品失败，请重试');
    }
  }
}

/// Owns manual ordering and undo history for one binding State.
final class GuideManualOrganization {
  GuideManualOrganization({
    required this.readScope,
    required this.readDocument,
    required this.readPersister,
    required this.isMounted,
    required this.update,
  });

  final SeriesGuideScope Function() readScope;
  final SeriesGuideDocument? Function() readDocument;
  final SeriesGuideManualPersister? Function() readPersister;
  final bool Function() isMounted;
  final void Function(VoidCallback change, String? notice) update;
  final Map<SeriesGuideScope, SeriesGuideManualState> _manualByScope =
      <SeriesGuideScope, SeriesGuideManualState>{};
  final List<_ManualUndoEntry> _manualUndoStack = <_ManualUndoEntry>[];

  bool get canUndo => _manualUndoStack.isNotEmpty;
  void clearUndo() => _manualUndoStack.clear();
  bool contains(SeriesGuideScope scope) => _manualByScope.containsKey(scope);

  void load(SeriesGuideScope scope, SeriesGuideManualState? state) {
    if (state == null) {
      _manualByScope.remove(scope);
    } else {
      _manualByScope[scope] = state;
    }
  }

  SeriesGuideDocument ordered(SeriesGuideDocument document, SeriesGuideScope scope) =>
      _applyManual(document, scope, _manualStateFor(scope));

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

  void moveWork(String workId, int delta) {
    final document = readDocument();
    if (document == null) return;
    final current = _manualStateFor(readScope());
    final effective = _applyManual(document, readScope(), current);
    final ids = _scopeWorksOrdered(
      effective,
      readScope(),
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

  void moveSegment(String workId, String segmentId, int delta) {
    final document = readDocument();
    if (document == null) return;
    final current = _manualStateFor(readScope());
    final effective = _applyManual(document, readScope(), current);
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
    final scope = readScope();
    final previous = _manualStateFor(scope);
    final entry = _ManualUndoEntry(scope: scope, previous: previous);
    update(() {
      _manualByScope[scope] = next;
      _manualUndoStack.add(entry);
    }, null);
    final persister = readPersister();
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
      ok = await readPersister()!(scope, next);
    } catch (_) {
      ok = false;
    }
    if (!isMounted() || ok) return;
    if (!identical(_manualByScope[scope], next)) return;
    update(() {
      if (previous.isEmpty) {
        _manualByScope.remove(scope);
      } else {
        _manualByScope[scope] = previous;
      }
      _manualUndoStack.remove(entry);
    }, '整理保存失败，已恢复原状态');
  }

  void undoManual() {
    if (_manualUndoStack.isEmpty) return;
    final entry = _manualUndoStack.removeLast();
    final scope = entry.scope;
    final current = _manualStateFor(scope);
    update(() {
      if (entry.previous.isEmpty) {
        _manualByScope.remove(scope);
      } else {
        _manualByScope[scope] = entry.previous;
      }
    }, null);
    final persister = readPersister();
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
      ok = await readPersister()!(scope, previous);
    } catch (_) {
      ok = false;
    }
    if (!isMounted() || ok) return;
    update(() {
      _manualByScope[scope] = revertedFrom;
      _manualUndoStack.add(entry);
    }, '撤销保存失败，已恢复原状态');
  }
}

final class _ManualUndoEntry {
  const _ManualUndoEntry({required this.scope, required this.previous});

  final SeriesGuideScope scope;
  final SeriesGuideManualState previous;
}
