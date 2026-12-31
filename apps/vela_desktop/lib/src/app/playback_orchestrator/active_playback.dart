import 'dart:async';
import 'dart:math' as math;

import 'package:vela_core/vela_core.dart';

import '../stream_play/index.dart';
import '../workspace_library_coordinator.dart';
import 'source_admission.dart';
import 'watch_commits.dart';

/// Owns the current tracker, subtitle epoch and transport samples. It never
/// chooses the next candidate or starts a second commit queue.
final class ActivePlayback {
  ActivePlayback(
    this._workspaceLibrary,
    this._chapters,
    this._elapsedMs,
    this._nowUtc,
    this._externalSubtitleMount,
    this._streamAdmission,
    this.commits,
    this._publishSnapshot,
    this._resolving,
    this._failover,
  );

  final WorkspaceLibraryCoordinator _workspaceLibrary;
  final List<MediaChapter> Function()? _chapters;
  final int Function() _elapsedMs;
  final DateTime Function() _nowUtc;
  final ExternalSubtitleMountCallback _externalSubtitleMount;
  final StreamAdmissionPolicy _streamAdmission;
  final WatchCommits commits;
  final void Function() _publishSnapshot;
  final bool Function() _resolving;
  final Future<void> Function(LogicalEpisodeKey, SourceItemKey, int) _failover;
  int? _restoreBookmarkMs;
  int _restoreTargetMs = 0;
  List<MediaChapter>? _closingChapters;

  void captureClosingChapters() {
    if (_activeOpened) _closingChapters ??= _chapters?.call();
  }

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
  bool _awaitingOutput = false;
  bool _outgoingEligible = false;
  int? get protectedBookmarkMs =>
      _activeSource?.kind == MediaSourceKind.communityExtension ? _restoreBookmarkMs : null;

  void Function()? prepareUserSeek(int generation) {
    bool current() => !_disposed && !_awaitingOutput && generation == _activePlaybackGeneration;
    if (!current() || protectedBookmarkMs == null) return null;
    return () {
      if (current()) _restoreBookmarkMs = null;
    };
  }
  bool _activeCompletedEof = false;
  bool _failoverInProgress = false;
  bool _pendingDiscontinuity = false;
  StreamIdentity? _activeStreamIdentity;
  StreamIdentity? _activePartitionIdentity;
  StreamAdmissionDecision? _activeAdmission;

  EffectiveWatchTracker? _activeTracker;
  int _watchGeneration = 0;
  int get watchGeneration => _watchGeneration;
  int _subtitleVersionEpoch = 0;
  SubtitleIdentity? _activeSubtitleIdentity;
  bool _disposed = false;
  final _flushDeadlines = <Timer, Completer<void>>{};

  LogicalEpisodeKey? get activeLogicalEpisode => _activeLogicalEpisode;
  SourceItemRef? get activeSource => _activeSource;
  StreamIdentity? get activeStreamIdentity => _activeStreamIdentity;
  StreamIdentity? get activePartitionIdentity => _activePartitionIdentity;
  StreamAdmissionDecision? get activeAdmission => _activeAdmission;
  bool get hasActiveSession => _activeTracker != null || _activeLogicalEpisode != null;
  int get activeWatchedMs => _activeTracker?.watchedMs ?? 0;
  // MediaOpen flushes the outgoing history before assigning the next generation.
  bool get isCurrentWatchEligible =>
      _activePlaybackGeneration == null
          ? _outgoingEligible
          : !_awaitingOutput && protectedBookmarkMs == null && _activeTracker?.eligible() == true;
  int get positionMs => _lastKnownPositionMs;
  int get durationMs => _lastKnownDurationMs;
  bool get completedEof => _activeCompletedEof;
  LogicalEpisodeKey? get trackedEpisode => _awaitingOutput ? null : _activeTracker?.episode;
  StreamIdentity? get referenceIdentity => _activeTracker?.streamIdentity ?? _activeStreamIdentity;
  List<SourceItemRef> get candidates => _activeCandidates;

  void resetProgress() {
    commits.resetSession();
    _pendingDiscontinuity = false;
  }

  Future<void> retain(AdmittedSource target) {
    final tracker = _activeTracker!;
    final identity = target.policyIdentity;
    if (identity == null) {
      tracker.switchSource(target.plan.logicalKey);
    } else if (tracker.streamIdentity != identity) {
      tracker.switchStream(
        identity,
        hasOwnBreakpoint: target.hasOwnBreakpoint,
        explicitNearbyAttempt: target.nearbyAttempt,
      );
    }
    return _flushPreviousSourceStopBeforeSwitch(nextSource: target.candidate);
  }

  void beginOpen(AdmittedSource target, String uri) {
    final AdmittedSource(
      :plan,
      :candidate,
      :resumeMs,
      :bookmarkMs,
      :autoResume,
      :policyIdentity,
      :partitionIdentity,
      :decision,
    ) = target;
    // A same-version replacement keeps the watch clock. Freeze the previous
    // position before the new provisional source can fail or be cancelled.
    final previous = _activeSource;
    final tracker = _activeTracker;
    if (previous != null && previous.kind == MediaSourceKind.communityExtension &&
        tracker != null && !_awaitingOutput && !_activeCompletedEof && _restoreBookmarkMs == null) {
      unawaited(commits.exactOnly((
        episode: tracker.episode,
        source: previous,
        episodeRecord: _activeEpisodeRecord,
        positionMs: _lastKnownPositionMs,
        durationMs: _lastKnownDurationMs,
        watchedMs: tracker.watchedMs,
        paused: false,
        eof: false,
        streamIdentity: _activePartitionIdentity,
      )));
    }
    _closingChapters = null;
    _outgoingEligible = isCurrentWatchEligible;
    _activePlaybackGeneration = null;
    _awaitingOutput = candidate.kind == MediaSourceKind.communityExtension;
    _activeLogicalEpisode = plan.logicalKey;
    _activeSource = candidate;
    _activeFacts = plan.facts[candidate.key];
    _activeEpisodeRecord = plan.episode;
    _activeCandidates = plan.candidates;
    _activeExpectedUri = uri;
    _lastKnownPositionMs = resumeMs;
    _restoreTargetMs = resumeMs;
    _restoreBookmarkMs = autoResume && bookmarkMs > 0 ? bookmarkMs : target.carriedBookmarkMs;
    _lastKnownDurationMs = plan.episode?.durationMs ?? 0;
    _activeOpened = false;
    _activeCompletedEof = false;
    _pendingDiscontinuity = true;
    _activeStreamIdentity = policyIdentity;
    _activePartitionIdentity = partitionIdentity;
    _activeAdmission = decision;
  }

  void assignGeneration(AdmittedSource target, int gen) {
    final AdmittedSource(:plan, :candidate, :policyIdentity, :hasOwnBreakpoint, :nearbyAttempt) = target;
    final episode = plan.logicalKey;
    final previous = _activeTracker;
    if (policyIdentity == null) {
      _activeTracker ??= EffectiveWatchTracker(episode);
    } else {
      final existingTracker = _activeTracker;
      if (existingTracker == null || existingTracker.episode != episode) {
        _activeTracker = EffectiveWatchTracker(episode, stream: policyIdentity, streamAdmission: _streamAdmission);
      } else if (existingTracker.streamIdentity != policyIdentity) {
        existingTracker.switchStream(
          policyIdentity,
          hasOwnBreakpoint: hasOwnBreakpoint,
          explicitNearbyAttempt: nearbyAttempt,
        );
      }
    }
    if (!identical(previous, _activeTracker)) _watchGeneration++;
    _activePlaybackGeneration = gen;
    _setActiveSubtitleIdentity(generation: gen, sourceKey: candidate.key, facts: plan.facts[candidate.key]);
  }

  // EOF closes the tracker even below the watch threshold. Replay keeps the
  // admitted source, exact partition, subtitles and backend generation.
  void beginReplay() {
    final previous = _activeTracker;
    if (_disposed || previous == null || !_activeOpened) return;
    _activeTracker = EffectiveWatchTracker(
      previous.episode,
      stream: previous.streamIdentity,
      streamAdmission: _streamAdmission,
    );
    _watchGeneration++;
    _activeCompletedEof = false;
    _lastKnownPositionMs = 0;
    _restoreBookmarkMs = null;
    _restoreTargetMs = 0;
    _closingChapters = null;
    _pendingDiscontinuity = true;
    _publishSnapshot();
  }

  // StreamHandoff validates the attempt before the same sample reaches
  // onPlaybackState. A backend open alone cannot admit history or progress.
  void onVerifiedOutput(int generation) {
    if (_disposed || !_awaitingOutput || generation != _activePlaybackGeneration) return;
    _awaitingOutput = false;
    unawaited(commits.recordStreamOpen(
      _activeLogicalEpisode!,
      _activeSource!.key,
      _restoreBookmarkMs ?? _lastKnownPositionMs,
      _lastKnownDurationMs,
    ));
  }

  void opened() {
    if (_awaitingOutput) return;
    _activeOpened = true;
    _publishSnapshot();
  }

  void failedOpen(LogicalEpisodeKey episode, {required bool legacyIdentityMode, required bool retained}) {
    _activeSubtitleIdentity = null;
    _activeOpened = false;
    if (legacyIdentityMode) {
      _activeTracker?.switchSource(episode);
    } else {
      if (!retained) {
        _activeTracker = null;
      }
    }
    _pendingDiscontinuity = true;
    _publishSnapshot();
  }

  void markSeekDiscontinuity({bool retained = false}) {
    if (retained || _activeTracker != null) {
      _pendingDiscontinuity = true;
    }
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
    if (_disposed || _awaitingOutput || tracker == null || source == null || generation != _activePlaybackGeneration) {
      return;
    }
    if (state.currentUri != null && _activeExpectedUri != null && state.currentUri != _activeExpectedUri) {
      return;
    }

    final erroneousCompletion =
        state.status == PlaybackStatus.completed && (state.errorMessage?.trim().isNotEmpty ?? false);
    if (state.status == PlaybackStatus.error || erroneousCompletion) {
      if (_activeOpened && !_failoverInProgress && !_resolving()) {
        unawaited(_handleMidPlaybackFailover(generation, source));
      }
      return;
    }

    if (state.position > Duration.zero ||
        state.status == PlaybackStatus.playing ||
        state.status == PlaybackStatus.paused) {
      _lastKnownPositionMs = math.max(0, state.position.inMilliseconds);
      if (source.kind == MediaSourceKind.communityExtension
          ? _lastKnownPositionMs > (_restoreBookmarkMs ?? 0)
          : _lastKnownPositionMs > _restoreTargetMs || (_activeOpened && _pendingDiscontinuity)) {
        _restoreBookmarkMs = null;
      }
    }
    if (state.duration.inMilliseconds > 0) {
      _lastKnownDurationMs = state.duration.inMilliseconds;
    }

    final discontinuity = _pendingDiscontinuity;
    _pendingDiscontinuity = false;

    final events = tracker.sample(elapsedMs: _elapsedMs(), state: state, discontinuity: discontinuity);
    // Watch time continues through an automatic rewind, but its provisional
    // position cannot replace the original bookmark, even after qualification.
    if (events.isEmpty || protectedBookmarkMs != null) {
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
    final pending = Future.wait([for (final event in events) commits.report(snapshot, event)]);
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
    final tracker = _awaitingOutput || protectedBookmarkMs != null ? null : _activeTracker;
    _outgoingEligible = false;
    _awaitingOutput = false;
    final source = _activeSource;
    final record = _activeEpisodeRecord;
    final positionMs = _lastKnownPositionMs;
    final durationMs = _lastKnownDurationMs;
    final wasOpened = _activeOpened;
    final reachedEof = _activeCompletedEof;
    final restoreBookmark = _restoreBookmarkMs;
    final partitionIdentity = _activePartitionIdentity;
    final terminalEd =
        tracker != null &&
        tracker.eligible() &&
        !reachedEof &&
        EffectiveWatchPolicy.recommendNext(
          chapters: _closingChapters ?? _chapters?.call() ?? const [],
          positionMs: positionMs,
          durationMs: durationMs,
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
    _activeStreamIdentity = null;
    _activePartitionIdentity = null;
    _activeAdmission = null;
    _publishSnapshot();

    if (tracker != null && source != null) {
      final stopEvents = tracker.close();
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
      if (stopEvents.isNotEmpty) {
        for (final event in stopEvents) {
          await commits.report(snapshot, event, dispatchRemote: flushRemote, recommendNext: terminalEd);
        }
      } else if (!reachedEof && tracker.eligible(force: true)) {
        await commits.progressOnly(snapshot, recommendNext: terminalEd);
      } else if (!reachedEof && (restoreBookmark == null || source.kind != MediaSourceKind.communityExtension)) {
        if (partitionIdentity != null && (wasOpened || positionMs > 0 || tracker.watchedMs > 0)) {
          await commits.exactOnly(snapshot);
        }
        if (wasOpened && positionMs > 0 && restoreBookmark == null) {
          try {
            await _workspaceLibrary.recordOpened(
              tracker.episode,
              _nowUtc(),
              positionMs: positionMs,
              durationMs: durationMs,
              revision: record?.revision,
            );
          } catch (_) {
            // A local bookmark must never prevent closing or switching media.
          }
        }
      }
      if (terminalEd && commits.lastCommittedRevision > 0) {
        try {
          await _workspaceLibrary.recordOpened(
            tracker.episode,
            _nowUtc(),
            positionMs: positionMs,
            durationMs: durationMs,
            revision: commits.lastCommittedRevision,
            terminalEd: true,
            source: source.key,
          );
        } catch (_) {
          // Keep committed progress even if this optional projection fails.
        }
      }
    }

    final pending = commits.pending;
    if (pending != null) await pending;
    if (flushRemote &&
        !_disposed &&
        (tracker != null || commits.lastReportedRemoteSource != null) &&
        _workspaceLibrary.currentRepository != null) {
      final deadline = Completer<void>();
      final timer = Timer(flushTimeout, deadline.complete);
      _flushDeadlines[timer] = deadline;
      try {
        await Future.any<void>([_workspaceLibrary.flushPendingReports().then<void>((_) {}), deadline.future]);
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

  Future<void> _flushPreviousSourceStopBeforeSwitch({required SourceItemRef nextSource}) async {
    final prevRemote = commits.lastReportedRemoteSource;
    final tracker = _activeTracker;
    if (prevRemote == null || prevRemote.key == nextSource.key || tracker == null || !tracker.eligible(force: true)) {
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
    await commits.report(snapshot, PlaybackReportEvent.stopped);
  }

  Future<void> _handleMidPlaybackFailover(int generation, SourceItemRef failedSource) async {
    if (_disposed || _failoverInProgress || generation != _activePlaybackGeneration) {
      return;
    }
    final episode = _activeLogicalEpisode;
    if (episode == null) return;
    _failoverInProgress = true;
    try {
      if (_activeStreamIdentity == null) {
        _activeTracker?.switchSource(episode);
      }
      _pendingDiscontinuity = true;
      await _failover(episode, failedSource.key, _lastKnownPositionMs);
    } finally {
      _failoverInProgress = false;
    }
  }

  void _setActiveSubtitleIdentity({required int generation, required SourceItemKey sourceKey, SourceItemFacts? facts}) {
    final baseVersion =
        facts?.etag ?? facts?.modifiedAt?.millisecondsSinceEpoch.toString() ?? 'v${++_subtitleVersionEpoch}';
    _activeSubtitleIdentity = (generation: generation, sourceKey: sourceKey, version: baseVersion);
  }

  SubtitleIdentity? _currentSubtitleIdentity(int generation) {
    if (_disposed || generation != _activePlaybackGeneration) return null;
    return _activeSubtitleIdentity;
  }

  Future<void> _loadRemoteExternalSubtitles(int generation, SourceItemRef source, SourceItemFacts? facts) async {
    try {
      final adapter = await _workspaceLibrary.adapterForEndpointId(source.endpointId);
      if (_disposed ||
          generation != _activePlaybackGeneration ||
          _activeSource?.key != source.key ||
          adapter is! ExternalSubtitleProvider) {
        return;
      }

      List<RemoteSubtitleTrack> tracks;
      try {
        tracks = await (adapter as ExternalSubtitleProvider).listExternalSubtitles(source.key);
      } catch (_) {
        tracks = facts?.subtitles ?? const <RemoteSubtitleTrack>[];
      }
      if (tracks.isEmpty || _disposed || generation != _activePlaybackGeneration || _activeSource?.key != source.key) {
        return;
      }

      for (final track in tracks) {
        if (_disposed || generation != _activePlaybackGeneration || _activeSource?.key != source.key) {
          return;
        }
        try {
          final rawDesc = await (adapter as ExternalSubtitleProvider).describeSubtitle(source.key, track);
          if (_disposed || generation != _activePlaybackGeneration || _activeSource?.key != source.key) {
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
          if (currentIdentity != null && currentIdentity.version != effectiveVersion) {
            _activeSubtitleIdentity = (generation: generation, sourceKey: source.key, version: effectiveVersion);
          }

          Future<bool> mountRequest(Uri uri, Map<String, String> headers) async {
            if (_disposed || generation != _activePlaybackGeneration || _activeSource?.key != source.key) {
              return false;
            }
            return _externalSubtitleMount(
              generation: generation,
              descriptor: descriptor,
              current: () => _currentSubtitleIdentity(generation),
              uri: uri,
              headers: headers,
            );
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

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _flushDeadlines.entries) {
      entry.key.cancel();
      if (!entry.value.isCompleted) entry.value.complete();
    }
    _flushDeadlines.clear();
    _activeSubtitleIdentity = null;
  }
}
