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
  });

  final MultiSourcePlaybackOutcome outcome;
  final SeriesPlaybackAction? action;
  final LogicalEpisodeKey? logicalEpisode;
  final SourceItemRef? activeSource;
  final ConnectionStatus? connectionStatus;
  final String? message;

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
  });

  final LogicalEpisodeKey logicalEpisode;
  final SourceItemRef activeSource;
  final List<SourceItemRef> candidates;
  final Set<SourceItemKey> failedSources;
  final int watchedMs;
  final bool eligible;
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
    int Function()? elapsedMs,
    DateTime Function()? nowUtc,
  }) : _nowUtc = nowUtc ?? (() => DateTime.now().toUtc()) {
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
  bool _failoverInProgress = false;
  bool _pendingDiscontinuity = false;

  EffectiveWatchTracker? _activeTracker;
  int _lastCommittedRevision = 0;
  SourceItemRef? _lastReportedRemoteSource;
  Future<void>? _commitTail;

  int _subtitleVersionEpoch = 0;
  SubtitleIdentity? _activeSubtitleIdentity;
  bool _disposed = false;

  ValueListenable<MultiSourceSessionSnapshot?> get activeSessionNotifier =>
      _activeSessionNotifier;

  LogicalEpisodeKey? get activeLogicalEpisode => _activeLogicalEpisode;
  SourceItemRef? get activeSource => _activeSource;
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
  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    ({int positionMs, DateTime at})? legacyBookmark,
    bool showToast = true,
    bool retainTrackerOnSameEpisode = false,
    SeriesPlaybackAction? action,
    bool automatic = false,
  }) => _resolveOpen((opSeq) async {
    final previousFailures = _failedByEpisode[episode] ?? const <SourceItemKey>{};
    final plan = await _workspaceLibrary.resolveEpisodePlaybackPlan(
      episode.resolvedSeriesId,
      episode.episodeKey,
      failedSources: previousFailures,
      previousSource: _activeLogicalEpisode?.resolvedSeriesId == episode.resolvedSeriesId ? _activeSource : null,
      preferQuality: _preferences?.call().preferQualitySource ?? false,
      preferredSource: preferredSource,
    );
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    if (plan == null || plan.candidates.isEmpty) {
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
    final failedSet = _failedByEpisode.putIfAbsent(episode, () => <SourceItemKey>{});
    final siblings = await _queueSiblings(plan);
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    final resume = plan.episode == null ? null : _workspaceLibrary.resumeEpisode(plan.episode!);
    final legacy = resume?.lastWatchedAt == null && resume?.completed != true
        ? legacyBookmark : null;
    final bookmarkMs = math.max(
      0,
      startPositionMs ?? legacy?.positionMs ??
          (resume != null &&
                  !resume.completed &&
                  EffectiveWatchPolicy.eligible(
                    watchedMs: resume.watchedMs ?? 30000,
                    durationMs: resume.durationMs,
                  )
              ? resume.lastPositionMs
              : 0),
    );

    final autoResume = startPositionMs == null || action != null;
    final prefs = _preferences?.call() ?? PlaybackPreferences.defaults;
    final resumeMs = autoResume
        ? prefs.resumeTargetMs(bookmarkMs, legacy?.at ?? resume?.lastWatchedAt, _nowUtc())
        : bookmarkMs;
    final sameEpisode =
        retainTrackerOnSameEpisode && _activeTracker?.episode == episode;
    if (sameEpisode) {
      await _flushPreviousSourceStopBeforeSwitch(
        nextSource: plan.candidates.first,
      );
      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      _activeTracker!.switchSource(episode);
      _pendingDiscontinuity = true;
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
    }

    ConnectionReport? lastFailure;
    for (var i = 0; i < plan.candidates.length; i++) {
      if (_disposed || opSeq != _logicalOperationSeq) {
        return const MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.cancelled,
        );
      }
      final candidate = plan.candidates[i];
      if (failedSet.contains(candidate.key)) continue;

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

      final request = resolved.request!;
      final item = _buildMediaItem(
        candidate: candidate,
        logicalKey: episode,
        series: plan.series,
        episode: plan.episode,
      );
      final entries = [
        ...siblings,
        _queueEntry(episode, plan.episode, plan.series, item),
      ];
      mergeSort(entries, compare: _compareQueueEntries);
      final queue = PlaybackQueue(
        entries: entries,
        currentIndex: entries.indexWhere((e) => e.logicalEpisodeKey == episode),
      );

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
      _lastKnownDurationMs = plan.episode?.durationMs ?? 0;
      _activeOpened = false;
      _activeCompletedEof = false;
      _pendingDiscontinuity = true;

      var opened = false;
      try {
        opened = await _openWithContext(
          item,
          queue: queue,
          isCurrentOperation: () => !_disposed && opSeq == _logicalOperationSeq,
          preResolvedRequest: request,
          logicalEpisode: episode,
          sourceRef: candidate,
          startPositionMs: resumeMs,
          preloadedPreference: plan.preference,
          showToast: showToast,
          suppressFailureUi: true,
          onGenerationAssigned: (gen) {
            _resolvingOpen = false;
            _activeTracker ??= EffectiveWatchTracker(episode);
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
        _publishSnapshot();
        // Publish immediately, then finish the bounded history write before
        // returning success. Closing right after opening must not lose it.
        try {
          await _workspaceLibrary.recordOpened(episode, _nowUtc(),
              positionMs: bookmarkMs, durationMs: _lastKnownDurationMs,
              revision: plan.episode?.revision, source: candidate.key);
        } catch (_) {
          // Read-only data directories must not interrupt playback.
        }
        if (_disposed || opSeq != _logicalOperationSeq) {
          return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
        }
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.playing,
          action: action,
          logicalEpisode: episode,
          activeSource: candidate,
        );
      }

      failedSet.add(candidate.key);
      lastFailure ??= ConnectionReport(status: ConnectionStatus.unknown);
      _activeSubtitleIdentity = null;
      _activeOpened = false;
      _activeTracker?.switchSource(episode);
      _pendingDiscontinuity = true;
      _publishSnapshot();
    }

    // All candidates failed: clean up and never leave a black stage.
    await finishActiveSession(flushRemote: false);
    if (_disposed || opSeq != _logicalOperationSeq) {
      return const MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.cancelled,
      );
    }
    await _closeCurrentSession();
    final safeMsg = lastFailure?.safeMessage ??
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

    if (state.status == PlaybackStatus.error) {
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
    _pendingDiscontinuity = false;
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
    }

    if (_commitTail != null) {
      await _commitTail;
    }
    if (flushRemote &&
        !_disposed &&
        (tracker != null || _lastReportedRemoteSource != null) &&
        _workspaceLibrary.currentRepository != null) {
      try {
        await _workspaceLibrary
            .flushPendingReports()
            .timeout(flushTimeout, onTimeout: () => null);
      } catch (_) {
        // Offline / timed out reports remain durable in SQLite outbox.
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
      _activeTracker?.switchSource(episode);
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
    if (repo == null || _disposed) return;
    await repo.catalogTransaction((tx) async {
      await _writeProgressInTx(tx, snapshot);
    });
    _workspaceLibrary.progressCommitted(snapshot.episode);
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
    if (repo == null || _disposed) return;

    final shouldQueueRemote =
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

    _workspaceLibrary.progressCommitted(snapshot.episode);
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
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _logicalOperationSeq++;
    _activeSubtitleIdentity = null;
    _activeSessionNotifier.dispose();
  }
}
