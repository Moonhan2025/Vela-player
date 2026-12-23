import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';
import '../media/remote/auth/playback_auth_session.dart';
import '../media/remote/common/media_server_adapter_base.dart';
import '../media/remote/common/remote_scan_batch_builder.dart';
import '../media/remote/subtitles/secure_external_subtitle_loader.dart';
import '../media/remote/webdav/webdav_media_source_adapter.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../startup/dropped_folder_scanner.dart';
import '../storage/credentials/credential_store.dart';
import '../ui/vela_toast.dart';
import 'workspace_library_coordinator.dart';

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

typedef StreamPartitionReader = Future<StreamPartitionProgress?> Function(
  StreamIdentity identity,
);

typedef StreamPartitionWriter = Future<void> Function(
  StreamIdentity identity,
  StreamPartitionWrite write,
);

enum MultiSourcePlaybackOutcome {
  playing,
  openDrawer,
  unavailable,
  failed,
  cancelled,
}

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

/// Coordinates G6 multi-source playback, local-first ordering, automatic
/// failover, certified external subtitle mounting, 1A watch-gate tracking,
/// monotonic SQLite `ProgressCommit`, and post-commit Sessions reporting.
class MultiSourcePlaybackCoordinator {
  MultiSourcePlaybackCoordinator({
    required this._workspaceLibrary,
    required this._playerBackend,
    required this._openWithContext,
    required this._closeCurrentSession,
    required this._pushToast,
    this._localMediaProvider,
    this._externalSubtitleMount,
    this._preferences,
    this._chapters,
    StreamAdmissionPolicy? streamAdmissionPolicy,
    this.resolveStreamIdentity,
    this.readStreamPartition,
    this.writeStreamPartition,
    int Function()? elapsedMs,
    DateTime Function()? nowUtc,
  }) : _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()),
       _streamAdmission = streamAdmissionPolicy ?? StreamAdmissionPolicy() {
    if (elapsedMs != null) {
      _elapsedMs = elapsedMs;
    } else {
      final sw = Stopwatch()..start();
      _elapsedMs = () => sw.elapsedMilliseconds;
    }
  }

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final PlayerBackend _playerBackend;
  final PlaybackOpenWithContext _openWithContext;
  final Future<void> Function() _closeCurrentSession;
  final void Function(String title, {String? subtitle, VelaToastKind kind})
      _pushToast;
  final LocalFileMediaSourceProvider? _localMediaProvider;
  final ExternalSubtitleMountCallback? _externalSubtitleMount;
  final StreamAdmissionPolicy _streamAdmission;
  final StreamIdentityResolver? resolveStreamIdentity;
  final StreamPartitionReader? readStreamPartition;
  final StreamPartitionWriter? writeStreamPartition;
  late final int Function() _elapsedMs;
  final DateTime Function() _nowUtc;
  final PlaybackPreferences Function()? _preferences;
  final List<MediaChapter> Function()? _chapters;
  int? _restoreBookmarkMs;
  int _restoreTargetMs = 0;
  List<MediaChapter>? _closingChapters;

  void captureClosingChapters() {
    if (_activeOpened) _closingChapters ??= _chapters?.call();
  }

  final ValueNotifier<MultiSourceSessionSnapshot?> _activeSessionNotifier =
      ValueNotifier<MultiSourceSessionSnapshot?>(null);

  final Map<LogicalEpisodeKey, Set<SourceItemKey>> _failedByEpisode =
      <LogicalEpisodeKey, Set<SourceItemKey>>{};

  int _logicalOperationSeq = 0;
  bool _resolvingOpen = false;
  int? _activePlaybackGeneration;
  LogicalEpisodeKey? _activeLogicalEpisode;
  SourceItemRef? _activeSource;
  SourceItemFacts? _activeFacts;
  LibraryEpisodeRecord? _activeEpisodeRecord;
  List<SourceItemRef> _activeCandidates = const <SourceItemRef>[];
  String? _activeExpectedUri;
  int _lastKnownPositionMs = 0;
  int _lastKnownDurationMs = 0;
  bool _activeOpened = false;
  bool _activeCompletedEof = false;
  bool _activeFailed = false;
  bool _failoverInProgress = false;
  bool _pendingDiscontinuity = false;
  StreamIdentity? _activeStreamIdentity;
  StreamIdentity? _activePartitionIdentity;
  StreamAdmissionDecision? _activeAdmission;

  EffectiveWatchTracker? _activeTracker;
  int _lastCommittedRevision = 0;
  SourceItemRef? _lastReportedRemoteSource;
  Future<void>? _commitTail;

  int _subtitleVersionEpoch = 0;
  SubtitleIdentity? _activeSubtitleIdentity;
  bool _disposed = false;
  final _flushDeadlines = <Timer, Completer<void>>{};

  ValueListenable<MultiSourceSessionSnapshot?> get activeSessionNotifier =>
      _activeSessionNotifier;

  LogicalEpisodeKey? get activeLogicalEpisode => _activeLogicalEpisode;
  SourceItemRef? get activeSource => _activeSource;
  StreamIdentity? get activeStreamIdentity => _activeStreamIdentity;
  StreamIdentity? get activePartitionIdentity => _activePartitionIdentity;
  StreamAdmissionDecision? get activeAdmission => _activeAdmission;
  bool get hasActiveSession =>
      _activeTracker != null || _activeLogicalEpisode != null;
  int get activeWatchedMs => _activeTracker?.watchedMs ?? 0;
  bool get isCurrentWatchEligible => _activeTracker?.eligible() ?? false;
  Future<void> drainPendingCommits() => _commitTail ?? Future<void>.value();

  // Closing or opening a standalone file also supersedes work that has not
  // reached the backend generation fence yet (catalog, auth, subtitles).
  bool Function() cancelPendingOpen() {
    final seq = ++_logicalOperationSeq;
    _resolvingOpen = false;
    return () => !_disposed && seq == _logicalOperationSeq;
  }

  // Until a new generation takes over, EOF/error can still arrive from the
  // old item. Such events must not supersede an explicit selection.
  Future<MultiSourcePlaybackResult> _resolveOpen(
    Future<MultiSourcePlaybackResult> Function(int) resolve, {
    bool automatic = false,
  }) async {
    if (_disposed || (automatic && _resolvingOpen)) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    final seq = ++_logicalOperationSeq;
    _resolvingOpen = true;
    try {
      return await resolve(seq);
    } finally {
      if (seq == _logicalOperationSeq) _resolvingOpen = false;
    }
  }

  void clearFailedSources([LogicalEpisodeKey? episode]) {
    if (episode == null) {
      _failedByEpisode.clear();
    } else {
      _failedByEpisode.remove(episode);
    }
    _publishSnapshot();
  }

  void markSeekDiscontinuity() {
    if (_activeTracker != null) {
      _pendingDiscontinuity = true;
    }
  }

  /// Executes the M2 6-state tap-to-play action for [seriesCanonicalId].
  Future<MultiSourcePlaybackResult> openSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    bool showToast = true,
  }) => _resolveOpen((opSeq) async {
    final action = await _workspaceLibrary.resolveSeriesAction(
      seriesCanonicalId,
      isMovie: isMovie,
    );
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    switch (action.kind) {
      case SeriesPlaybackActionKind.openDrawer:
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.openDrawer,
          action: action,
        );
      case SeriesPlaybackActionKind.unavailable:
        final message = _unavailableMessage(action.reason);
        if (showToast) {
          _pushToast(message, kind: VelaToastKind.warning);
        }
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.unavailable,
          action: action,
          message: message,
        );
      case SeriesPlaybackActionKind.play:
        final ep = action.episode!;
        final key = LogicalEpisodeKey(ep.seriesCanonicalId, ep.episodeKey);
        return openLogicalEpisode(
          key,
          startPositionMs: action.startPositionMs,
          showToast: showToast,
          action: action,
        );
    }
  });

  /// Opens [episode] using ordered candidates from [SourceSelectionPolicy],
  /// automatically failing over on candidate failure while preserving
  /// `watchedMs` across same-episode source switches.
  /// Opens one already-qualified community candidate without querying the
  /// local library catalog. The caller supplies the single-candidate plan data
  /// and a queue built without ephemeral playback URLs.
  Future<MultiSourcePlaybackResult> openStreamCandidate({
    required LogicalEpisodeKey episode,
    required SourceItemRef source,
    required StreamIdentity identity,
    required MediaOpenRequest request,
    required List<PlaybackQueueEntry> queue,
    required String title,
    bool automatic = false,
    bool explicitNearbyAttempt = false,
    int? startPositionMs,
  }) {
    if (source.kind != MediaSourceKind.communityExtension) {
      throw ArgumentError.value(
        source.kind,
        'source',
        'Community stream candidate must use communityExtension',
      );
    }
    if (identity.episode != episode || identity.sourceKey != source.key) {
      throw ArgumentError('Stream identity does not match community candidate');
    }
    if (request.uri.trim().isEmpty) {
      throw ArgumentError.value(request.uri, 'request', 'Empty playback URI');
    }
    // A fresh, verified lease is a new attempt even if the stable source
    // key previously failed. Retry policy belongs to the stream resolver.
    _failedByEpisode[episode]?.remove(source.key);
    final plan = EpisodePlaybackPlan(
      logicalKey: episode,
      candidates: <SourceItemRef>[source],
      facts: const <SourceItemKey, SourceItemFacts>{},
      endpointsById: const <String, MediaSourceEndpoint>{},
      series: null,
      episode: null,
      preference: null,
    );
    return _openLogicalEpisodeAdmitted(
      episode,
      startPositionMs: startPositionMs,
      showToast: false,
      retainTrackerOnSameEpisode: true,
      automatic: automatic,
      explicitNearbyAttempt: explicitNearbyAttempt,
      providedPlan: plan,
      providedQueue: List<PlaybackQueueEntry>.unmodifiable(queue),
      providedIdentity: identity,
      providedRequest: request,
      providedTitle: title,
    );
  }

  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool retainTrackerOnSameEpisode = false,
    SeriesPlaybackAction? action,
    bool automatic = false,
    bool explicitNearbyAttempt = false,
    PlaybackQueue? localCatalogue,
  }) => _openLogicalEpisodeAdmitted(
    episode,
    startPositionMs: startPositionMs,
    preferredSource: preferredSource,
    localCatalogue: localCatalogue,
    legacyBookmark: legacyBookmark,
    legacySourceKey: legacySourceKey,
    showToast: showToast,
    retainTrackerOnSameEpisode: retainTrackerOnSameEpisode,
    action: action,
    automatic: automatic,
    explicitNearbyAttempt: explicitNearbyAttempt,
  );

  Future<MultiSourcePlaybackResult> _openLogicalEpisodeAdmitted(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool retainTrackerOnSameEpisode = false,
    SeriesPlaybackAction? action,
    bool automatic = false,
    bool explicitNearbyAttempt = false,
    PlaybackQueue? localCatalogue,
    EpisodePlaybackPlan? providedPlan,
    List<PlaybackQueueEntry>? providedQueue,
    StreamIdentity? providedIdentity,
    MediaOpenRequest? providedRequest,
    String? providedTitle,
  }) => _resolveOpen((opSeq) async {
    final resolver = resolveStreamIdentity;
    final strictAdmission = providedIdentity != null || resolver != null;
    final legacyIdentityMode = !strictAdmission;
    final previousFailures =
        _failedByEpisode[episode] ?? const <SourceItemKey>{};
    final plan =
        providedPlan ??
        await _workspaceLibrary.resolveEpisodePlaybackPlan(
          episode.resolvedSeriesId,
          episode.episodeKey,
          failedSources: previousFailures,
          previousSource: _activeLogicalEpisode?.resolvedSeriesId ==
                  episode.resolvedSeriesId
              ? _activeSource
              : null,
          preferQuality: _preferences?.call().preferQualitySource ?? false,
          preferredSource: preferredSource,
        );
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    if (plan == null || plan.candidates.isEmpty ||
        (localCatalogue != null && !plan.candidates.any((c) => c.kind == MediaSourceKind.localFile))) {
      final message = _unavailableMessage(
        PlaybackUnavailableReason.noPlayableSource,
      );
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
    final failedSet =
        _failedByEpisode.putIfAbsent(episode, () => <SourceItemKey>{});
    final siblings =
        providedQueue != null || localCatalogue != null
            ? const <PlaybackQueueEntry>[]
            : await _queueSiblings(plan);
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    final prefs = _preferences?.call() ?? PlaybackPreferences.defaults;
    final initialDurationMs = plan.episode?.durationMs ?? 0;
    final sameEpisodeActive = _activeTracker?.episode == episode;
    StreamIdentity? referenceIdentity = sameEpisodeActive
        ? (_activeTracker!.streamIdentity ?? _activeStreamIdentity)
        : null;
    StreamIdentity? referencePartitionIdentity =
        sameEpisodeActive ? _activePartitionIdentity : null;
    StreamPartitionProgress? referenceProgress;
    final legacyResume = legacyIdentityMode && plan.episode != null
        ? _workspaceLibrary.resumeEpisode(plan.episode!)
        : null;
    final legacyMark = legacyIdentityMode &&
            legacyResume?.lastWatchedAt == null &&
            legacyResume?.completed != true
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
    final legacyAutoResume = legacyIdentityMode
        ? (startPositionMs == null || action != null)
        : true;
    final legacyResumeMs = legacyIdentityMode
        ? (legacyAutoResume
            ? prefs.resumeTargetMs(
                legacyBookmarkMs,
                legacyMark?.at ?? legacyResume?.lastWatchedAt,
                _nowUtc(),
              )
            : legacyBookmarkMs)
        : 0;
    var sessionPrepared = !sameEpisodeActive;
    var retainedActiveSession = false;
    if (!sameEpisodeActive) {
      await finishActiveSession(flushRemote: true);
      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      _lastCommittedRevision = 0;
      _lastReportedRemoteSource = null;
      _pendingDiscontinuity = false;
    }

    ConnectionReport? lastFailure;
    for (final candidate in plan.candidates) {
      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      if (localCatalogue != null && candidate.kind != MediaSourceKind.localFile) continue;
      if (failedSet.contains(candidate.key)) continue;

      StreamIdentity? resolvedIdentity;
      if (!legacyIdentityMode) {
        try {
          resolvedIdentity = providedIdentity != null &&
                  candidate.key == providedIdentity.sourceKey
              ? providedIdentity
              : resolver?.call(
                  episode,
                  candidate,
                  plan.facts[candidate.key],
                );
        } catch (_) {
          resolvedIdentity = null;
        }
        if (resolvedIdentity != null &&
            (resolvedIdentity.episode != episode ||
                resolvedIdentity.sourceKey != candidate.key)) {
          failedSet.add(candidate.key);
          lastFailure ??= ConnectionReport(status: ConnectionStatus.unknown);
          _publishSnapshot();
          continue;
        }
      }
      final StreamIdentity? policyIdentity = legacyIdentityMode
          ? null
          : resolvedIdentity ??
              StreamIdentity(episode: episode, sourceKey: candidate.key);
      final StreamIdentity? partitionIdentity =
          legacyIdentityMode ? null : resolvedIdentity;
      final ownPartition = legacyIdentityMode
          ? null
          : await _readExactPartition(partitionIdentity);
      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      final hasOwnBreakpoint =
          ownPartition != null && ownPartition.hasBreakpoint;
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
        if (sameEpisodeActive &&
            _activeTracker != null &&
            referenceIdentity ==
                (_activeTracker!.streamIdentity ?? _activeStreamIdentity)) {
          inheritedFromActive = true;
        } else if (referenceProgress != null) {
          inheritedProgress = referenceProgress;
        } else if (referencePartitionIdentity != null) {
          inheritedProgress = await _readExactPartition(
            referencePartitionIdentity,
          );
          if (_disposed || opSeq != _logicalOperationSeq) {
            return const MultiSourcePlaybackResult(
              outcome: MultiSourcePlaybackOutcome.cancelled,
            );
          }
        }
      }

      var bookmarkMs = 0;
      DateTime? bookmarkAt;
      var autoResume = true;
      var inheritedCompleted = false;
      var inheritedRecommendNext = false;
      var inheritedWatchedMs = 0;
      if (legacyIdentityMode) {
        bookmarkMs = legacyBookmarkMs;
        bookmarkAt = legacyMark?.at ?? legacyResume?.lastWatchedAt;
        autoResume = legacyAutoResume;
      } else if (inheritedFromActive) {
        bookmarkMs = math.max(0, _lastKnownPositionMs);
        bookmarkAt = null;
        autoResume = false;
        inheritedCompleted = _activeCompletedEof;
        inheritedWatchedMs = _activeTracker?.watchedMs ?? 0;
      } else if (inheritedProgress != null) {
        inheritedCompleted = inheritedProgress.completed;
        inheritedRecommendNext = inheritedProgress.recommendNext;
        inheritedWatchedMs = inheritedProgress.watchedMs;
        if (!inheritedProgress.completed) {
          bookmarkMs = math.max(0, inheritedProgress.positionMs);
          bookmarkAt = inheritedProgress.lastWatchedAt;
        }
      } else if ((decision?.useOwnBreakpoint ?? false) &&
          ownPartition != null) {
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
            (startMs <= 0 ||
                (!retainTrackerOnSameEpisode &&
                    (decision?.inheritProgress ?? false)));
        if (explicitStartAllowed) {
          bookmarkMs = math.max(0, startMs);
          bookmarkAt = null;
          autoResume = false;
        }
        final legacySourceMatches = legacyBookmark != null &&
            legacySourceKey != null &&
            legacySourceKey == candidate.key &&
            (partitionIdentity == null ||
                partitionIdentity.sourceKey == legacySourceKey);
        final hasUsableOwnBreakpoint =
            (decision?.useOwnBreakpoint ?? false) &&
            ownPartition != null &&
            ownPartition.hasBreakpoint &&
            !ownPartition.completed;
        if (legacySourceMatches &&
            !(decision?.inheritProgress ?? false) &&
            !hasUsableOwnBreakpoint) {
          bookmarkMs = math.max(0, legacyBookmark.positionMs);
          bookmarkAt = legacyBookmark.at;
          autoResume = true;
          inheritedCompleted = false;
        }
      }
      final resumeMs = legacyIdentityMode
          ? legacyResumeMs
          : (autoResume
              ? prefs.resumeTargetMs(bookmarkMs, bookmarkAt, _nowUtc())
              : bookmarkMs);

      if (!sessionPrepared) {
        final canRetain = legacyIdentityMode
            ? sameEpisodeActive &&
                retainTrackerOnSameEpisode &&
                _activeTracker != null
            : (decision?.retainTracker ?? false) &&
                retainTrackerOnSameEpisode &&
                _activeTracker != null &&
                _activeTracker!.episode == episode;
        if (canRetain) {
          if (legacyIdentityMode) {
            _activeTracker!.switchSource(episode);
          } else {
            final tracker = _activeTracker!;
            if (tracker.streamIdentity != policyIdentity) {
              tracker.switchStream(
                policyIdentity!,
                hasOwnBreakpoint: hasOwnBreakpoint,
                explicitNearbyAttempt: nearbyAttempt,
              );
            }
          }
          await _flushPreviousSourceStopBeforeSwitch(nextSource: candidate);
          if (_disposed || opSeq != _logicalOperationSeq) {
            return const MultiSourcePlaybackResult(
              outcome: MultiSourcePlaybackOutcome.cancelled,
            );
          }
          _pendingDiscontinuity = true;
          retainedActiveSession = true;
        } else {
          await finishActiveSession(flushRemote: true);
          if (_disposed || opSeq != _logicalOperationSeq) {
            return const MultiSourcePlaybackResult(
              outcome: MultiSourcePlaybackOutcome.cancelled,
            );
          }
          _lastCommittedRevision = 0;
          _lastReportedRemoteSource = null;
          _pendingDiscontinuity = false;
          retainedActiveSession = false;
        }
        sessionPrepared = true;
      } else if (!legacyIdentityMode &&
          retainedActiveSession &&
          !((decision?.retainTracker ?? false) &&
              retainTrackerOnSameEpisode)) {
        await finishActiveSession(flushRemote: true);
        if (_disposed || opSeq != _logicalOperationSeq) {
          return const MultiSourcePlaybackResult(
            outcome: MultiSourcePlaybackOutcome.cancelled,
          );
        }
        _lastCommittedRevision = 0;
        _lastReportedRemoteSource = null;
        _pendingDiscontinuity = false;
        retainedActiveSession = false;
      }

      final MediaOpenRequest request;
      if (providedRequest != null) {
        request = MediaOpenRequest(
          uri: providedRequest.uri,
          headers: providedRequest.headers,
          startPosition: Duration(milliseconds: math.max(0, resumeMs)),
          autoPlay: providedRequest.autoPlay,
          externalSubtitles: providedRequest.externalSubtitles,
        );
      } else {
        final resolved = await _resolveCandidateRequest(
          candidate: candidate,
          endpointsById: plan.endpointsById,
          startPositionMs: resumeMs,
        );
        if (_disposed || opSeq != _logicalOperationSeq) {
          return const MultiSourcePlaybackResult(
            outcome: MultiSourcePlaybackOutcome.cancelled,
          );
        }
        if (resolved.request == null) {
          failedSet.add(candidate.key);
          lastFailure = resolved.failure;
          _publishSnapshot();
          continue;
        }
        request = resolved.request!;
      }

      final MediaItem item;
      final PlaybackQueue queue;
      if (providedQueue != null) {
        final index = _providedQueueIndex(providedQueue, episode, candidate);
        item = index >= 0
            ? providedQueue[index].item
            : _buildCommunityItem(
                candidate: candidate,
                logicalKey: episode,
                title: providedTitle ?? candidate.providerItemId,
              );
        queue = PlaybackQueue(entries: providedQueue, currentIndex: index);
      } else {
        item = _buildMediaItem(
          candidate: candidate,
          logicalKey: episode,
          series: plan.series,
          episode: plan.episode,
        );
        if (localCatalogue != null) {
          // The player and progress tracker use the actual file identity.
          // Navigation retains the catalogue key, including on a return trip.
          final entries = localCatalogue.entries.toList();
          final row = localCatalogue.current!;
          entries[localCatalogue.currentIndex] = PlaybackQueueEntry(
            item: item,
            localPath: item.locator,
            logicalEpisodeKey: row.logicalEpisodeKey,
            seasonNumber: row.seasonNumber,
            episodeNumber: row.episodeNumber,
            seriesDisplayTitle: row.seriesDisplayTitle,
            episodeDisplayTitle: row.episodeDisplayTitle,
            isNonMainFeatureOverride: row.isNonMainFeature,
          );
          queue = PlaybackQueue(entries: entries, currentIndex: localCatalogue.currentIndex);
        } else {
          final entries = [
            ...siblings,
            _queueEntry(episode, plan.episode, plan.series, item),
          ];
          mergeSort(entries, compare: _compareQueueEntries);
          queue = PlaybackQueue(
            entries: entries,
            currentIndex: entries.indexWhere((e) => e.logicalEpisodeKey == episode),
          );
        }
      }

      _closingChapters = null;
      _activeLogicalEpisode = episode;
      _activeSource = candidate;
      _activeFacts = plan.facts[candidate.key];
      _activeEpisodeRecord = plan.episode;
      _activeCandidates = plan.candidates;
      _activeExpectedUri = request.uri;
      _lastKnownPositionMs = resumeMs;
      _restoreTargetMs = resumeMs;
      _restoreBookmarkMs = autoResume && bookmarkMs > 0 ? bookmarkMs : null;
      _lastKnownDurationMs = initialDurationMs;
      _activeOpened = false;
      _activeCompletedEof = false;
      _activeFailed = false;
      _pendingDiscontinuity = true;
      _activeStreamIdentity = policyIdentity;
      _activePartitionIdentity = partitionIdentity;
      _activeAdmission = decision;

      var opened = false;
      try {
        opened = await _openWithContext(
          item,
          queue: queue,
          isCurrentOperation: () =>
              !_disposed && opSeq == _logicalOperationSeq,
          preResolvedRequest: request,
          logicalEpisode: episode,
          sourceRef: candidate,
          startPositionMs: resumeMs,
          preloadedPreference: plan.preference,
          showToast: showToast,
          suppressFailureUi: true,
          onGenerationAssigned: (gen) {
            _resolvingOpen = false;
            if (legacyIdentityMode) {
              _activeTracker ??= EffectiveWatchTracker(episode);
            } else {
              final existingTracker = _activeTracker;
              if (existingTracker == null ||
                  existingTracker.episode != episode) {
                _activeTracker = EffectiveWatchTracker(
                  episode,
                  stream: policyIdentity!,
                  streamAdmission: _streamAdmission,
                );
              } else if (existingTracker.streamIdentity != policyIdentity) {
                existingTracker.switchStream(
                  policyIdentity!,
                  hasOwnBreakpoint: hasOwnBreakpoint,
                  explicitNearbyAttempt: nearbyAttempt,
                );
              }
            }
            _activePlaybackGeneration = gen;
            _setActiveSubtitleIdentity(
              generation: gen,
              sourceKey: candidate.key,
              facts: plan.facts[candidate.key],
            );
          },
        );
      } on PlaybackConnectionFailure catch (error) {
        lastFailure = error.report;
        opened = false;
      } catch (_) {
        lastFailure ??= ConnectionReport(status: ConnectionStatus.unknown);
        opened = false;
      }

      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      if (opened) {
        _activeOpened = true;
        _activeFailed = false;
        _publishSnapshot();
        await _writeExactPartition(
          identity: partitionIdentity,
          episode: episode,
          source: candidate,
          positionMs: bookmarkMs,
          durationMs: _lastKnownDurationMs,
          watchedMs: _activeTracker?.watchedMs ?? inheritedWatchedMs,
          completed: inheritedCompleted,
          eof: false,
          recommendNext: inheritedRecommendNext,
          paused: false,
          at: _nowUtc(),
        );
        if (_disposed || opSeq != _logicalOperationSeq) {
          return const MultiSourcePlaybackResult(
            outcome: MultiSourcePlaybackOutcome.cancelled,
          );
        }
        try {
          await _workspaceLibrary.recordOpened(
            episode,
            _nowUtc(),
            positionMs: bookmarkMs,
            durationMs: _lastKnownDurationMs,
            revision: plan.episode?.revision,
            source: candidate.key,
          );
        } catch (_) {
          // Read-only data directories must not interrupt playback.
        }
        if (_disposed || opSeq != _logicalOperationSeq) {
          return const MultiSourcePlaybackResult(
            outcome: MultiSourcePlaybackOutcome.cancelled,
          );
        }
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.playing,
          action: action,
          logicalEpisode: episode,
          activeSource: candidate,
          admission: decision,
          streamIdentity: partitionIdentity,
        );
      }

      failedSet.add(candidate.key);
      lastFailure ??= ConnectionReport(status: ConnectionStatus.unknown);
      _activeSubtitleIdentity = null;
      _activeOpened = false;
      _activeFailed = true;
      if (legacyIdentityMode) {
        _activeTracker?.switchSource(episode);
      } else {
        if (!retainedActiveSession) {
          _activeTracker = null;
        }
        if (referenceIdentity == null) {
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
      _pendingDiscontinuity = true;
      _publishSnapshot();
    }

    await finishActiveSession(flushRemote: false);
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    await _closeCurrentSession();
    final safeMsg =
        lastFailure?.safeMessage ??
        _unavailableMessage(PlaybackUnavailableReason.noPlayableSource);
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
  }, automatic: automatic);

  /// Switches the currently playing logical episode to [nextSource] while
  /// retaining accumulated `watchedMs` (`EffectiveWatchTracker.switchSource`)
  /// and resuming from the current playback position.
  Future<MultiSourcePlaybackResult> switchActiveSource(
    SourceItemRef nextSource, {
    bool showToast = true,
  }) async {
    final episode = _activeLogicalEpisode;
    if (_disposed || episode == null) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.unavailable,
        message: '当前未在播放剧集',
      );
    }
    _failedByEpisode[episode]?.remove(nextSource.key);
    return openLogicalEpisode(
      episode,
      startPositionMs: _lastKnownPositionMs,
      preferredSource: nextSource,
      showToast: showToast,
      retainTrackerOnSameEpisode: true,
      explicitNearbyAttempt: true,
    );
  }

  /// Invoked when the playback backend reports `open` completed for
  /// [generation]. Triggers non-blocking certified external subtitle mounting.
  Future<void> onMediaOpened(int generation) async {
    if (_disposed || generation != _activePlaybackGeneration) return;
    _activeOpened = true;
    final source = _activeSource;
    if (source == null || source.kind == MediaSourceKind.localFile) return;
    await _loadRemoteExternalSubtitles(generation, source, _activeFacts);
  }

  /// Feeds backend transport/position samples into [EffectiveWatchTracker]
  /// and executes atomic `ProgressCommit` + `PendingPlaybackReport` writes.
  Future<void> onPlaybackState(int generation, PlaybackState state) async {
    final tracker = _activeTracker;
    final source = _activeSource;
    if (_disposed ||
        tracker == null ||
        source == null ||
        generation != _activePlaybackGeneration) {
      return;
    }
    if (state.currentUri != null &&
        _activeExpectedUri != null &&
        state.currentUri != _activeExpectedUri) {
      return;
    }

    final erroneousCompletion =
        state.status == PlaybackStatus.completed &&
        (state.errorMessage?.trim().isNotEmpty ?? false);
    if (state.status == PlaybackStatus.error || erroneousCompletion) {
      _activeFailed = true;
      if (_activeOpened && !_failoverInProgress && !_resolvingOpen) {
        unawaited(_handleMidPlaybackFailover(generation, source));
      }
      return;
    }

    if (state.position > Duration.zero ||
        state.status == PlaybackStatus.playing ||
        state.status == PlaybackStatus.paused) {
      _lastKnownPositionMs = math.max(0, state.position.inMilliseconds);
      if (_lastKnownPositionMs > _restoreTargetMs || (_activeOpened && _pendingDiscontinuity)) {
        _restoreBookmarkMs = null;
      }
    }
    if (state.duration.inMilliseconds > 0) {
      _lastKnownDurationMs = state.duration.inMilliseconds;
    }

    final discontinuity = _pendingDiscontinuity;
    _pendingDiscontinuity = false;

    final events = tracker.sample(
      elapsedMs: _elapsedMs(),
      state: state,
      discontinuity: discontinuity,
    );
    if (events.isEmpty) {
      _publishSnapshot();
      return;
    }
    final eof = state.status == PlaybackStatus.completed;
    if (eof) _activeCompletedEof = true;
    final paused = state.status == PlaybackStatus.paused;
    final snapshot = (
      episode: tracker.episode,
      source: source,
      episodeRecord: _activeEpisodeRecord,
      positionMs: _lastKnownPositionMs,
      durationMs: _lastKnownDurationMs,
      watchedMs: tracker.watchedMs,
      paused: paused,
      eof: eof,
      streamIdentity: _activePartitionIdentity,
    );
    // EOF can admit Playing and Stopped on the same tick. A synchronous
    // snapshot listener can close the session, so enqueue both first.
    final pending = Future.wait([
      for (final event in events)
        _enqueueCommit(() => _persistAndDispatch(snapshot, event)),
    ]);
    _publishSnapshot();
    await pending;
  }

  /// Closes any active [EffectiveWatchTracker], persists final admitted
  /// progress + `Stopped` outbox item atomically to SQLite, and optionally
  /// flushes pending remote reports before returning.
  Future<void> finishActiveSession({
    bool flushRemote = false,
    Duration flushTimeout = const Duration(milliseconds: 800),
  }) async {
    _activeSubtitleIdentity = null;
    _subtitleVersionEpoch++;
    final tracker = _activeTracker;
    final source = _activeSource;
    final record = _activeEpisodeRecord;
    final positionMs = _lastKnownPositionMs;
    final durationMs = _lastKnownDurationMs;
    final wasOpened = _activeOpened;
    final reachedEof = _activeCompletedEof;
    final restoreBookmark = _restoreBookmarkMs;
    final partitionIdentity = _activePartitionIdentity;
    final failedSession = _activeFailed;
    final terminalEd = tracker != null && tracker.eligible() && !reachedEof &&
        EffectiveWatchPolicy.recommendNext(
          chapters: _closingChapters ?? _chapters?.call() ?? const [],
          positionMs: positionMs, durationMs: durationMs,
        );

    _closingChapters = null;
    _activeTracker = null;
    _activePlaybackGeneration = null;
    _activeLogicalEpisode = null;
    _activeSource = null;
    _activeFacts = null;
    _activeEpisodeRecord = null;
    _activeCandidates = const <SourceItemRef>[];
    _activeExpectedUri = null;
    _activeOpened = false;
    _activeCompletedEof = false;
    _activeFailed = false;
    _pendingDiscontinuity = false;
    _activeStreamIdentity = null;
    _activePartitionIdentity = null;
    _activeAdmission = null;
    _publishSnapshot();

    if (tracker != null && source != null) {
      final stopEvents = tracker.close();
      if (stopEvents.isNotEmpty) {
        final snapshot = (
          episode: tracker.episode,
          source: source,
          episodeRecord: record,
          positionMs: positionMs,
          durationMs: durationMs,
          watchedMs: tracker.watchedMs,
          paused: false,
          eof: false,
          streamIdentity: partitionIdentity,
        );
        for (final event in stopEvents) {
          await _enqueueCommit(
            () => _persistAndDispatch(
              snapshot,
              event,
              dispatchRemote: flushRemote,
            ),
          );
        }
      } else if (!reachedEof && tracker.eligible(force: true)) {
        final snapshot = (
          episode: tracker.episode,
          source: source,
          episodeRecord: record,
          positionMs: positionMs,
          durationMs: durationMs,
          watchedMs: tracker.watchedMs,
          paused: false,
          eof: false,
          streamIdentity: partitionIdentity,
        );
        await _enqueueCommit(() => _persistProgressOnly(snapshot));
      } else if (wasOpened && !reachedEof && positionMs > 0 && restoreBookmark == null) {
        try {
          await _workspaceLibrary.recordOpened(tracker.episode, _nowUtc(),
              positionMs: positionMs, durationMs: durationMs, revision: record?.revision);
        } catch (_) {
          // A local bookmark must never prevent closing or switching media.
        }
      }
      if (terminalEd && _lastCommittedRevision > 0) {
        try {
          await _workspaceLibrary.recordOpened(tracker.episode, _nowUtc(),
              positionMs: positionMs, durationMs: durationMs,
              revision: _lastCommittedRevision, terminalEd: true, source: source.key);
        } catch (_) {
          // Keep committed progress even if this optional projection fails.
        }
      }
      final naturalEof = reachedEof && !failedSession;
      if (partitionIdentity != null &&
          (wasOpened ||
              positionMs > 0 ||
              tracker.watchedMs > 0 ||
              naturalEof)) {
        await _writeExactPartition(
          identity: partitionIdentity,
          episode: tracker.episode,
          source: source,
          positionMs: positionMs,
          durationMs: durationMs,
          watchedMs: tracker.watchedMs,
          completed: naturalEof ||
              EffectiveWatchPolicy.completed(
                positionMs: positionMs,
                durationMs: durationMs,
              ),
          eof: naturalEof,
          recommendNext: terminalEd,
          paused: false,
          at: _nowUtc(),
        );
      }
    }

    if (_commitTail != null) {
      await _commitTail;
    }
    if (flushRemote &&
        !_disposed &&
        (tracker != null || _lastReportedRemoteSource != null) &&
        _workspaceLibrary.currentRepository != null) {
      final deadline = Completer<void>();
      final timer = Timer(flushTimeout, deadline.complete);
      _flushDeadlines[timer] = deadline;
      try {
        await Future.any<void>([
          _workspaceLibrary.flushPendingReports().then<void>((_) {}),
          deadline.future,
        ]);
      } catch (_) {
        // Offline / timed out reports remain durable in SQLite outbox.
      } finally {
        timer.cancel();
        _flushDeadlines.remove(timer);
      }
    }
  }

  /// Invalidates active external subtitles (e.g. when track/source version
  /// changes) so in-flight downloads cannot mount.
  void invalidateExternalSubtitles() {
    _subtitleVersionEpoch++;
    final current = _activeSubtitleIdentity;
    if (current != null) {
      _activeSubtitleIdentity = (
        generation: current.generation,
        sourceKey: current.sourceKey,
        version: '${current.version ?? 'v'}-$_subtitleVersionEpoch',
      );
    }
  }

  Future<void> _flushPreviousSourceStopBeforeSwitch({
    required SourceItemRef nextSource,
  }) async {
    final prevRemote = _lastReportedRemoteSource;
    final tracker = _activeTracker;
    if (prevRemote == null ||
        prevRemote.key == nextSource.key ||
        tracker == null ||
        !tracker.eligible(force: true)) {
      return;
    }
    final snapshot = (
      episode: tracker.episode,
      source: prevRemote,
      episodeRecord: _activeEpisodeRecord,
      positionMs: _lastKnownPositionMs,
      durationMs: _lastKnownDurationMs,
      watchedMs: tracker.watchedMs,
      paused: false,
      eof: false,
      streamIdentity: _activePartitionIdentity,
    );
    await _enqueueCommit(
      () => _persistAndDispatch(snapshot, PlaybackReportEvent.stopped),
    );
  }

  Future<void> _handleMidPlaybackFailover(
    int generation,
    SourceItemRef failedSource,
  ) async {
    if (_disposed ||
        _failoverInProgress ||
        generation != _activePlaybackGeneration) {
      return;
    }
    final episode = _activeLogicalEpisode;
    if (episode == null) return;
    _failoverInProgress = true;
    try {
      _failedByEpisode
          .putIfAbsent(episode, () => <SourceItemKey>{})
          .add(failedSource.key);
      _activeFailed = true;
      if (_activeStreamIdentity == null) {
        _activeTracker?.switchSource(episode);
      }
      _pendingDiscontinuity = true;
      await openLogicalEpisode(
        episode,
        startPositionMs: _lastKnownPositionMs,
        retainTrackerOnSameEpisode: true,
        showToast: true,
      );
    } finally {
      _failoverInProgress = false;
    }
  }

  Future<StreamPartitionProgress?> _readExactPartition(
    StreamIdentity? identity,
  ) async {
    final reader = readStreamPartition;
    if (_disposed || identity == null || reader == null) return null;
    try {
      return await reader(identity);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeExactPartition({
    required StreamIdentity? identity,
    required LogicalEpisodeKey episode,
    required SourceItemRef source,
    required int positionMs,
    required int durationMs,
    required int watchedMs,
    required bool completed,
    required bool eof,
    required bool recommendNext,
    required bool paused,
    required DateTime at,
  }) async {
    final writer = writeStreamPartition;
    if (_disposed || identity == null || writer == null) return;
    if (positionMs <= 0 &&
        watchedMs <= 0 &&
        !completed &&
        !eof &&
        !recommendNext) {
      return;
    }
    try {
      await writer(
        identity,
        StreamPartitionWrite(
          episode: episode,
          source: source,
          positionMs: math.max(0, positionMs),
          durationMs: math.max(0, durationMs),
          watchedMs: math.max(0, watchedMs),
          completed: completed,
          eof: eof,
          recommendNext: recommendNext,
          paused: paused,
          at: at,
        ),
      );
    } catch (_) {
      // Exact partition persistence must never interrupt legacy persistence.
    }
  }

  Future<({MediaOpenRequest? request, ConnectionReport? failure})>
  _resolveCandidateRequest({
    required SourceItemRef candidate,
    required Map<String, MediaSourceEndpoint> endpointsById,
    required int startPositionMs,
  }) async {
    final start = Duration(milliseconds: math.max(0, startPositionMs));
    if (candidate.kind == MediaSourceKind.localFile) {
      final path = _resolveLocalFilePath(candidate);
      if (path == null || !await File(path).exists()) {
        return (
          request: null,
          failure: ConnectionReport(status: ConnectionStatus.notFound),
        );
      }
      final subs = _localMediaProvider != null
          ? await _localMediaProvider.findSiblingSubtitles(path)
          : const <String>[];
      return (
        request: MediaOpenRequest(
          uri: path,
          startPosition: start,
          externalSubtitles: subs,
        ),
        failure: null,
      );
    }

    final endpoint = endpointsById[candidate.endpointId];
    final adapter = endpoint != null
        ? _workspaceLibrary.adapterForEndpoint(endpoint)
        : await _workspaceLibrary.adapterForEndpointId(candidate.endpointId);
    if (adapter == null) {
      return (
        request: null,
        failure: ConnectionReport(status: ConnectionStatus.unsupported),
      );
    }
    try {
      final resolved = await adapter.resolveSource(candidate);
      return (
        request: MediaOpenRequest(
          uri: resolved.uri,
          headers: resolved.headers,
          startPosition: start,
          autoPlay: resolved.autoPlay,
          externalSubtitles: resolved.externalSubtitles,
        ),
        failure: null,
      );
    } on PlaybackConnectionFailure catch (error) {
      return (request: null, failure: error.report);
    } on CredentialStoreException {
      return (
        request: null,
        failure: ConnectionReport(status: ConnectionStatus.authFailed),
      );
    } catch (_) {
      return (
        request: null,
        failure: ConnectionReport(status: ConnectionStatus.unknown),
      );
    }
  }

  static String? _resolveLocalFilePath(SourceItemRef candidate) {
    final raw = candidate.locator?.trim();
    if (raw != null && raw.isNotEmpty) {
      if (raw.startsWith('file://')) {
        try {
          return Uri.parse(raw).toFilePath();
        } catch (_) {
          return null;
        }
      }
      return raw;
    }
    final id = candidate.providerItemId.trim();
    return id.isEmpty ? null : id;
  }

  /// Only project catalog metadata here. Actual file checks, authentication
  /// and failover run when the user selects an episode, never for every row.
  Future<List<PlaybackQueueEntry>> _queueSiblings(EpisodePlaybackPlan plan) async {
    final id = plan.logicalKey.resolvedSeriesId;
    final rows = await _workspaceLibrary.episodesForResolvedSeries(id);
    final repo = _workspaceLibrary.currentRepository;
    if (repo == null || _disposed) return const [];
    return repo.readCatalogSnapshot((view) async {
      final overrides = await view.overrides();
      final identity = IdentityResolutionEngine(overrides);
      // sourceItems filters by original series. A merge or split can bring
      // in sources from another series, including sources with the same key.
      final projected = overrides.any((o) =>
          o.revertedAt == null && identity.resolveSeries(o.toSeriesId) == id);
      final sources = await view.sourceItems(seriesCanonicalId: projected ? null : id);
      final grouped = <String, List<SourceItemRef>>{};
      for (final source in sources) {
        final key = source.episodeKey;
        if (key == null || key == plan.logicalKey.episodeKey ||
            identity.resolve(source) != id) {
          continue;
        }
        (grouped[key] ??= []).add(source);
      }
      final selection = SourceSelectionPolicy(
        identity: identity,
        facts: await view.factsForKeys([
          for (final items in grouped.values)
            for (final source in items) source.key,
        ]),
        disabledEndpoints: {
          for (final endpoint in plan.endpointsById.values)
            if (!endpoint.enabled) endpoint.endpointId,
        },
      );
      final entries = <PlaybackQueueEntry>[];
      for (final row in rows) {
        final options = grouped[row.episodeKey];
        if (options == null || !LogicalEpisodeKey.isValid(id, row.episodeKey)) continue;
        final key = LogicalEpisodeKey(id, row.episodeKey);
        final source = selection.candidates(key, options)
            .where((s) => _failedByEpisode[key]?.contains(s.key) != true).firstOrNull;
        if (source == null) continue;
        final item = _buildMediaItem(
          candidate: source, logicalKey: key, series: plan.series, episode: row,
        );
        entries.add(_queueEntry(key, row, plan.series, item));
      }
      return entries;
    });
  }

  static int _providedQueueIndex(
    List<PlaybackQueueEntry> entries,
    LogicalEpisodeKey episode,
    SourceItemRef source,
  ) {
    var index = entries.indexWhere(
      (entry) =>
          entry.logicalEpisodeKey == episode &&
          entry.item.providerId == source.endpointId &&
          entry.item.id == source.providerItemId,
    );
    if (index >= 0) return index;
    index = entries.indexWhere((entry) => entry.logicalEpisodeKey == episode);
    if (index >= 0) return index;
    return entries.indexWhere(
      (entry) =>
          entry.item.providerId == source.endpointId &&
          entry.item.id == source.providerItemId,
    );
  }

  MediaItem _buildCommunityItem({
    required SourceItemRef candidate,
    required LogicalEpisodeKey logicalKey,
    required String title,
  }) {
    final safeLocator =
        candidate.locator ??
        'vela-source://${candidate.endpointId}/${candidate.providerItemId}';
    return MediaItem(
      id: candidate.providerItemId,
      providerId: candidate.endpointId,
      kind: candidate.kind,
      displayTitle: title,
      locator: safeLocator,
      episodeIdentity: MediaEpisodeIdentity(
        episodeKey: logicalKey.episodeKey,
        episodeIndex: 1,
        episodeTitle: title,
        series: MediaIdentity(
          canonicalId: logicalKey.resolvedSeriesId,
          librarySeriesId: logicalKey.resolvedSeriesId,
          title: title,
          externalIds: const <String, String>{},
        ),
      ),
    );
  }

  static PlaybackQueueEntry _queueEntry(
    LogicalEpisodeKey key,
    LibraryEpisodeRecord? row,
    LibrarySeriesRecord? series,
    MediaItem item,
  ) => PlaybackQueueEntry(
    item: item,
    logicalEpisodeKey: key,
    seasonNumber: row?.seasonNumber,
    episodeNumber: row?.episodeNumber,
    seriesDisplayTitle: series?.displayTitle,
    episodeDisplayTitle: row?.title,
    localPath: item.kind == MediaSourceKind.localFile ? item.locator : null,
    duration: item.duration,
    isNonMainFeatureOverride:
        key.episodeKey.startsWith('sp_') || key.episodeKey.startsWith('sp-'),
  );

  static int _compareQueueEntries(PlaybackQueueEntry a, PlaybackQueueEntry b) {
    if (a.isNonMainFeature != b.isNonMainFeature) return a.isNonMainFeature ? 1 : -1;
    final season = (a.seasonNumber ?? 1).compareTo(b.seasonNumber ?? 1);
    if (season != 0) return season;
    final number = (a.episodeNumber ?? 0).compareTo(b.episodeNumber ?? 0);
    if (number != 0 || a.episodeNumber != null) return number;
    if (a.localPath == null || b.localPath == null) {
      if (a.localPath == b.localPath) return 0;
      return a.localPath == null ? 1 : -1;
    }
    return compareLocalDropPaths(a.localPath!, b.localPath!);
  }

  MediaItem _buildMediaItem({
    required SourceItemRef candidate,
    required LogicalEpisodeKey logicalKey,
    required LibrarySeriesRecord? series,
    required LibraryEpisodeRecord? episode,
  }) {
    final seriesTitle = series?.displayTitle ?? '';
    final episodeTitle = episode?.title ?? '';
    final epNum = episode?.episodeNumber;
    final displayTitle = episodeTitle.trim().isNotEmpty
        ? episodeTitle.trim()
        : (seriesTitle.trim().isNotEmpty
              ? (epNum != null ? '$seriesTitle · 第 $epNum 集' : seriesTitle)
              : candidate.providerItemId);
    // Keep persistent locator free of any sensitive query/userinfo/headers.
    final safeLocator = candidate.kind == MediaSourceKind.localFile
        ? (_resolveLocalFilePath(candidate) ?? candidate.providerItemId)
        : (candidate.locator ??
              'vela-source://${candidate.endpointId}/${candidate.providerItemId}');

    final identity = MediaEpisodeIdentity(
      episodeKey: logicalKey.episodeKey,
      episodeIndex: epNum ?? 1,
      episodeNumber: epNum,
      episodeTitle: episodeTitle.trim().isEmpty ? null : episodeTitle,
      series: MediaIdentity(
        canonicalId: logicalKey.resolvedSeriesId,
        librarySeriesId: logicalKey.resolvedSeriesId,
        seriesKey: logicalKey.resolvedSeriesId,
        bangumiId: int.tryParse(series?.externalIds['bangumi'] ?? ''),
        title: seriesTitle.isNotEmpty ? seriesTitle : displayTitle,
        coverUri: series?.coverUri,
        externalIds: series?.externalIds ?? const <String, String>{},
      ),
    );
    return MediaItem(
      id: candidate.providerItemId,
      providerId: candidate.endpointId,
      kind: candidate.kind,
      displayTitle: displayTitle,
      locator: safeLocator,
      duration: (episode?.durationMs ?? 0) > 0
          ? Duration(milliseconds: episode!.durationMs)
          : null,
      episodeIdentity: identity,
      metadata: {
        'originalTitle': ?series?.originalTitle,
        if (episode?.seasonNumber case final season?) 'seasonNumber': '$season',
        if (epNum != null) 'seasonEpisodeNumber': '$epNum',
        if (series != null)
          for (final pair in series.externalIds.entries)
            if (pair.key.startsWith('alias_auto_')) pair.key: pair.value,
      },
    );
  }

  void _setActiveSubtitleIdentity({
    required int generation,
    required SourceItemKey sourceKey,
    SourceItemFacts? facts,
  }) {
    final baseVersion = facts?.etag ??
        facts?.modifiedAt?.millisecondsSinceEpoch.toString() ??
        'v${++_subtitleVersionEpoch}';
    _activeSubtitleIdentity = (
      generation: generation,
      sourceKey: sourceKey,
      version: baseVersion,
    );
  }

  SubtitleIdentity? _currentSubtitleIdentity(int generation) {
    if (_disposed || generation != _activePlaybackGeneration) return null;
    return _activeSubtitleIdentity;
  }

  Future<void> _loadRemoteExternalSubtitles(
    int generation,
    SourceItemRef source,
    SourceItemFacts? facts,
  ) async {
    try {
      final adapter = await _workspaceLibrary.adapterForEndpointId(
        source.endpointId,
      );
      if (_disposed ||
          generation != _activePlaybackGeneration ||
          _activeSource?.key != source.key ||
          adapter is! ExternalSubtitleProvider) {
        return;
      }

      List<RemoteSubtitleTrack> tracks;
      try {
        tracks = await (adapter as ExternalSubtitleProvider)
            .listExternalSubtitles(source.key);
      } catch (_) {
        tracks = facts?.subtitles ?? const <RemoteSubtitleTrack>[];
      }
      if (tracks.isEmpty ||
          _disposed ||
          generation != _activePlaybackGeneration ||
          _activeSource?.key != source.key) {
        return;
      }

      for (final track in tracks) {
        if (_disposed ||
            generation != _activePlaybackGeneration ||
            _activeSource?.key != source.key) {
          return;
        }
        try {
          final rawDesc = await (adapter as ExternalSubtitleProvider)
              .describeSubtitle(source.key, track);
          if (_disposed ||
              generation != _activePlaybackGeneration ||
              _activeSource?.key != source.key) {
            return;
          }
          final currentIdentity = _activeSubtitleIdentity;
          final effectiveVersion = rawDesc.version ?? currentIdentity?.version;
          final descriptor = rawDesc.version == effectiveVersion
              ? rawDesc
              : SubtitleFetchDescriptor(
                  sourceKey: rawDesc.sourceKey,
                  track: rawDesc.track,
                  requiresAuthentication: rawDesc.requiresAuthentication,
                  version: effectiveVersion,
                );
          if (currentIdentity != null &&
              currentIdentity.version != effectiveVersion) {
            _activeSubtitleIdentity = (
              generation: generation,
              sourceKey: source.key,
              version: effectiveVersion,
            );
          }

          Future<bool> mountRequest(Uri uri, Map<String, String> headers) async {
            if (_disposed ||
                generation != _activePlaybackGeneration ||
                _activeSource?.key != source.key) {
              return false;
            }
            final mountCallback = _externalSubtitleMount;
            if (mountCallback != null) {
              return mountCallback(
                generation: generation,
                descriptor: descriptor,
                current: () => _currentSubtitleIdentity(generation),
                uri: uri,
                headers: headers,
              );
            }
            final backend = _playerBackend;
            if (backend is LibmpvPlanBPlayerBackend) {
              return backend.loadExternalSubtitle(
                generation: generation,
                descriptor: descriptor,
                current: () => _currentSubtitleIdentity(generation),
                uri: uri,
                headers: headers,
              );
            }
            return false;
          }

          if (adapter is WebdavMediaSourceAdapter) {
            await adapter.withSubtitleRequest(source.key, track, mountRequest);
          } else if (adapter is MediaServerAdapterBase) {
            await adapter.withSubtitleRequest(source.key, track, mountRequest);
          }
        } catch (_) {
          // Individual external subtitle failures must never block playback.
        }
      }
    } catch (_) {
      // Optional subtitle discovery must never block video playback.
    }
  }

  Future<void> _enqueueCommit(Future<void> Function() action) {
    final prev = _commitTail;
    final next = prev == null ? action() : prev.then((_) => action());
    final tail = next.then<void>((_) {}, onError: (Object _) {});
    _commitTail = tail;
    tail.whenComplete(() {
      if (identical(_commitTail, tail)) _commitTail = null;
    });
    return next;
  }

  Future<void> _persistProgressOnly(
    ({
      LogicalEpisodeKey episode,
      SourceItemRef source,
      LibraryEpisodeRecord? episodeRecord,
      int positionMs,
      int durationMs,
      int watchedMs,
      bool paused,
      bool eof,
      StreamIdentity? streamIdentity,
    }) snapshot,
  ) async {
    if (_disposed) return;
    if (!EffectiveWatchPolicy.eligible(
      watchedMs: snapshot.watchedMs,
      durationMs: snapshot.durationMs,
    )) {
      return;
    }
    final repo = await _workspaceLibrary.ensureRepository();
    if (!_disposed && repo != null) {
      try {
        await repo.catalogTransaction((tx) async {
          await _writeProgressInTx(tx, snapshot);
        });
      } catch (_) {
        // The global library projection is optional for external streams.
      }
    }
    if (_disposed) return;
    await _writeExactPartition(
      identity: snapshot.streamIdentity,
      episode: snapshot.episode,
      source: snapshot.source,
      positionMs: snapshot.positionMs,
      durationMs: snapshot.durationMs,
      watchedMs: snapshot.watchedMs,
      completed: EffectiveWatchPolicy.completed(
        positionMs: snapshot.positionMs,
        durationMs: snapshot.durationMs,
        eof: snapshot.eof,
      ),
      eof: snapshot.eof,
      recommendNext: false,
      paused: snapshot.paused,
      at: _nowUtc(),
    );
    if (!_disposed) _workspaceLibrary.progressCommitted(snapshot.episode);
  }

  Future<void> _persistAndDispatch(
    ({
      LogicalEpisodeKey episode,
      SourceItemRef source,
      LibraryEpisodeRecord? episodeRecord,
      int positionMs,
      int durationMs,
      int watchedMs,
      bool paused,
      bool eof,
      StreamIdentity? streamIdentity,
    }) snapshot,
    PlaybackReportEvent event, {
    bool dispatchRemote = true,
  }) async {
    if (_disposed) return;
    if (!EffectiveWatchPolicy.eligible(
      watchedMs: snapshot.watchedMs,
      durationMs: snapshot.durationMs,
    )) {
      return;
    }
    final repo = await _workspaceLibrary.ensureRepository();
    var shouldQueueRemote = false;
    if (!_disposed && repo != null) {
      try {
        shouldQueueRemote =
            snapshot.source.kind != MediaSourceKind.localFile &&
            (await _workspaceLibrary.reporterForEndpointId(
                  snapshot.source.endpointId,
                )) !=
                null;
        await repo.catalogTransaction((tx) async {
          final nextRev = await _writeProgressInTx(tx, snapshot);
          if (shouldQueueRemote) {
            final played = EffectiveWatchPolicy.completed(
              positionMs: snapshot.positionMs,
              durationMs: snapshot.durationMs,
              eof: snapshot.eof,
            );
            final report = PendingPlaybackReport(
              reportKey: _reportKeyFor(snapshot.source),
              endpointId: snapshot.source.endpointId,
              providerItemId: snapshot.source.providerItemId,
              seriesCanonicalId: snapshot.episode.resolvedSeriesId,
              episodeKey: snapshot.episode.episodeKey,
              event: event,
              positionMs: snapshot.positionMs,
              durationMs: snapshot.durationMs,
              played: played,
              paused: snapshot.paused,
              revision: nextRev,
              updatedAt: _nowUtc(),
            );
            await tx.putPendingPlaybackReport(report);
            _lastReportedRemoteSource = snapshot.source;
          }
        });
      } catch (_) {
        // The global library/outbox projection is optional for external streams.
      }
    }
    if (_disposed) return;

    await _writeExactPartition(
      identity: snapshot.streamIdentity,
      episode: snapshot.episode,
      source: snapshot.source,
      positionMs: snapshot.positionMs,
      durationMs: snapshot.durationMs,
      watchedMs: snapshot.watchedMs,
      completed: EffectiveWatchPolicy.completed(
        positionMs: snapshot.positionMs,
        durationMs: snapshot.durationMs,
        eof: snapshot.eof,
      ),
      eof: snapshot.eof,
      recommendNext: false,
      paused: snapshot.paused,
      at: _nowUtc(),
    );

    if (!_disposed) _workspaceLibrary.progressCommitted(snapshot.episode);
    if (dispatchRemote && shouldQueueRemote && !_disposed) {
      unawaited(
        _workspaceLibrary
            .flushPendingReports(endpointId: snapshot.source.endpointId)
            .catchError((Object _) => null),
      );
    }
  }

  Future<int> _writeProgressInTx(
    LibraryCatalogTransaction tx,
    ({
      LogicalEpisodeKey episode,
      SourceItemRef source,
      LibraryEpisodeRecord? episodeRecord,
      int positionMs,
      int durationMs,
      int watchedMs,
      bool paused,
      bool eof,
      StreamIdentity? streamIdentity,
    }) snapshot,
  ) async {
    final existingEpisodes = await tx.episodes(
      snapshot.episode.resolvedSeriesId,
    );
    final existingEp = existingEpisodes
        .where((e) => e.episodeKey == snapshot.episode.episodeKey)
        .firstOrNull;
    // The projection chooses the highest revision across all merge members.
    // Read the live journal here, since another write can follow open().
    var latestRevision = existingEp?.revision ?? 0;
    final journal = await tx.overrides();
    final identity = IdentityResolutionEngine(journal);
    final root = snapshot.episode.resolvedSeriesId;
    final members = {
      for (final decision in journal)
        if (decision.kind == IdentityOverrideKind.merge &&
            decision.revertedAt == null &&
            identity.resolveSeries(decision.fromSeriesId) == root)
          decision.fromSeriesId,
    };
    for (final member in members) {
      for (final row in await tx.episodes(member)) {
        if (row.episodeKey == snapshot.episode.episodeKey) {
          latestRevision = math.max(latestRevision, row.revision);
        }
      }
    }
    final reportKey = _reportKeyFor(snapshot.source);
    final existingReports = await tx.pendingPlaybackReports(
      endpointId: snapshot.source.endpointId,
    );
    final existingRep = existingReports
        .where((r) => r.reportKey == reportKey)
        .firstOrNull;
    final nextRev = math.max(
          _lastCommittedRevision,
          math.max(latestRevision, existingRep?.revision ?? 0),
        ) +
        1;
    _lastCommittedRevision = nextRev;

    final record = snapshot.episodeRecord;
    if (existingEp == null && record != null) {
      await tx.patchEpisodeMetadata(
        EpisodeMetadataPatch(
          seriesCanonicalId: snapshot.episode.resolvedSeriesId,
          episodeKey: snapshot.episode.episodeKey,
          title: record.title.trim().isEmpty ? null : record.title,
          seasonNumber: record.seasonNumber,
          episodeNumber: record.episodeNumber,
          durationMs: snapshot.durationMs > 0
              ? snapshot.durationMs
              : (record.durationMs > 0 ? record.durationMs : null),
        ),
      );
    }
    await tx.commitProgress(
      ProgressCommit(
        episode: snapshot.episode,
        positionMs: snapshot.positionMs,
        durationMs: snapshot.durationMs,
        watchedMs: snapshot.watchedMs,
        revision: nextRev,
        updatedAt: _nowUtc(),
        eof: snapshot.eof,
      ),
    );
    return nextRev;
  }

  static String _reportKeyFor(SourceItemRef source) {
    final candidate = '${source.endpointId}:${source.providerItemId}';
    if (RemoteScanBatchBuilder.isSafeMetadataText(candidate)) {
      return candidate;
    }
    return 'report:${RemoteScanBatchBuilder.safeHashId(candidate)}';
  }

  static String _unavailableMessage(PlaybackUnavailableReason? reason) =>
      switch (reason) {
        PlaybackUnavailableReason.missingEpisode => '缺少可播放剧集',
        PlaybackUnavailableReason.ambiguousEpisode => '剧集编号不明确，请在剧集列表中选择',
        _ => '暂无可用片源',
      };

  void _publishSnapshot() {
    if (_disposed) return;
    final episode = _activeLogicalEpisode;
    final source = _activeSource;
    if (episode == null || source == null) {
      _activeSessionNotifier.value = null;
      return;
    }
    _activeSessionNotifier.value = MultiSourceSessionSnapshot(
      logicalEpisode: episode,
      activeSource: source,
      candidates: List<SourceItemRef>.unmodifiable(_activeCandidates),
      failedSources: Set<SourceItemKey>.unmodifiable(
        _failedByEpisode[episode] ?? const <SourceItemKey>{},
      ),
      watchedMs: _activeTracker?.watchedMs ?? 0,
      eligible: _activeTracker?.eligible() ?? false,
      admission: _activeAdmission,
      streamIdentity: _activeStreamIdentity,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _flushDeadlines.entries) {
      entry.key.cancel();
      if (!entry.value.isCompleted) entry.value.complete();
    }
    _flushDeadlines.clear();
    _logicalOperationSeq++;
    _activeSubtitleIdentity = null;
    _activeSessionNotifier.dispose();
  }
}
