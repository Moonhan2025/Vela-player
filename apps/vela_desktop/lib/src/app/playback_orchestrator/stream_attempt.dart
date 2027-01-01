import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../multi_source_playback_coordinator.dart';
import '../stream_discovery/session_models.dart';
import '../stream_play/index.dart';
import 'stream_handoff.dart';
import 'stream_navigation.dart';
import 'local_queue_snapshot.dart' show automaticEpisodeIssue;

/// Run local admission and online resolution under the same attempt.
final class StreamAttempt {
  StreamAttempt({
    required this.delivery,
    required this.resolver,
    required this.revisionChanges,
    required this.lookupLocalEpisode,
    required this.preloadDanmaku,
    required this.preferredRuleForWork,
    required this.skipNonMainFeatureOnAutoNext,
  });

  final StreamHandoff delivery;
  final StreamResolveCoordinator resolver;
  final Listenable revisionChanges;
  StreamNavigation get _navigation => delivery.navigation;
  final Future<LogicalEpisodeKey?> Function(StreamPlayChapter, int)? lookupLocalEpisode;
  final void Function(MediaItem, bool Function())? preloadDanmaku;
  final Future<String?> Function(String)? preferredRuleForWork;
  final bool Function()? skipNonMainFeatureOnAutoNext;
  final Stopwatch _attemptWatch = Stopwatch();
  final Stopwatch _configWatch = Stopwatch();
  Duration _lastConfigDuration = Duration.zero;
  Duration _lastSearchDuration = Duration.zero;
  StreamOpenStats? _lastStats;
  static const int _maxStartupDiagnosticEntries = 20;
  final List<StreamStartupTimingRecord> _startupDiagnostics = <StreamStartupTimingRecord>[];
  Duration get lastConfigDuration => _lastConfigDuration;
  Duration get lastSearchDuration => _lastSearchDuration;
  StreamOpenStats? get lastStats => _lastStats;

  List<StreamStartupTimingRecord> get recentStartupDiagnostics => List<StreamStartupTimingRecord>.unmodifiable(_startupDiagnostics);
  StreamStartupTimingRecord? get lastStartupTiming => _startupDiagnostics.isEmpty ? null : _startupDiagnostics.last;

  void _recordStartupTiming(StreamStartupTimingRecord record) {
    if (delivery.disposed) return;
    _startupDiagnostics.add(record);
    if (_startupDiagnostics.length > _maxStartupDiagnosticEntries) {
      _startupDiagnostics.removeAt(0);
    }
  }

  Future<StreamSessionResult>? _settling;
  int _navigationSeq = 0;

  bool _tryLocalFirst(StreamPlayIntent intent, bool navigating) =>
      intent.sourceMode == StreamSourceMode.localOnly ||
      (intent.sourceMode == StreamSourceMode.localFirst &&
          (intent.initialLocalTarget != null || (navigating && intent.manualRuleId == null)));

  Future<StreamSessionResult> play(StreamPlayIntent intent, {bool navigating = false}) {
    var online = !_tryLocalFirst(intent, navigating);
    if (!delivery.validIntent(intent, online: online)) {
      final result = StreamSessionResult(
        outcome: StreamSessionOutcome.selectionRequired, message: '播放来源已更改，请重新选择',
      );
      // Rejection starts no attempt. Publish the target synchronously so a
      // later attempt cannot inherit this failure when the Future completes.
      if (navigating && !delivery.disposed) {
        _navigation.reject(intent, result);
      }
      return Future.value(result);
    }
    final attempt = delivery.attempt + 1;
    final changes = Listenable.merge([
      intent.detailScope?.changes,
      if (intent.sourceMode != StreamSourceMode.localOnly) revisionChanges,
    ]);
    void invalidate() {
      if (delivery.disposed || attempt != delivery.attempt || !delivery.opening || delivery.validIntent(intent, online: online)) return;
      if (delivery.confirmed(attempt)) return;
      delivery.cancelPending();
    }
    changes.addListener(invalidate);
    final operation = _runPlay(intent, navigating: navigating, onOnline: () => online = true);
    _settling = operation;
    return operation.whenComplete(() {
      changes.removeListener(invalidate);
      if (identical(_settling, operation)) _settling = null;
    });
  }

  Future<StreamSessionResult> _runPlay(
    StreamPlayIntent intent, {
    required bool navigating,
    required VoidCallback onOnline,
  }) async {
    if (delivery.disposed) {
      return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled, message: '播放器已关闭');
    }
    final (attempt, cleanup) = delivery.beginAttempt();
    if (cleanup != null) {
      await cleanup;
      if (delivery.disposed || attempt != delivery.attempt) {
        return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
      }
    }

    _lastStats = null;
    _lastConfigDuration = Duration.zero;
    _lastSearchDuration = Duration.zero;
    delivery.reject(null);
    _configWatch
      ..reset()
      ..start();
    _navigation.select(intent);
    delivery.resetFeedback();
    final chapter = chapterFor(intent, intent.selectedEpisode);
    if (chapter == null) {
      delivery.finishOpening();
      return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '未找到对应的完整章节');
    }
    delivery.publishPlayPhase(
      StreamPlayPhaseState(
        workId: intent.workId,
        chapterKey: intent.selectedEpisode.episodeKey,
        phase: StreamPlayPhase.matchingRoute,
        startedAt: (resolver.clock ?? DateTime.now)(),
        subjectId: streamChapterSubjectId(chapter, intent.workId),
        episodeNumber: chapter.episodeNumber ?? chapter.query.episodeNumber,
      ),
    );
    bool current() => delivery.current(attempt);
    Future<LogicalEpisodeKey?> projectLocal() async {
      final initial = intent.initialLocalTarget;
      if (initial != null) return initial.episode;
      try {
        final resolve = chapter.resolveLocalEpisode;
        if (resolve != null) return await resolve();
        final subject = streamChapterSubjectId(chapter, intent.workId);
        if (subject != null) return await lookupLocalEpisode?.call(chapter, subject);
      } catch (_) {
        // Only a verified projection can be used for local playback.
      }
      return null;
    }

    final projection = projectLocal();
    final chapterCount = mainFeatureCount(intent);
    if (_tryLocalFirst(intent, navigating)) {
      final local = await projection;
      if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
      if (local != null) {
        delivery.startLocal(attempt);
        MultiSourcePlaybackResult? opened;
        try {
          opened = await delivery.coordinator.openLocalEpisode(local,
            startPositionMs: intent.startPositionMs == 0 ? 0 : null,
            preferredSource: intent.initialLocalTarget?.source,
            lockSource: intent.initialLocalTarget != null,
            automatic: intent.automatic,
            showToast: false,
            localCatalogue: PlaybackQueue(
              entries: [for (final c in intent.chapters) streamQueueEntry(c, intent.workId, mainCount: chapterCount)],
              currentIndex: intent.chapters.indexOf(chapter),
            ),
          );
        } catch (_) {
          // A missing file may still be served by an enabled online source.
        } finally {
          delivery.endLocal(attempt);
        }
        if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
        if (opened?.succeeded == true || opened?.outcome == MultiSourcePlaybackOutcome.cancelled) {
          delivery.finishOpening();
          if (!opened!.succeeded) return const StreamSessionResult(outcome: StreamSessionOutcome.cancelled);
          _navigation.confirmLocal(intent, navigating: navigating);
          return StreamSessionResult(outcome: StreamSessionOutcome.opened, openedSource: opened.activeSource);
        }
      }
      if (intent.initialLocalTarget != null) {
        delivery.finishOpening();
        return const StreamSessionResult(
          outcome: StreamSessionOutcome.selectionRequired, message: '所选本地版本不可用，请重新选择来源',
        );
      }
      if (intent.sourceMode == StreamSourceMode.localOnly) {
        delivery.finishOpening();
        return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '仅本地模式下，本集没有可用的本地文件');
      }
    }
    resolver.clearRoads();
    onOnline();
    if (!delivery.validIntent(intent)) {
      delivery.finishOpening();
      return const StreamSessionResult(
        outcome: StreamSessionOutcome.selectionRequired, message: '播放来源已更改，请重新选择',
      );
    }
    final read = delivery.reader() ?? intent.readEnabledRules;
    // A standalone automatic open can carry an obsolete source list. Refresh
    // it before probing if the entire set was removed. Never redirect a
    // manual choice or a scoped detail request to another rule.
    final standaloneAuto = !delivery.hasActivePlayback && intent.autoSelectSource && intent.manualRuleId == null &&
        intent.detailScope == null && intent.recentResumeGuard == null &&
        intent.rules.isNotEmpty;
    if ((navigating || standaloneAuto) && read != null) {
      StreamSessionResult interrupted() => StreamSessionResult(
        outcome: delivery.cancelledAttempt == attempt ? StreamSessionOutcome.cancelled : StreamSessionOutcome.superseded,
      );
      try {
        final latest = await read().timeout(const Duration(seconds: 1));
        if (!current()) return interrupted();
        if (latest == null) throw StateError('No snapshot');
        final manual = intent.manualRuleId;
        if (navigating || !latest.any((r) => intent.rules.any((old) => old.document.id == r.document.id))) {
          intent = withLatestRules(intent, latest);
        }
        _navigation.select(intent);
        if (manual != null && intent.manualRuleId == null) {
          delivery.finishOpening();
          return const StreamSessionResult(
            outcome: StreamSessionOutcome.selectionRequired,
            message: '播放来源规则已更改，请重新选择',
          );
        }
      } catch (_) {
        if (!current()) return interrupted();
        delivery.finishOpening();
        return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '读取播放来源失败，请重试');
      }
    }
    final selection = resolver.selectRules(intent.rules,
        manualRuleId: intent.manualRuleId, autoSelectSource: intent.autoSelectSource);
    if (selection.failureMessage != null) {
      delivery.finishOpening();
      return StreamSessionResult(
        outcome: selection.requiresSelection ? StreamSessionOutcome.selectionRequired : StreamSessionOutcome.failed,
        message: selection.failureMessage,
      );
    }
    final rules = selection.rules;
    final manualRuleId = selection.manualRuleId;
    final lifecycle = delivery.startResolution();
    unawaited(projection.then((local) {
      if (current()) preloadDanmaku?.call(streamQueueEntry(chapter, intent.workId, mainCount: chapterCount, local: local).item, current);
    }));
    final skipExtras = skipNonMainFeatureOnAutoNext?.call() ?? true;
    final candidate = intent.chapters
        .skip(intent.chapters.indexOf(chapter) + 1)
        .where((candidate) => !skipExtras || !candidate.isNonMainFeature)
        .firstOrNull;
    final following = candidate != null && _gap(intent, chapter, candidate) == null ? candidate : null;
    final primary = navigating && manualRuleId == null
        ? rules.where((r) => r.document.id == _navigation.currentRuleId).firstOrNull : null;
    final resumeRule = primary?.document.id ?? chapter.resumePreferredRuleId;
    String? preferred = manualRuleId == null && rules.any((rule) => rule.document.id == resumeRule)
        ? resumeRule : null;
    if (preferred == null && manualRuleId == null && rules.length > 1 && preferredRuleForWork != null) {
      try {
        preferred = await preferredRuleForWork!(intent.workId).timeout(const Duration(milliseconds: 250));
      } catch (_) {}
      if (!current()) return const StreamSessionResult(outcome: StreamSessionOutcome.superseded);
    }

    final requestFor = resolver.prepare(
      workId: intent.workId,
      ruleNetworkRevision: intent.ruleNetworkRevision,
      snapshot: intent.rules,
      rules: rules,
      chapter: chapter,
      following: following,
      useSeasonNumbering: intent.useSeasonNumbering,
      manualRuleId: manualRuleId,
      manualRoadName: intent.manualRoadName,
      manualRoadIndex: intent.manualRoadIndex,
      manualWorkKeyword: intent.manualWorkKeyword,
      manualWorkIndex: intent.manualWorkIndex,
      manualWorkItem: intent.manualWorkItem,
      automatic: intent.automatic,
      isPlaying: intent.isPlaying,
      preferred: preferred,
      lifecycle: lifecycle,
      attempt: attempt,
      current: current,
      open: (handoff) async => delivery.handleHandoff(
        local: await projection,
        handoff: handoff,
        attempt: attempt,
        intent: intent,
        chapter: chapter,
        rules: rules,
      ),
      onSourceAttempt: (name, index, total) {
        final phase = delivery.activePlayPhase;
        if (attempt != delivery.attempt || phase == null || delivery.disposed) return;
        delivery.publishPlayPhase(phase.copyWith(detailLabel: '($index/$total) $name'));
      },
      onFeedback: (feedback) => delivery.handleFeedback(attempt, feedback),
      awaitUnloadBarrier: (candidate) => delivery.awaitUnload(candidate, attempt),
      onCancel: (candidate) => delivery.cancelOpen(candidate, attempt),
      onStartupTiming: _recordStartupTiming,
    );
    _configWatch.stop();
    _lastConfigDuration = _configWatch.elapsed;
    _attemptWatch
      ..reset()
      ..start();
    StreamResolveResult result;
    try {
      result = await resolveStream(requestFor(_lastConfigDuration));
    } catch (_) {
      if (attempt == delivery.attempt) {
        delivery.discardDanmakuPreload?.call();
        _attemptWatch.stop();
        _lastSearchDuration = _attemptWatch.elapsed;
      }
      delivery.verification.cancelFor(attempt);
      if (attempt == delivery.attempt && !delivery.disposed) {
        delivery.resetFeedback();
        delivery.finishOpening();
      }
      return const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '在线播放准备失败，请重试');
    }
    if (attempt == delivery.attempt && !delivery.disposed) {
      _attemptWatch.stop();
      _lastSearchDuration = _attemptWatch.elapsed;
      _lastStats = result.stats;
    }
    delivery.verification.cancelFor(attempt);
    if (delivery.disposed || attempt != delivery.attempt) {
      if (result.outcome == StreamOpenOutcome.cancelled && delivery.cancelledAttempt == attempt) {
        return StreamSessionResult(outcome: StreamSessionOutcome.cancelled, stats: result.stats);
      }
      return StreamSessionResult(outcome: StreamSessionOutcome.superseded, stats: result.stats);
    }
    delivery.finishResolution(lifecycle);

    final outcome = switch (result.outcome) {
      StreamOpenOutcome.opened => StreamSessionOutcome.opened,
      StreamOpenOutcome.cancelled => StreamSessionOutcome.cancelled,
      StreamOpenOutcome.superseded => StreamSessionOutcome.superseded,
      StreamOpenOutcome.failed =>
        requiresStreamSelection(result) ? StreamSessionOutcome.selectionRequired : StreamSessionOutcome.failed,
    };
    if (outcome != StreamSessionOutcome.opened) {
      delivery.discardDanmakuPreload?.call();
      return StreamSessionResult(
        outcome: outcome,
        message: outcome == StreamSessionOutcome.selectionRequired
            ? "季集编号不明确，请手动确认作品与线路"
            : outcome == StreamSessionOutcome.failed
            ? (delivery.rejectionMessage ?? streamFailureMessage(result, episodeNumber: chapter.episodeNumber))
            : null,
        openedSource: result.openedSource,
        stats: result.stats,
      );
    }
    final opened = StreamSessionResult(outcome: StreamSessionOutcome.opened,
        openedSource: result.openedSource, stats: result.stats);
    _navigation.confirmOnline(intent, rules, opened);
    return opened;
  }

  Future<StreamSessionResult> retryLast() {
    final intent = _navigation.lastIntent;
    if (intent == null) {
      return Future<StreamSessionResult>.value(
        const StreamSessionResult(outcome: StreamSessionOutcome.failed, message: '没有可重试的在线播放'),
      );
    }
    return navigate(intent);
  }

  String? _gap(StreamPlayIntent intent, StreamPlayChapter from, StreamPlayChapter to) {
    PlaybackQueueEntry entry(StreamPlayChapter row) =>
        streamQueueEntry(row, intent.workId, mainCount: intent.chapters.length);
    return automaticEpisodeIssue(entry(from), entry(to));
  }

  Future<bool> openLogicalEpisode(LogicalEpisodeKey episode, {required bool automatic}) async {
    // Backend output can be visible a turn before the resolver transfers
    // its winning lease. Finish that transfer before using the new queue.
    final navigation = ++_navigationSeq;
    final settling = _settling;
    final activeAttempt = delivery.attempt;
    if (settling != null && delivery.confirmed(activeAttempt)) {
      await settling;
      if (delivery.disposed || delivery.attempt != activeAttempt || navigation != _navigationSeq) return true;
    }
    final context = _navigation.confirmedIntent;
    if (delivery.disposed || context == null) return false;
    final chapter = chapterFor(context, episode);
    if (chapter == null) return false;
    // Explicit retries and source selection can also originate outside the queue.
    if (automatic && delivery.hasPendingOpen) return true;
    if (automatic) {
      final from = chapterFor(context, context.selectedEpisode);
      if (from == null) return true;
      final issue = _gap(context, from, chapter);
      if (issue != null) {
        _navigation.navigationResult.value = StreamSessionResult(
          outcome: StreamSessionOutcome.selectionRequired, message: issue,
        );
        return true;
      }
    }
    final next = nextStreamIntent(context, episode, chapter, automatic: automatic);
    await navigate(next);
    return true;
  }

  // PlaybackSession's bool indicates ownership only. Publish the complete
  // outcome separately so HUD, drawer and EOF all observe the same result.
  Future<StreamSessionResult> navigate(StreamPlayIntent intent) async {
    final expected = delivery.attempt + 1;
    final operation = play(intent, navigating: true);
    if (delivery.attempt < expected) return operation;
    final result = await operation;
    if (delivery.disposed) return result;
    if (delivery.cancelledAttempt == expected && delivery.attempt == expected + 1) {
      const cancelled = StreamSessionResult(outcome: StreamSessionOutcome.cancelled);
      _navigation.navigationResult.value = cancelled;
      return cancelled;
    }
    if (delivery.attempt == expected && result.outcome != StreamSessionOutcome.superseded) {
      _navigation.navigationResult.value = result;
    }
    return result;
  }
}
