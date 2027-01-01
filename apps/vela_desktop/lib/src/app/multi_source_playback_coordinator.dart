import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import 'danmaku_session/search_index.dart' show VelaToastKind;
import 'playback_orchestrator/active_playback.dart';
import 'playback_orchestrator/resume_admission.dart';
import 'playback_orchestrator/source_admission.dart';
import 'playback_orchestrator/source_open_and_queue.dart';
import 'playback_orchestrator/watch_commits.dart';
import 'stream_play/index.dart' show SubtitleIdentity;
import 'workspace_library_coordinator.dart';

export 'playback_orchestrator/source_admission.dart'
    show
        StreamIdentityResolver,
        StreamPartitionProgress,
        StreamPartitionWrite,
        StreamPartitionReader,
        StreamPartitionWriter,
        MultiSourcePlaybackOutcome,
        MultiSourcePlaybackResult,
        MultiSourceSessionSnapshot,
        PlaybackOpenWithContext,
        ExternalSubtitleMountCallback;

/// Coordinates G6 multi-source playback, local-first ordering, automatic
/// failover, certified external subtitle mounting, 1A watch-gate tracking,
/// monotonic SQLite `ProgressCommit`, and post-commit Sessions reporting.
class MultiSourcePlaybackCoordinator {
  MultiSourcePlaybackCoordinator({
    required this._workspaceLibrary,
    required this._playerBackend,
    required this._openWithContext,
    required this._closeCurrentSession,
    this._shuttingDown,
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
  final bool Function()? _shuttingDown;
  final void Function(String title, {String? subtitle, VelaToastKind kind}) _pushToast;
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

  late final _commits = WatchCommits(
    _workspaceLibrary,
    _nowUtc,
    readStreamPartition,
    writeStreamPartition,
    () => _disposed,
  );
  late final _active = ActivePlayback(
    _workspaceLibrary,
    _chapters,
    _elapsedMs,
    _nowUtc,
    _externalSubtitleMount ?? _mountSubtitle,
    _streamAdmission,
    _commits,
    _publishSnapshot,
    () => _resolvingOpen,
    _failover,
  );
  late final _opener = SourceOpenAndQueue(
    _workspaceLibrary,
    _localMediaProvider,
    _openWithContext,
    _nowUtc,
    _active,
    () => _disposed,
    (key, source) => _failedByEpisode[key]?.contains(source) == true,
  );
  late final _admission = _sourceAdmission(_preferences);

  SourceAdmission _sourceAdmission(PlaybackPreferences Function()? preferences) => SourceAdmission(
    _workspaceLibrary,
    _active,
    _opener,
    _streamAdmission,
    resolveStreamIdentity,
    preferences,
    _nowUtc,
    _pushToast,
    _publishSnapshot,
    () {
      // A fresh close cancels one pending open. Joining a close cancels none.
      // A queue listener can select again synchronously, before stop even starts.
      final lastOwned = _logicalOperationSeq + 1;
      final done = _closeCurrentSession();
      final seq = _logicalOperationSeq;
      return (done: done, current: () => seq <= lastOwned && _isCurrent(seq));
    },
    (key) => _failedByEpisode[key] ?? const <SourceItemKey>{},
    _failures,
  );

  bool _disposed = false;
  // Shutdown retires admissions, but progress and close still have to drain.
  bool get _canOpen => !_disposed && _shuttingDown?.call() != true;
  bool _isCurrent(int seq) => _canOpen && seq == _logicalOperationSeq;
  final ValueNotifier<MultiSourceSessionSnapshot?> _activeSessionNotifier = ValueNotifier<MultiSourceSessionSnapshot?>(
    null,
  );

  final Map<LogicalEpisodeKey, Set<SourceItemKey>> _failedByEpisode = <LogicalEpisodeKey, Set<SourceItemKey>>{};

  int _logicalOperationSeq = 0;
  bool _resolvingOpen = false;
  ValueListenable<MultiSourceSessionSnapshot?> get activeSessionNotifier => _activeSessionNotifier;

  LogicalEpisodeKey? get activeLogicalEpisode => _active.activeLogicalEpisode;
  SourceItemRef? get activeSource => _active.activeSource;
  StreamIdentity? get activeStreamIdentity => _active.activeStreamIdentity;
  StreamIdentity? get activePartitionIdentity => _active.activePartitionIdentity;
  StreamAdmissionDecision? get activeAdmission => _active.activeAdmission;
  bool get hasActiveSession => _active.hasActiveSession;
  int get activeWatchedMs => _active.activeWatchedMs;
  bool get isCurrentWatchEligible => _active.isCurrentWatchEligible;
  Future<void> drainPendingCommits() => _commits.pending ?? Future<void>.value();
  void captureClosingChapters() => _active.captureClosingChapters();
  void beginReplay() => _active.beginReplay();
  int get watchGeneration => _active.watchGeneration;
  void markSeekDiscontinuity() => _active.markSeekDiscontinuity();
  void invalidateExternalSubtitles() => _active.invalidateExternalSubtitles();
  bool get libraryOutput => _active.libraryOutput;
  VoidCallback? prepareUserSeek(int generation, [Duration? target]) => _active.prepareUserSeek(generation, target);
  void onVerifiedOutput(int generation, {int? samplePositionMs}) =>
      _active.onVerifiedOutput(generation, samplePositionMs: samplePositionMs);
  Future<void> onMediaOpened(int generation) => _active.onMediaOpened(generation);
  Future<void> onPlaybackState(int generation, PlaybackState state) => _active.onPlaybackState(generation, state);
  Future<void> finishActiveSession({
    bool flushRemote = false,
    Duration flushTimeout = const Duration(milliseconds: 800),
  }) => _active.finishActiveSession(flushRemote: flushRemote, flushTimeout: flushTimeout);

  // Pin the original set for this plan. A later clear must not let a
  // suspended attempt repopulate the new episode's failure set.
  CandidateFailures _failures(LogicalEpisodeKey episode) {
    final failed = _failedByEpisode.putIfAbsent(episode, () => <SourceItemKey>{});
    return (contains: failed.contains, record: failed.add, forget: failed.remove);
  }

  Future<void> _failover(LogicalEpisodeKey episode, SourceItemKey key, int position) {
    if (!_canOpen) return Future.value();
    _failures(episode).record(key);
    if (_active.sourceLocked) {
      _pushToast('所选版本播放失败，请重新选择来源', kind: VelaToastKind.warning);
      _publishSnapshot();
      return Future.value();
    }
    return openLogicalEpisode(
      episode,
      startPositionMs: position,
      retainTrackerOnSameEpisode: true,
      automatic: true,
    );
  }

  Future<bool> _mountSubtitle({
    required int generation,
    required SubtitleFetchDescriptor descriptor,
    required SubtitleIdentity? Function() current,
    required Uri uri,
    required Map<String, String> headers,
  }) {
    final backend = _playerBackend;
    if (backend is LibmpvPlanBPlayerBackend) {
      return backend.loadExternalSubtitle(
        generation: generation,
        descriptor: descriptor,
        current: current,
        uri: uri,
        headers: headers,
      );
    }
    return Future.value(false);
  }

  // Closing or opening a standalone file also supersedes work that has not
  // reached the backend generation fence yet (catalog, auth, subtitles).
  bool Function() cancelPendingOpen() {
    final seq = ++_logicalOperationSeq;
    _resolvingOpen = false;
    return () => _isCurrent(seq);
  }

  // Until a new generation takes over, EOF/error can still arrive from the
  // old item. Such events must not supersede an explicit selection.
  Future<MultiSourcePlaybackResult> _resolveOpen(
    Future<MultiSourcePlaybackResult> Function(int) resolve, {
    bool automatic = false,
  }) async {
    if (!_canOpen || (automatic && _resolvingOpen)) {
      return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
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

  /// Executes the M2 6-state tap-to-play action for [seriesCanonicalId].
  Future<MultiSourcePlaybackResult> openSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    bool showToast = true,
  }) => _resolveOpen((opSeq) async {
    final action = await _workspaceLibrary.resolveSeriesAction(seriesCanonicalId, isMovie: isMovie);
    if (!_isCurrent(opSeq)) {
      return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.cancelled);
    }
    final blocked = checkSeriesAction(action, showToast: showToast);
    if (blocked != null) return blocked;
    final ep = action.episode!;
    final key = LogicalEpisodeKey(ep.seriesCanonicalId, ep.episodeKey);
    return openLogicalEpisode(key, startPositionMs: action.startPositionMs, showToast: showToast, action: action);
  });

  MultiSourcePlaybackResult? checkSeriesAction(SeriesPlaybackAction action, {required bool showToast}) {
    if (!_canOpen) return cancelledOpen;
    if (action.hasUnwatchedGap) {
      final message = '缺少第 ${action.skippedGapFromEpisode} 集，请手动选集';
      if (showToast) _pushToast(message, kind: VelaToastKind.warning);
      return MultiSourcePlaybackResult(
        outcome: MultiSourcePlaybackOutcome.openDrawer, action: action, message: message,
      );
    }
    switch (action.kind) {
      case SeriesPlaybackActionKind.openDrawer:
        return MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.openDrawer, action: action);
      case SeriesPlaybackActionKind.unavailable:
        final message = unavailableMessage(action.reason);
        if (showToast) _pushToast(message, kind: VelaToastKind.warning);
        return MultiSourcePlaybackResult(
          outcome: MultiSourcePlaybackOutcome.unavailable, action: action, message: message,
        );
      case SeriesPlaybackActionKind.play:
        return null;
    }
  }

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
      throw ArgumentError.value(source.kind, 'source', 'Community stream candidate must use communityExtension');
    }
    if (identity.episode != episode || identity.sourceKey != source.key) {
      throw ArgumentError('Stream identity does not match community candidate');
    }
    if (request.uri.trim().isEmpty) {
      throw ArgumentError.value(request.uri, 'request', 'Empty playback URI');
    }
    if (!_canOpen) return Future.value(cancelledOpen);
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
    return _resolveOpen(
      (seq) => _admission.admit(
        episode,
        current: () => _isCurrent(seq),
        onAssigned: _generationAssigned,
        startPositionMs: startPositionMs,
        showToast: false,
        retainTrackerOnSameEpisode: true,
        explicitNearbyAttempt: explicitNearbyAttempt,
        online: (
          plan: plan,
          identity: identity,
          request: request,
          queue: List<PlaybackQueueEntry>.unmodifiable(queue),
          title: title,
        ),
      ),
      automatic: automatic,
    );
  }

  void _generationAssigned() => _resolvingOpen = false;

  // The proof read, candidate plan and actual media open share one ticket.
  Future<MultiSourcePlaybackResult> openLocalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool lockSource = false,
    PlaybackQueue? localCatalogue,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool automatic = false,
  }) => _resolveOpen((seq) async {
    bool current() => _isCurrent(seq);
    final resume = await resolveLocalResume(
      _workspaceLibrary, episode, _nowUtc,
      startPositionMs: startPositionMs,
      preferredSource: preferredSource,
      bookmark: legacyBookmark,
      sourceKey: legacySourceKey,
    );
    if (!current()) return cancelledOpen;
    // An explicit resume belongs to this request only, even across failover.
    final admission = resume.explicit
        ? _sourceAdmission(() => (_preferences?.call() ?? PlaybackPreferences.defaults)
            .copyWith(autoResumeLastPosition: true))
        : _admission;
    return admission.admit(
      episode,
      current: current,
      onAssigned: _generationAssigned,
      startPositionMs: resume.start,
      preferredSource: preferredSource,
      lockSource: lockSource,
      localCatalogue: localCatalogue,
      manualRetry: !automatic,
      showToast: showToast,
      legacyBookmark: resume.bookmark,
      legacySourceKey: resume.key,
    );
  }, automatic: automatic);

  /// Opens [episode] using ordered candidates from [SourceSelectionPolicy],
  /// automatically failing over on candidate failure while preserving
  /// `watchedMs` across same-episode source switches.
  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool lockSource = false,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
    bool showToast = true,
    bool retainTrackerOnSameEpisode = false,
    SeriesPlaybackAction? action,
    bool automatic = false,
    bool explicitNearbyAttempt = false,
    PlaybackQueue? localCatalogue,
  }) => _resolveOpen(
    (seq) => _admission.admit(
      episode,
      current: () => _isCurrent(seq),
      onAssigned: _generationAssigned,
      startPositionMs: startPositionMs,
      preferredSource: preferredSource,
      lockSource: lockSource,
      localCatalogue: localCatalogue,
      // Tracker-preserving failover and local-only projections are not drawer taps.
      manualRetry: !automatic && !retainTrackerOnSameEpisode && localCatalogue == null,
      legacyBookmark: legacyBookmark,
      legacySourceKey: legacySourceKey,
      showToast: showToast,
      retainTrackerOnSameEpisode: retainTrackerOnSameEpisode,
      action: action,
      explicitNearbyAttempt: explicitNearbyAttempt,
    ),
    automatic: automatic,
  );

  /// Switches the currently playing logical episode to [nextSource] while
  /// retaining accumulated `watchedMs` (`EffectiveWatchTracker.switchSource`)
  /// and resuming from the current playback position.
  Future<MultiSourcePlaybackResult> switchActiveSource(SourceItemRef nextSource, {bool showToast = true}) async {
    if (!_canOpen) return cancelledOpen;
    final episode = activeLogicalEpisode;
    if (episode == null) {
      return const MultiSourcePlaybackResult(outcome: MultiSourcePlaybackOutcome.unavailable, message: '当前未在播放剧集');
    }
    _failures(episode).forget(nextSource.key);
    return openLogicalEpisode(
      episode,
      startPositionMs: _active.positionMs,
      preferredSource: nextSource,
      lockSource: true,
      showToast: showToast,
      retainTrackerOnSameEpisode: true,
      explicitNearbyAttempt: true,
    );
  }

  void _publishSnapshot() {
    if (_disposed) return;
    final episode = activeLogicalEpisode;
    final source = activeSource;
    if (episode == null || source == null) {
      _activeSessionNotifier.value = null;
      return;
    }
    _activeSessionNotifier.value = MultiSourceSessionSnapshot(
      logicalEpisode: episode,
      activeSource: source,
      candidates: List<SourceItemRef>.unmodifiable(_active.candidates),
      failedSources: Set<SourceItemKey>.unmodifiable(_failedByEpisode[episode] ?? const <SourceItemKey>{}),
      watchedMs: activeWatchedMs,
      eligible: isCurrentWatchEligible,
      admission: activeAdmission,
      streamIdentity: activeStreamIdentity,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _active.dispose();
    _logicalOperationSeq++;
    _activeSessionNotifier.dispose();
  }
}
