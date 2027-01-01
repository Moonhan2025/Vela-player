import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku_session/search_index.dart' show VelaToastKind;
import '../stream_play/index.dart';
import '../workspace_library_coordinator.dart';
import 'active_playback.dart';
import 'source_open_and_queue.dart';

/// Resolves the authoritative immutable identity of [source]. Implementations
/// must use explicit asset/binding revisions or trusted timeline evidence,
/// never locators, URLs or weak fingerprints.
typedef StreamIdentityResolver = StreamIdentity? Function(
  LogicalEpisodeKey episode,
  SourceItemRef source,
  SourceItemFacts? facts,
);

@immutable
final class StreamPartitionProgress {
  const StreamPartitionProgress({
    this.positionMs = 0,
    this.durationMs = 0,
    this.watchedMs = 0,
    this.completed = false,
    this.recommendNext = false,
    this.lastWatchedAt,
  });

  final int positionMs;
  final int durationMs;
  final int watchedMs;
  final bool completed;
  final bool recommendNext;
  final DateTime? lastWatchedAt;

  bool get hasBreakpoint => positionMs > 0;
}

@immutable
final class StreamPartitionWrite {
  const StreamPartitionWrite({
    required this.episode,
    required this.source,
    required this.positionMs,
    required this.durationMs,
    required this.watchedMs,
    required this.completed,
    required this.eof,
    required this.recommendNext,
    required this.paused,
    required this.at,
  });

  final LogicalEpisodeKey episode;
  final SourceItemRef source;
  final int positionMs;
  final int durationMs;
  final int watchedMs;
  final bool completed;
  final bool eof;
  final bool recommendNext;
  final bool paused;
  final DateTime at;
}

typedef StreamPartitionReader = Future<StreamPartitionProgress?> Function(StreamIdentity identity);

typedef StreamPartitionWriter = Future<void> Function(StreamIdentity identity, StreamPartitionWrite write);

enum MultiSourcePlaybackOutcome { playing, openDrawer, unavailable, failed, cancelled }

@immutable
final class MultiSourcePlaybackResult {
  const MultiSourcePlaybackResult({
    required this.outcome,
    this.action,
    this.logicalEpisode,
    this.activeSource,
    this.connectionStatus,
    this.message,
    this.admission,
    this.streamIdentity,
  });

  final MultiSourcePlaybackOutcome outcome;
  final SeriesPlaybackAction? action;
  final LogicalEpisodeKey? logicalEpisode;
  final SourceItemRef? activeSource;
  final ConnectionStatus? connectionStatus;
  final String? message;
  final StreamAdmissionDecision? admission;
  final StreamIdentity? streamIdentity;

  bool get succeeded => outcome == MultiSourcePlaybackOutcome.playing;
}

@immutable
final class MultiSourceSessionSnapshot {
  const MultiSourceSessionSnapshot({
    required this.logicalEpisode,
    required this.activeSource,
    required this.candidates,
    required this.failedSources,
    required this.watchedMs,
    required this.eligible,
    this.admission,
    this.streamIdentity,
  });

  final LogicalEpisodeKey logicalEpisode;
  final SourceItemRef activeSource;
  final List<SourceItemRef> candidates;
  final Set<SourceItemKey> failedSources;
  final int watchedMs;
  final bool eligible;
  final StreamAdmissionDecision? admission;
  final StreamIdentity? streamIdentity;
}

typedef PlaybackOpenWithContext = Future<bool> Function(
  MediaItem item, {
  required PlaybackQueue queue,
  required bool Function() isCurrentOperation,
  required MediaOpenRequest preResolvedRequest,
  required LogicalEpisodeKey logicalEpisode,
  required SourceItemRef sourceRef,
  required int startPositionMs,
  required void Function(int generation) onGenerationAssigned,
  SeriesPreference? preloadedPreference,
  int? preferredSlot,
  bool showToast,
  bool suppressFailureUi,
});

typedef ExternalSubtitleMountCallback = Future<bool> Function({
  required int generation,
  required SubtitleFetchDescriptor descriptor,
  required SubtitleIdentity? Function() current,
  required Uri uri,
  required Map<String, String> headers,
});

const cancelledOpen = MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
typedef CandidateFailures = ({
  bool Function(SourceItemKey) contains,
  void Function(SourceItemKey) record,
  void Function(SourceItemKey) forget,
});

typedef OnlineCandidate = ({
  EpisodePlaybackPlan plan,
  StreamIdentity identity,
  MediaOpenRequest request,
  List<PlaybackQueueEntry> queue,
  String title,
});

/// Evidence and resume policy for just this candidate, never reused after fallback.
final class AdmittedSource {
  const AdmittedSource({
    required this.plan,
    required this.candidate,
    required this.resumeMs,
    required this.bookmarkMs,
    required this.autoResume,
    this.carriedBookmarkMs,
    this.lockSource = false,
    required this.policyIdentity,
    required this.partitionIdentity,
    required this.decision,
    required this.hasOwnBreakpoint,
    required this.nearbyAttempt,
    required this.inheritedCompleted,
    required this.inheritedRecommendNext,
    required this.inheritedWatchedMs,
  });
  final EpisodePlaybackPlan plan;
  final SourceItemRef candidate;
  final int resumeMs;
  final int bookmarkMs;
  final bool autoResume;
  final int? carriedBookmarkMs;
  final bool lockSource;
  final StreamIdentity? policyIdentity;
  final StreamIdentity? partitionIdentity;
  final StreamAdmissionDecision? decision;
  final bool hasOwnBreakpoint;
  final bool nearbyAttempt;
  final bool inheritedCompleted;
  final bool inheritedRecommendNext;
  final int inheritedWatchedMs;
}

final class SourceAdmission {
  SourceAdmission(
    this._workspaceLibrary,
    this._active,
    this._opener,
    this._streamAdmission,
    this.resolveStreamIdentity,
    this._preferences,
    this._nowUtc,
    this._pushToast,
    this._publishSnapshot,
    this._closeCurrentSession,
    this._previousFailures,
    this._failures,
  );

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final ActivePlayback _active;
  final SourceOpenAndQueue _opener;
  final StreamAdmissionPolicy _streamAdmission;
  final StreamIdentityResolver? resolveStreamIdentity;
  final PlaybackPreferences Function()? _preferences;
  final DateTime Function() _nowUtc;
  final void Function(String, {String? subtitle, VelaToastKind kind}) _pushToast;
  final void Function() _publishSnapshot;
  final ({Future<void> done, bool Function() current}) Function() _closeCurrentSession;
  final Set<SourceItemKey> Function(LogicalEpisodeKey) _previousFailures;
  final CandidateFailures Function(LogicalEpisodeKey) _failures;

  Future<MultiSourcePlaybackResult> admit(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool lockSource = false,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool retainTrackerOnSameEpisode = false,
    bool manualRetry = false,
    SeriesPlaybackAction? action,
    bool explicitNearbyAttempt = false,
    PlaybackQueue? localCatalogue,
    required bool Function() current,
    required void Function() onAssigned,
    OnlineCandidate? online,
  }) async {
    final providedIdentity = online?.identity;
    final resolver = resolveStreamIdentity;
    final strictAdmission = providedIdentity != null || resolver != null;
    final legacyIdentityMode = !strictAdmission;
    final previousFailures = _previousFailures(episode);
    Future<EpisodePlaybackPlan?> resolve(Set<SourceItemKey> failed) =>
        _workspaceLibrary.resolveEpisodePlaybackPlan(
          episode.resolvedSeriesId,
          episode.episodeKey,
          failedSources: failed,
          previousSource: _active.activeLogicalEpisode?.resolvedSeriesId == episode.resolvedSeriesId
              ? _active.activeSource
              : null,
          preferQuality: _preferences?.call().preferQualitySource ?? false,
          preferredSource: preferredSource,
        );
    final initial = online?.plan ?? await resolve(previousFailures);
    if (!current()) return cancelledOpen;

    // Prefer healthy candidates unless the user picked a specific version.
    // Re-run the normal policy with one exception local to this operation.
    SourceItemKey? retry;
    var plan = initial;
    if (manualRetry && initial != null && initial.logicalKey == episode &&
        (preferredSource != null || initial.candidates.isEmpty)) {
      for (final key in previousFailures) {
        if (preferredSource != null && key != preferredSource.key) continue;
        final endpoint = initial.endpointsById[key.endpointId];
        if (endpoint == null || !endpoint.enabled ||
            (!lockSource && endpoint.protocol != MediaSourceProtocol.webdav)) {
          continue;
        }
        retry = key;
        plan = await resolve(previousFailures.difference({key}));
        if (!current() || plan?.logicalKey != episode) return cancelledOpen;
        break;
      }
    }
    bool fromLibrary(SourceItemRef c) => c.kind == MediaSourceKind.localFile ||
        lockSource && c.kind == MediaSourceKind.privateCloud && c.key == preferredSource?.key;
    final manualChoice = manualRetry && preferredSource != null;
    final resume = online == null && !manualChoice && !lockSource && !retainTrackerOnSameEpisode && startPositionMs != 0;
    final changed = resume && plan?.resumeSourceLost == true;
    if (changed || plan == null ||
        plan.candidates.isEmpty ||
        (lockSource && (preferredSource == null || !plan.candidates.any((c) => c.key == preferredSource.key))) ||
        (localCatalogue != null && !plan.candidates.any(fromLibrary))) {
      final message = changed ? '原播放版本已变更，请重新选择来源或从头播放' : !lockSource
          ? unavailableMessage(PlaybackUnavailableReason.noPlayableSource)
          : '所选版本已不可用，请重新选择来源';
      if (showToast) {
        _pushToast(message, kind: VelaToastKind.warning);
      }
      return MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.unavailable,
        action: action,
        logicalEpisode: episode,
        message: message,
      );
    }

    episode = plan.logicalKey;
    MultiSourcePlaybackResult unavailableProgress() {
      const message = '暂时无法读取观看进度，请重试';
      if (showToast) _pushToast(message, kind: VelaToastKind.warning);
      return MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.unavailable, action: action,
        logicalEpisode: episode, message: message,
      );
    }

    final failedSet = _failures(episode);
    final siblings = online?.queue != null || localCatalogue != null
        ? const <PlaybackQueueEntry>[]
        : await _opener.queueSiblings(plan);
    if (!current()) {
      return cancelledOpen;
    }
    final prefs = _preferences?.call() ?? PlaybackPreferences.defaults;
    final initialDurationMs = plan.episode?.durationMs ?? 0;
    final sameEpisodeActive = _active.trackedEpisode == episode;
    StreamIdentity? referenceIdentity = sameEpisodeActive ? _active.referenceIdentity : null;
    StreamIdentity? referencePartitionIdentity = sameEpisodeActive ? _active.activePartitionIdentity : null;
    StreamPartitionProgress? referenceProgress;
    final legacyResume = legacyIdentityMode && plan.episode != null
        ? _workspaceLibrary.resumeEpisode(plan.episode!)
        : null;
    final legacyMark = legacyIdentityMode && legacyResume?.lastWatchedAt == null && legacyResume?.completed != true
        ? legacyBookmark
        : null;
    final legacyBookmarkMs = legacyIdentityMode
        ? math.max(
            0,
            startPositionMs ??
                legacyMark?.positionMs ??
                (legacyResume != null &&
                        !legacyResume.completed &&
                        EffectiveWatchPolicy.eligible(
                          watchedMs: legacyResume.watchedMs ?? 30000,
                          durationMs: legacyResume.durationMs,
                        )
                    ? legacyResume.lastPositionMs
                    : 0),
          )
        : 0;
    final legacyAutoResume = legacyIdentityMode ? (startPositionMs == null || action != null) : true;
    // A rejected preflight must leave the currently playing episode tracked.
    // Drain an idle session now; finish a live one only after admission.
    var sessionPrepared = _active.trackedEpisode == null;
    var retainedActiveSession = false;
    if (sessionPrepared) {
      await _active.finishActiveSession(flushRemote: true);
      if (!current()) {
        return cancelledOpen;
      }
      _active.resetProgress();
    }

    ConnectionReport? lastFailure;
    var reselectVersion = false;
    var webdavOpenFailed = false;
    for (final candidate in plan.candidates) {
      if (!current()) {
        return cancelledOpen;
      }
      if (localCatalogue != null && !fromLibrary(candidate)) continue;
      if (lockSource && candidate.key != preferredSource?.key) continue;
      if (resume && plan.resumeSource != null && candidate.key != plan.resumeSource) continue;
      if (failedSet.contains(candidate.key) && candidate.key != retry) continue;

      StreamIdentity? resolvedIdentity;
      if (!legacyIdentityMode) {
        try {
          resolvedIdentity = providedIdentity != null && candidate.key == providedIdentity.sourceKey
              ? providedIdentity
              : resolver?.call(episode, candidate, plan.facts[candidate.key]);
        } catch (_) {
          resolvedIdentity = null;
        }
        if (resolvedIdentity != null &&
            (resolvedIdentity.episode != episode || resolvedIdentity.sourceKey != candidate.key)) {
          failedSet.record(candidate.key);
          lastFailure ??= ConnectionReport(status: ConnectionStatus.unknown);
          _publishSnapshot();
          continue;
        }
      }
      final StreamIdentity? policyIdentity = legacyIdentityMode
          ? null
          : resolvedIdentity ?? StreamIdentity(episode: episode, sourceKey: candidate.key);
      final StreamIdentity? partitionIdentity = legacyIdentityMode ? null : resolvedIdentity;
      if (!current()) return cancelledOpen;
      StreamPartitionProgress? ownPartition;
      if (partitionIdentity != null) {
        final own = await _active.commits.readExactPartition(partitionIdentity, current);
        if (!current()) return cancelledOpen;
        if (!own.available) return unavailableProgress();
        ownPartition = own.progress;
      }
      final hasOwnBreakpoint = ownPartition != null && ownPartition.hasBreakpoint;
      final nearbyAttempt = explicitNearbyAttempt || preferredSource != null;
      final StreamAdmissionDecision? decision = legacyIdentityMode
          ? null
          : _streamAdmission.decide(
              target: policyIdentity!,
              reference: referenceIdentity,
              hasOwnBreakpoint: hasOwnBreakpoint,
              explicitNearbyAttempt: nearbyAttempt,
            );
      if (decision != null && !decision.admitted) continue;

      var inheritedFromActive = false;
      StreamPartitionProgress? inheritedProgress;
      if (decision?.inheritProgress ?? false) {
        if (sameEpisodeActive && _active.trackedEpisode != null && referenceIdentity == _active.referenceIdentity) {
          inheritedFromActive = true;
        } else if (referenceProgress != null) {
          inheritedProgress = referenceProgress;
        } else if (referencePartitionIdentity != null) {
          final reference = await _active.commits.readExactPartition(referencePartitionIdentity, current);
          if (!current()) return cancelledOpen;
          if (!reference.available) return unavailableProgress();
          inheritedProgress = reference.progress;
        }
      }

      var bookmarkMs = 0;
      DateTime? bookmarkAt;
      var autoResume = true;
      int? carriedBookmarkMs;
      var inheritedCompleted = false;
      var inheritedRecommendNext = false;
      var inheritedWatchedMs = 0;
      if (legacyIdentityMode) {
        final owner = legacyMark == null ? plan.resumeSource : legacySourceKey;
        bookmarkMs = owner != null && owner != candidate.key ? 0 : legacyBookmarkMs;
        bookmarkAt = legacyMark?.at ?? legacyResume?.lastWatchedAt;
        autoResume = legacyAutoResume;
      } else if (inheritedFromActive) {
        bookmarkMs = math.max(0, _active.positionMs);
        if (partitionIdentity != null && partitionIdentity == _active.activePartitionIdentity) {
          carriedBookmarkMs = _active.protectedBookmarkMs;
        }
        bookmarkAt = null;
        autoResume = false;
        inheritedCompleted = _active.completedEof;
        inheritedWatchedMs = _active.activeWatchedMs;
      } else if (inheritedProgress != null) {
        inheritedCompleted = inheritedProgress.completed;
        inheritedRecommendNext = inheritedProgress.recommendNext;
        inheritedWatchedMs = inheritedProgress.watchedMs;
        if (!inheritedProgress.completed) {
          bookmarkMs = math.max(0, inheritedProgress.positionMs);
          bookmarkAt = inheritedProgress.lastWatchedAt;
        }
      } else if ((decision?.useOwnBreakpoint ?? false) && ownPartition != null) {
        inheritedCompleted = ownPartition.completed;
        inheritedRecommendNext = ownPartition.recommendNext;
        if (!ownPartition.completed) {
          bookmarkMs = math.max(0, ownPartition.positionMs);
          bookmarkAt = ownPartition.lastWatchedAt;
        }
      }
      if (!legacyIdentityMode) {
        final startMs = startPositionMs;
        final explicitStartAllowed =
            startMs != null &&
            action == null &&
            (startMs <= 0 || (!retainTrackerOnSameEpisode && (decision?.inheritProgress ?? false)));
        if (explicitStartAllowed) {
          carriedBookmarkMs = null;
          bookmarkMs = math.max(0, startMs);
          bookmarkAt = null;
          autoResume = false;
        }
        final legacySourceMatches =
            startMs != 0 && legacyBookmark != null &&
            legacySourceKey != null &&
            legacySourceKey == candidate.key &&
            (partitionIdentity == null || partitionIdentity.sourceKey == legacySourceKey);
        final hasUsableOwnBreakpoint =
            (decision?.useOwnBreakpoint ?? false) &&
            ownPartition != null &&
            ownPartition.hasBreakpoint &&
            !ownPartition.completed;
        if (legacySourceMatches && !(decision?.inheritProgress ?? false) && !hasUsableOwnBreakpoint) {
          bookmarkMs = math.max(0, legacyBookmark.positionMs);
          bookmarkAt = legacyBookmark.at;
          autoResume = true;
          inheritedCompleted = false;
        }
      }
      final resumeMs = autoResume ? prefs.resumeTargetMs(bookmarkMs, bookmarkAt, _nowUtc()) : bookmarkMs;

      final target = AdmittedSource(
        lockSource: lockSource,
        plan: plan,
        candidate: candidate,
        resumeMs: resumeMs,
        bookmarkMs: bookmarkMs,
        autoResume: autoResume,
        carriedBookmarkMs: carriedBookmarkMs,
        policyIdentity: policyIdentity,
        partitionIdentity: partitionIdentity,
        decision: decision,
        hasOwnBreakpoint: hasOwnBreakpoint,
        nearbyAttempt: nearbyAttempt,
        inheritedCompleted: inheritedCompleted,
        inheritedRecommendNext: inheritedRecommendNext,
        inheritedWatchedMs: inheritedWatchedMs,
      );
      if (!sessionPrepared) {
        final canRetain = legacyIdentityMode
            ? sameEpisodeActive && retainTrackerOnSameEpisode && _active.trackedEpisode != null
            : (decision?.retainTracker ?? false) &&
                  retainTrackerOnSameEpisode &&
                  _active.trackedEpisode != null &&
                  _active.trackedEpisode == episode;
        if (canRetain) {
          await _active.retain(target);
          if (!current()) {
            return cancelledOpen;
          }
          _active.markSeekDiscontinuity(retained: true);
          retainedActiveSession = true;
        } else {
          await _active.finishActiveSession(flushRemote: true);
          if (!current()) {
            return cancelledOpen;
          }
          _active.resetProgress();
          retainedActiveSession = false;
        }
        sessionPrepared = true;
      } else if (!legacyIdentityMode &&
          retainedActiveSession &&
          !((decision?.retainTracker ?? false) && retainTrackerOnSameEpisode)) {
        await _active.finishActiveSession(flushRemote: true);
        if (!current()) {
          return cancelledOpen;
        }
        _active.resetProgress();
        retainedActiveSession = false;
      }

      final outcome = await _opener.open(
        target,
        current: current,
        onAssigned: () {
          // A cancelled preflight must leave the original quarantine intact.
          if (candidate.key == retry && current()) failedSet.forget(candidate.key);
          onAssigned();
        },
        showToast: showToast,
        siblings: siblings,
        localCatalogue: localCatalogue,
        action: action,
        online: online,
      );
      if (outcome.result case final result?) return result;
      if (!current()) return cancelledOpen;
      failedSet.record(candidate.key);
      // Only the last failed preflight can explain the final refusal.
      final protocol = plan.endpointsById[candidate.endpointId]?.protocol;
      webdavOpenFailed = outcome.attempted && protocol == MediaSourceProtocol.webdav;
      reselectVersion = !outcome.attempted &&
          outcome.failure?.status == ConnectionStatus.unsupported &&
          resume && target.bookmarkMs > 0 && candidate.kind == MediaSourceKind.privateCloud &&
          (protocol == MediaSourceProtocol.emby || protocol == MediaSourceProtocol.jellyfin);
      if (!outcome.attempted) {
        lastFailure = outcome.failure;
        _publishSnapshot();
        continue;
      }
      lastFailure = outcome.failure ?? lastFailure ?? ConnectionReport(status: ConnectionStatus.unknown);
      _active.failedOpen(episode, legacyIdentityMode: legacyIdentityMode, retained: retainedActiveSession);
      if (!legacyIdentityMode && referenceIdentity == null) {
        referenceIdentity = policyIdentity;
        referencePartitionIdentity = partitionIdentity;
        referenceProgress = StreamPartitionProgress(
          positionMs: resumeMs,
          durationMs: initialDurationMs,
          watchedMs: inheritedWatchedMs,
          completed: inheritedCompleted,
          recommendNext: inheritedRecommendNext,
          lastWatchedAt: bookmarkAt,
        );
      }
    }

    await _active.finishActiveSession(flushRemote: false);
    if (!current()) {
      return cancelledOpen;
    }
    final closing = _closeCurrentSession();
    await closing.done;
    if (!closing.current()) return cancelledOpen;
    final safeMsg = reselectVersion
        ? '原版本无法续播，请重选片源'
        : webdavOpenFailed && lastFailure?.status == ConnectionStatus.unknown
        ? '请检查 WebDAV 文件是否可读，确认连接后重试'
        : lastFailure?.safeMessage ?? unavailableMessage(PlaybackUnavailableReason.noPlayableSource);
    if (showToast) {
      _pushToast('无法播放', subtitle: safeMsg, kind: VelaToastKind.error);
    }
    return MultiSourcePlaybackResult(
      outcome: MultiSourcePlaybackOutcome.failed,
      action: action,
      logicalEpisode: episode,
      connectionStatus: lastFailure?.status ?? ConnectionStatus.unknown,
      message: safeMsg,
    );
  }
}

String unavailableMessage(PlaybackUnavailableReason? reason) => switch (reason) {
  PlaybackUnavailableReason.missingEpisode => '缺少可播放剧集',
  PlaybackUnavailableReason.ambiguousEpisode => '剧集编号不明确，请在剧集列表中选择',
  _ => '暂无可用片源',
};
