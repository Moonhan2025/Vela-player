import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../../media/bangumi/index.dart' show LocalFileMediaSourceProvider, LocalWatchHistoryStore, RecentWatchEntry;
import '../stream_discovery/session_models.dart' show StreamRecentTitles;
import 'local_queue_snapshot.dart';
import 'local_revision_waiter.dart';

typedef WatchProgressSession = ({
  int generation, MediaItem? item, MediaEpisodeIdentity? identity,
  PlaybackState playback, bool visible, bool open,
});

enum _FileOutput { waiting, firstFrame, confirmed, rejected }

/// Tracks cross-locator resume and progress writes for one playback queue.
final class LocalWatchProgressTracker {
  LocalWatchProgressTracker({
    required this._readHistoryStore,
    required this._readRevisions,
    required this._readSession,
    required this._readItemGeneration,
    required this._pendingManualSwitch,
    required this._isDisposed,
    required this._isCurrentMediaSession,
    required this._releasePendingInheritance,
    required this._autoResume,
    required this._seekToInheritedPosition,
    required this._restoreInheritedSlot,
    required this._readPersistableSlot,
    required this._shouldPersistWatchProgress,
    required this._readQueue,
    required this._isLibraryQueue,
    required this._publishQueue,
  });

  final LocalWatchHistoryStore Function() _readHistoryStore;
  final LocalRevisionWaiter Function() _readRevisions;
  final WatchProgressSession Function() _readSession;
  final int? Function()? _readItemGeneration;
  final Future<void>? Function()? _pendingManualSwitch;
  final bool Function() _isDisposed;
  final bool Function(int) _isCurrentMediaSession;
  final void Function() _releasePendingInheritance;
  final bool Function() _autoResume;
  final Future<void> Function(Duration) _seekToInheritedPosition;
  final Future<void> Function(RecentWatchEntry, int) _restoreInheritedSlot;
  final int Function() _readPersistableSlot;
  final bool Function()? _shouldPersistWatchProgress;
  final PlaybackQueue Function() _readQueue;
  final bool Function() _isLibraryQueue;
  final void Function(PlaybackQueue) _publishQueue;

  LocalWatchHistoryStore get _historyStore => _readHistoryStore();
  LocalRevisionWaiter get _revisions => _readRevisions();
  int get _mediaSessionGeneration => _readSession().generation;
  MediaItem? get _currentItem => _readSession().item;
  MediaEpisodeIdentity? get _currentIdentity => _readSession().identity;
  PlaybackState get _playbackState => _readSession().playback;
  bool get _currentItemIsOpen => _readSession().open;

  (int, DateTime)? _unresolvedWrite;
  (int, RecentWatchEntry)? _failedPrewrite;
  Zone? _openZone;
  (int owner, Completer<bool> done, bool retiring, DateTime? openedAt,
      (MediaItem, MediaEpisodeIdentity?, String?, Duration, Duration, int)? eof)? _pendingProgressSave;
  (int, MediaItem)? _confirmedUserSeek;
  void confirmUserSeek(int generation) {
    final item = _currentItem;
    if (item != null && _isCurrentMediaSession(generation) && _currentItemIsOpen &&
        item.metadata[LocalFileMediaSourceProvider.revisionUnavailableKey] == '1') {
      _confirmedUserSeek = (generation, item);
      _releasePendingInheritance();
    }
  }

  void _clearProgressWrites() {
    final done = _pendingProgressSave?.$2;
    if (done != null && !done.isCompleted) done.complete(false);
    _unresolvedWrite = _failedPrewrite = _pendingProgressSave = null;
  }

  void bindOpenZone() => _openZone = Zone.current;
  void clearOpenState() {
    _openZone = null;
    _confirmedUserSeek = null;
  }

  void onItemRetired() {
    clearOpenState();
    _fileOutput = null;
    _clearProgressWrites();
    _revisions.retireItem();
  }

  bool _manualSeekSinceOpen = false, _openedWithoutDirectHistory = false;
  bool _exactInheritanceHit = false, _bangumiInheritanceTried = false;
  Duration? _pendingInheritedPosition, _pendingInheritedDuration;

  void resetInheritance({required bool hadDirectHistory}) {
    if (_readItemGeneration?.call() == null) _clearProgressWrites();
    _manualSeekSinceOpen = false;
    _openedWithoutDirectHistory = !hadDirectHistory;
    _exactInheritanceHit = _bangumiInheritanceTried = false;
  }

  void clearPendingInheritance({required bool releaseTarget}) {
    if (releaseTarget) _protectedTarget = null;
    _pendingInheritedPosition = _pendingInheritedDuration = null;
  }

  Duration? _protectedTarget;
  _FileOutput? _fileOutput;
  Duration _fileAnchor = Duration.zero;
  void protectResume(Duration? target, {Duration? directStart}) {
    _protectedTarget = target;
    _fileOutput = directStart == null ? null : _FileOutput.waiting;
    _fileAnchor = directStart ?? Duration.zero;
  }

  // The backend URI and generation have already been checked. Keep the
  // first frame provisional until forward output or a normal final save.
  bool admitDirectSample(PlaybackState state, {required bool video, required bool interrupted}) {
    final phase = _fileOutput;
    if (phase == null) return true;
    if (phase == _FileOutput.rejected) return false;
    if (state.status == PlaybackStatus.error) {
      _fileOutput = _FileOutput.rejected;
      return true;
    }
    final advanced = video && state.position > _fileAnchor;
    if (state.status == PlaybackStatus.completed) {
      final known = state.duration > Duration.zero || _playbackState.duration > Duration.zero;
      if (interrupted || !known || state.position <= Duration.zero || phase == _FileOutput.waiting) {
        _fileOutput = _FileOutput.rejected;
        return false;
      }
      _fileOutput = _FileOutput.confirmed;
    } else if (state.isPlaying && advanced) {
      _fileOutput = phase == _FileOutput.waiting ? _FileOutput.firstFrame : _FileOutput.confirmed;
      _fileAnchor = state.position;
    }
    return true;
  }

  void markManualSeek() {
    _manualSeekSinceOpen = true;
    clearPendingInheritance(releaseTarget: false);
  }

  // A command can fail after publishing its target. Keep the original
  // bookmark until SeekEchoWindow confirms both the command and the echo.
  void Function()? prepareLocalSeek(int generation) {
    final target = _protectedTarget;
    if (target == null || target <= Duration.zero) return null;
    return () {
      if (!_isCurrentMediaSession(generation) || !_currentItemIsOpen) return;
      _fileAnchor = Duration.zero;
      _releasePendingInheritance();
    };
  }

  RecentWatchEntry? claimInheritance(MediaItem item, MediaEpisodeIdentity identity, int generation,
      {required bool lateConfirmation}) {
    if (!_isCurrentMediaSession(generation) || !_currentItemIsOpen || !_openedWithoutDirectHistory) return null;
    if (_manualSeekSinceOpen || _exactInheritanceHit || lateConfirmation && _bangumiInheritanceTried) return null;
    if (lateConfirmation) _bangumiInheritanceTried = true;
    final match = _historyStore.findExactIdentityInheritance(
      identity, excludeLocator: item.locator, queryLocator: item.locator,
      queryFileRevision: _revisions.revisionFor(generation, item),
      queryStrongVersionKey: item.metadata['strongVersionKey'],
    );
    if (match == null) return null;
    _exactInheritanceHit = true;
    return match.entry;
  }

  bool _canRestore(int generation) => _isCurrentMediaSession(generation) &&
      !_manualSeekSinceOpen && _playbackState.status != PlaybackStatus.completed &&
      _playbackState.status != PlaybackStatus.error;

  // Metadata patches preserve the exact timestamp object. Other progress writes do not.
  bool _ownsWrite(RecentWatchEntry? row, [int? owner]) {
    final active = owner ?? _readItemGeneration?.call() ?? _mediaSessionGeneration;
    return row != null && (_unresolvedWrite?.$1 == active && identical(row.lastOpenedAt, _unresolvedWrite!.$2) ||
        _failedPrewrite?.$1 == active && identical(row, _failedPrewrite!.$2) ||
        _pendingProgressSave?.$1 == active && identical(row.lastOpenedAt, _pendingProgressSave!.$4));
  }

  bool _unboundLocator(MediaItem item, RecentWatchEntry row, String? revision) =>
      item.kind == MediaSourceKind.localFile && row.episodeKey == item.locator && row.locator == item.locator &&
      row.seriesKey == null && row.episodeNumber == null && row.bangumiSubjectId == null &&
      row.normalizedStrongVersionKey == null && _historyStore.getManualTitle(row.episodeKey) == null &&
      _historyStore.findManualBangumiBindingForEntry(row) == null &&
      revision != null && revision.isNotEmpty && revision == row.localFileRevision;

  Future<void> discardConflictingDirectResume(int generation) async {
    if (!_canRestore(generation) || !_currentItemIsOpen || _playbackState.position <= Duration.zero) return;
    final item = _currentItem;
    if (_openedWithoutDirectHistory && item != null) {
      final row = _historyStore.findByLocator(item.locator);
      final ownSample = row != null && _ownsWrite(row) && row.partialHash16Mb == null &&
          _unboundLocator(item, row, _revisions.revisionFor(generation, item));
      if (ownSample) return;
    }
    _releasePendingInheritance();
    _exactInheritanceHit = true;
    try {
      await _seekToInheritedPosition(Duration.zero);
    } catch (_) {
      // A rejected correction must keep the original saved entry untouched.
    }
  }

  Future<void> applyInheritance(RecentWatchEntry entry, int generation) async {
    if (!_canRestore(generation) || !_autoResume() || _playbackState.position > Duration.zero) return;
    final resumeAt = entry.lastPosition;
    final live = _playbackState.duration;
    final duration = live > Duration.zero ? live : entry.duration;
    final nearEnd = duration > const Duration(seconds: 30)
        ? resumeAt >= duration - const Duration(seconds: 15)
        : duration.inMilliseconds > 0 && resumeAt.inMilliseconds >= duration.inMilliseconds * .98;
    if (!nearEnd && resumeAt > Duration.zero && _currentItemIsOpen) {
      _pendingInheritedPosition = resumeAt;
      _pendingInheritedDuration = duration;
      try {
        await _seekToInheritedPosition(resumeAt);
      } catch (_) {
        // A rejected seek must not fail the open; the entry is still saved.
      }
      if (!_isCurrentMediaSession(generation)) return;
    }

    await _restoreInheritedSlot(entry, generation);
  }

  void maybePersistProgress(Future<void> Function({required bool force}) persistCurrentWatchProgress) {
    if (_isDisposed() || !_readSession().visible || _currentItem == null) return;
    final completed = _playbackState.status == PlaybackStatus.completed;
    unawaited((_openZone ?? Zone.current).run(() => persistCurrentWatchProgress(force: completed)));
  }

  Future<void> persistCurrentWatchProgress({required bool force}) async {
    if (_isDisposed()) return;
    final item = _currentItem;
    // Keep revision probing on its existing schedule. Admission is checked
    // again before submission, including after an asynchronous recovery.
    if (item == null || !_canPersist(probe: force)) return;
    final generation = _mediaSessionGeneration, owner = _readItemGeneration?.call() ?? generation;
    await _revisions.withRevision(item, owner, retired: owner != generation, force: force,
        submit: (revision) => _saveProgress(item, generation, owner, revision, force));
  }

  bool _canPersist({bool probe = false}) {
    if (!_currentItemIsOpen || _shouldPersistWatchProgress?.call() == false) return false;
    final phase = _fileOutput;
    if (phase == _FileOutput.rejected) return false;
    if (!probe && phase != null && phase != _FileOutput.confirmed) {
      if (phase != _FileOutput.firstFrame || _readItemGeneration?.call() == _mediaSessionGeneration) return false;
    }
    final target = _protectedTarget;
    return target == null || _playbackState.position > target ||
        phase == null && _playbackState.status == PlaybackStatus.completed;
  }

  Future<void> _saveProgress(MediaItem item, int generation, int owner, String? itemRevision, bool force) async {
    bool current() => _isCurrentMediaSession(generation) && identical(_currentItem, item) && _canPersist();
    if (!current()) return;
    while (_pendingProgressSave?.$1 == owner) {
      final pending = _pendingProgressSave!, state = _playbackState;
      // A quality switch must not wait on a retiring item's already submitted final save.
      if (owner != generation && pending.$3 && _pendingManualSwitch?.call() != null) return;
      final duplicateEof = force && owner != generation && pending.$5 != null && state.status == PlaybackStatus.completed &&
          pending.$5 == (item, _currentIdentity, itemRevision, state.position, state.duration, _readPersistableSlot());
      if (duplicateEof) return;
      if (!(await pending.$2.future) || !current()) return;
    }
    if (_pendingProgressSave != null) _clearProgressWrites();
    final unavailable = item.metadata[LocalFileMediaSourceProvider.revisionUnavailableKey] == '1';
    if (unavailable && itemRevision == null) return;
    final confirmed = _confirmedUserSeek;
    final restricted = unavailable && (confirmed == null || confirmed.$1 != owner || !identical(confirmed.$2, item));
    final previous = _revisions.previousForProgress(item.locator, itemRevision);
    final identity = _currentIdentity, own = _ownsWrite(previous, owner);
    var episodeKey = identity?.episodeKey;
    if (previous != null && previous.conflictsWithEpisodeMetadata(identity)) {
      final hash = identity?.partialFileHash16Mb;
      if (hash == null || !_unboundLocator(item, previous, itemRevision)) return;
      final priorHash = previous.partialHash16Mb;
      if (priorHash == null ? !own && previous.lastPosition != Duration.zero : priorHash != hash) return;
      // Preserve the locator until the store receives the hash.
      if (priorHash == null) episodeKey = previous.episodeKey;
    }
    final itemStrong = item.metadata['strongVersionKey']?.trim();
    final partitionPrevious = _historyStore.findByLocator(item.locator,
        fileRevision: itemRevision, partialHash16Mb: identity?.partialFileHash16Mb);
    final position = restricted ? _playbackState.position : _pendingInheritedPosition ?? _playbackState.position;
    if (restricted && partitionPrevious != null && position <= partitionPrevious.lastPosition) return;
    final live = _playbackState.duration, duration = live > Duration.zero ? live : (_pendingInheritedDuration ?? Duration.zero);
    if (!restricted) _releasePendingInheritance();
    final titles = queueWatchTitles(_readQueue().current, item), now = DateTime.now();
    final progress = RecentWatchEntry(
      locator: item.locator, bangumiChineseTitle: titles?.seriesTitle,
      displayTitle: titles?.episodeTitle.isNotEmpty == true ? titles!.episodeTitle : item.displayTitle,
      episodeKey: episodeKey ?? partitionPrevious?.episodeKey ?? previous?.episodeKey ?? item.id,
      lastPosition: position, duration: duration, lastOpenedAt: now, lastSlot: _readPersistableSlot(),
      partialHash16Mb: identity?.partialFileHash16Mb ?? partitionPrevious?.partialHash16Mb,
      bangumiSubjectId: identity?.series.bangumiId, seriesKey: identity?.series.seriesKey, episodeNumber: identity?.episodeNumber,
      localFileRevision: itemRevision ?? partitionPrevious?.localFileRevision,
      strongVersionKey: itemStrong?.isNotEmpty == true ? itemStrong : partitionPrevious?.strongVersionKey,
    );
    // Only the caller receives write errors. Waiters re-read history after cleanup.
    final settled = Completer<bool>();
    final unresolved = identity == null && (previous == null || own) && item.kind == MediaSourceKind.localFile;
    final eof = force && owner == generation && !restricted && item.kind == MediaSourceKind.localFile &&
        _playbackState.status == PlaybackStatus.completed
        ? (item, identity, itemRevision, position, duration, progress.lastSlot) : null;
    _pendingProgressSave = (owner, settled, owner != generation, unresolved ? now : null, eof);
    var committed = false;
    try {
      if (restricted && !await _historyStore.advanceProgress(progress)) return;
      if (!restricted) await _historyStore.upsert(progress);
      if (!identical(_pendingProgressSave?.$2, settled)) return;
      committed = true;
      if (_failedPrewrite?.$1 == owner) _failedPrewrite = null;
      if (!_isDisposed() && (_readItemGeneration?.call() ?? _mediaSessionGeneration) == owner) {
        if (unresolved) _unresolvedWrite = (owner, now);
        if (identity != null && _unresolvedWrite?.$1 == owner) _unresolvedWrite = null;
      }
    } finally {
      if (_pendingProgressSave case (_, final done, _, final openedAt, _) when identical(done, settled)) {
        if (!committed && openedAt != null && _unresolvedWrite?.$1 == owner) {
          // A metadata merge can leave a copy in cache after rollback. Only that instance may be upgraded.
          final row = _historyStore.findByLocator(item.locator);
          if (row != null && identical(row.lastOpenedAt, openedAt)) _failedPrewrite = (owner, row);
        }
        _pendingProgressSave = null;
      }
      if (!settled.isCompleted) settled.complete(true);
    }
    if (!current()) return;
    if (restricted) _releasePendingInheritance();
    if ((_readItemGeneration?.call() ?? generation) != generation) return;
    // Lift a retired ID's filename rejection only after the verified stream supplies a title.
    if (partitionPrevious != null && partitionPrevious.hasSweepRejection &&
        partitionPrevious.episodeKey == identity?.episodeKey &&
        partitionPrevious.streamSubjectId == identity?.series.bangumiId && titles?.seriesTitle != null &&
        _historyStore.getManualTitle(partitionPrevious.episodeKey) == null) {
      await _historyStore.updateRecentBangumi(partitionPrevious,
          subjectId: partitionPrevious.streamSubjectId,
          chineseTitle: titles!.seriesTitle, coverUrl: partitionPrevious.bangumiCoverUrl);
    }
    if (!current() || _isLibraryQueue() || item.kind != MediaSourceKind.localFile) return;
    _publishQueue(refreshLocalQueue(_readQueue(), _historyStore, changed: item));
  }

  void dispose() => _clearProgressWrites();
}
