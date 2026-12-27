import 'dart:async';

// ignore: deprecated_member_use
import 'package:flutter/foundation.dart' show VoidCallback;

import '../../motion/vela_matched_poster_flight.dart';
import '../work_detail_view.dart';

typedef DetailWorkModelTransform =
    WorkDetailViewModel Function(WorkDetailViewModel current);

/// Merged state patch flushed into [StreamWorkspace] in a single `setState`.
final class DetailTransitionPatch {
  const DetailTransitionPatch({
    this.model, this.enabledOnlineSourceCount, this.hasConfiguredSources,
    this.selectedChapterKey, this.clearWorkAbort,
  });

  final WorkDetailViewModel? model;
  final int? enabledOnlineSourceCount;
  final bool? hasConfiguredSources;
  final String? selectedChapterKey;
  final Completer<void>? clearWorkAbort;

  bool get isEmpty =>
      model == null && enabledOnlineSourceCount == null &&
      hasConfiguredSources == null && selectedChapterKey == null &&
      clearWorkAbort == null;

  DetailTransitionPatch merge({
    WorkDetailViewModel? model, int? enabledOnlineSourceCount,
    bool? hasConfiguredSources, String? selectedChapterKey, Completer<void>? clearWorkAbort,
  }) => DetailTransitionPatch(
    model: model ?? this.model,
    enabledOnlineSourceCount: enabledOnlineSourceCount ?? this.enabledOnlineSourceCount,
    hasConfiguredSources: hasConfiguredSources ?? this.hasConfiguredSources,
    selectedChapterKey: selectedChapterKey ?? this.selectedChapterKey,
    clearWorkAbort: clearWorkAbort ?? this.clearWorkAbort,
  );
}

/// Batches intermediate detail updates while a matched poster flight is active.
///
/// Async loaders still start at `t = 0 ms`; UI commits merge in-memory and
/// flush once in [VelaPosterFlightController.whenSettled]. When no flight is
/// active, commits run synchronously with zero deferral.
final class DetailTransitionGate {
  int? _generation;
  VelaPosterFlightController? _flight;
  bool Function(int generation)? _canFlush;
  void Function(DetailTransitionPatch patch)? _commit;
  bool _flushQueued = false;
  bool _disposed = false;
  DetailTransitionPatch? _pending;
  final List<VoidCallback> _settledActions = <VoidCallback>[];

  void beginGeneration(int generation, VelaPosterFlightController? flight, {
    required bool Function(int generation) canFlush,
    required void Function(DetailTransitionPatch patch) commit,
  }) {
    cancelGeneration();
    _generation = generation; _flight = flight; _canFlush = canFlush; _commit = commit;
  }

  void cancelGeneration() {
    _generation = null;
    _flight = null;
    _canFlush = null;
    _commit = null;
    _flushQueued = false;
    _pending = null;
    _settledActions.clear();
  }

  void dispose() {
    _disposed = true;
    cancelGeneration();
  }

  bool isDeferring(int generation) =>
      !_disposed && _generation == generation && (_flight?.isTransitioning ?? false);

  WorkDetailViewModel? latestModelFor(int generation, WorkDetailViewModel? liveModel) =>
      _generation == generation ? (_pending?.model ?? liveModel) : liveModel;

  void runWhenSettled(int generation, {required bool Function() canRun, required VoidCallback action}) {
    if (_disposed || _generation != generation) return;
    if (!isDeferring(generation)) {
      if (canRun()) action();
      return;
    }
    _settledActions.add(() {
      if (!_disposed && _generation == generation && canRun()) action();
    });
    _ensureFlushScheduled(generation);
  }

  void submit({
    required int generation,
    required WorkDetailViewModel? liveModel,
    required bool Function(int generation) canFlush,
    required void Function(DetailTransitionPatch patch) commit,
    DetailWorkModelTransform? transformModel,
    int? enabledOnlineSourceCount,
    bool? hasConfiguredSources,
    String? selectedChapterKey,
    Completer<void>? clearWorkAbort,
    bool forceImmediate = false,
  }) {
    if (_disposed) return;
    final sameGen = _generation == generation;
    final existing = sameGen ? (_pending ?? const DetailTransitionPatch()) : const DetailTransitionPatch();
    final base = existing.model ?? liveModel;
    final patch = existing.merge(
      model: transformModel == null || base == null ? null : transformModel(base),
      enabledOnlineSourceCount: enabledOnlineSourceCount,
      hasConfiguredSources: hasConfiguredSources,
      selectedChapterKey: selectedChapterKey,
      clearWorkAbort: clearWorkAbort,
    );
    if (patch.isEmpty) return;
    if (forceImmediate || !isDeferring(generation)) {
      if (sameGen) _pending = null;
      if (canFlush(generation)) commit(patch);
      return;
    }
    _pending = patch;
    _canFlush = canFlush;
    _commit = commit;
    _ensureFlushScheduled(generation);
  }

  void _ensureFlushScheduled(int generation) {
    final flight = _flight;
    if (_flushQueued || flight == null) return;
    _flushQueued = true;
    flight.whenSettled(() {
      if (_disposed || _generation != generation) return;
      _flushQueued = false;
      final patch = _pending;
      final (canFlush, commit) = (_canFlush, _commit);
      _pending = null;
      if (patch != null && !patch.isEmpty && canFlush != null && commit != null && canFlush(generation)) {
        commit(patch);
      }
      final actions = List<VoidCallback>.of(_settledActions);
      _settledActions.clear();
      for (final action in actions) {
        if (_disposed || _generation != generation) break;
        action();
      }
    });
  }
}
