import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import '../config/index.dart';
import 'home_shelf_coordinator.dart';
import 'playback_orchestrator/local_queue_snapshot.dart';
import 'playback_orchestrator/local_revision_waiter.dart';
import 'playback_orchestrator/local_watch_progress_tracker.dart';
import 'playback_orchestrator/resume_admission.dart';
import 'stream_session_binding.dart';

/// An inline failure recovery can admit a replacement video, never attachments.
class DroppedOpen {
  final replaced = Completer<void>();
  final admitted = Completer<int?>();
  int? recovery;
}

/// Owns the episode queue and the watch history for the playback session.
class PlaybackQueueCoordinator {
  PlaybackQueueCoordinator({
    required this.historyStore,
    required this._mediaProvider,
    required this._readSession,
    required Future<void> Function(MediaItem, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}) openMedia,
    int? Function()? readItemGeneration,
    this._watchElapsedMs,
    this._sourceChapters,
    this._openDroppedMedia,
    this._openLogicalEpisode,
    this._openStreamRecentEntry,
    this._cancelPendingOpen,
    required this._isOpeningBlocked,
    this._pendingManualSwitch,
    this._allowDeferredAutoNext,
    required this._hasCurrentMedia,
    required this._attachDroppedFiles,
    // Standalone API compatibility. Only the session accepts identity evidence.
    void Function(MediaEpisodeIdentity)? writeIdentity,
    void Function(MediaEpisodeIdentity)? onConfirmedIdentity,
    required bool Function() autoResume,
    required Future<void> Function(Duration) seekToInheritedPosition,
    required Future<void> Function(RecentWatchEntry, int) restoreInheritedSlot,
    required int Function() readPersistableSlot,
    required this._onChanged,
    bool Function()? skipNonMainFeatureOnAutoNext,
    bool Function()? shouldPersistWatchProgress,
  }) : _openMediaItem = openMedia,
       _skipNonMainFeatureOnAutoNext = skipNonMainFeatureOnAutoNext ?? (() => true) {
    _progressTracker = LocalWatchProgressTracker(
      readHistoryStore: () => historyStore,
      readRevisions: () => _revisions,
      readSession: _readSession,
      readItemGeneration: readItemGeneration,
      pendingManualSwitch: _pendingManualSwitch,
      isDisposed: () => _disposed,
      isCurrentMediaSession: _isCurrentMediaSession,
      releasePendingInheritance: () => clearPendingInheritance(releaseTarget: true),
      autoResume: autoResume,
      seekToInheritedPosition: seekToInheritedPosition,
      restoreInheritedSlot: restoreInheritedSlot,
      readPersistableSlot: readPersistableSlot,
      shouldPersistWatchProgress: shouldPersistWatchProgress,
      readQueue: () => _queue.value,
      isLibraryQueue: () => isLibraryQueue,
      publishQueue: (queue) => _queue.value = queue,
    );
  }

  final LocalWatchHistoryStore historyStore;
  final SourceChapters? _sourceChapters;
  final MediaSourceProvider _mediaProvider;
  final WatchProgressSession Function() _readSession;
  final Future<void> Function(MediaItem, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}) _openMediaItem;
  late final LocalWatchProgressTracker _progressTracker;
  final int Function()? _watchElapsedMs;
  late final _revisions = LocalRevisionWaiter(_mediaProvider, historyStore, _watchElapsedMs);
  final Future<int?> Function(MediaItem, PlaybackQueue?, DroppedOpen)? _openDroppedMedia;
  final Future<void> Function(LogicalEpisodeKey, {required bool showToast, required bool automatic})? _openLogicalEpisode;
  final Future<void> Function(RecentWatchEntry entry)? _openStreamRecentEntry;
  final VoidCallback? _cancelPendingOpen;
  final bool Function() _isOpeningBlocked;
  final Future<void>? Function()? _pendingManualSwitch;
  final bool Function()? _allowDeferredAutoNext;
  final bool Function(int) _hasCurrentMedia;
  final Future<void> Function(List<String>, List<String>, List<String>, int) _attachDroppedFiles;
  final VoidCallback _onChanged;
  final bool Function() _skipNonMainFeatureOnAutoNext;

  late final LocalHomeShelfCoordinator homeShelf = LocalHomeShelfCoordinator(
    historyStore: historyStore, openEntry: _selectLocal,
    onChanged: () {
      if (_disposed) return;
      _queue.value = localQueueSnapshot();
      _onChanged();
    },
  );
  final _queue = ValueNotifier<PlaybackQueue>(const PlaybackQueue.empty());
  ValueListenable<PlaybackQueue> get queueListenable => _queue;
  Future<int?>? _localDropTail;
  Completer<void>? _dropScan;
  void _cancelDropScan() {
    _dropScan?.complete();
    _dropScan = null;
  }
  DroppedOpen? _directDropReplacement;
  int _dropId = 0, _navigationRequest = 0, _playlistId = 0;
  int? _dropGeneration; // Unbound while a queued open is assigning its own generation.
  ({MediaItem original, MediaItem? result})? _queueTarget;
  ({int playlist, bool yielded})? _localOpen; // Cancelling the target cannot restore publication rights.
  bool get hasPendingQueueTarget => _queueTarget != null;
  bool get shouldYieldQueueOpen => hasPendingQueueTarget ||
      _localOpen != null && _localOpen != (playlist: _playlistId, yielded: false);
  int get selectionRevision => _navigationRequest;
  int get playlistRevision => _playlistId;
  int beginSelection({bool preparing = false, bool folder = false, bool cancelPending = true}) {
    final request = ++_navigationRequest;
    _queueTarget = null;
    _revisions.cancelSelection();
    if (!folder) {
      _dropId++; // A scanned folder must not invalidate the next queued folder.
      _cancelDropScan();
    }
    _pendingLogical = null;
    if (preparing && cancelPending) _cancelPendingOpen?.call();
    if (request == _navigationRequest) _manualNavigationGeneration = preparing ? _mediaSessionGeneration : null;
    return request;
  }
  Future<T> runSelection<T>(Future<T> Function(int) start, {bool cancelPending = true, bool automatic = false}) async {
    final request = beginSelection(preparing: !automatic, cancelPending: cancelPending);
    try {
      return await start(request);
    } finally {
      _finishSelection(request);
    }
  }
  void _finishSelection(int? request) {
    if (request != _navigationRequest) return;
    _queueTarget = null;
    _pendingLogical = null;
    _manualNavigationGeneration = null;
  }
  (int, List<String>)? _pendingFolder; // Only the last candidate in the serial chain can clear it.
  int? _manualNavigationGeneration;
  (int, LogicalEpisodeKey)? _pendingLogical;
  VoidCallback? onLogicalNavigation;
  bool _disposed = false;

  int get _mediaSessionGeneration => _readSession().generation;
  PlaybackState get _playbackState => _readSession().playback;

  bool _isCurrentMediaSession(int generation) => !_disposed && _mediaSessionGeneration == generation;

  void confirmUserSeek(int generation) => _progressTracker.confirmUserSeek(generation);
  void Function()? prepareLocalSeek(int generation) => _progressTracker.prepareLocalSeek(generation);
  void onItemRetired() => _progressTracker.onItemRetired();
  void onMediaSessionAdvanced() {
    _cancelDropScan();
    _revisions.cancelSession();
  }

  void resetInheritance({bool hadDirectHistory = true, bool queueOpen = false}) {
    _replacePlaylist();
    _localOpen = queueOpen ? (playlist: _playlistId, yielded: false) : null;
    _progressTracker.resetInheritance(hadDirectHistory: hadDirectHistory);
  }

  void clearPendingInheritance({bool releaseTarget = false}) =>
      _progressTracker.clearPendingInheritance(releaseTarget: releaseTarget);

  void protectResume(Duration? target, {Duration? directStart}) =>
      _progressTracker.protectResume(target, directStart: directStart);

  bool admitDirectSample(PlaybackState state, {required bool video, required bool interrupted}) =>
      _progressTracker.admitDirectSample(state, video: video, interrupted: interrupted);

  void markManualSeek() => _progressTracker.markManualSeek();

  void clearQueue({bool forLocalOpen = false}) {
    if (forLocalOpen && shouldYieldQueueOpen) return;
    if (!forLocalOpen) _replacePlaylist();
    _queue.value = const PlaybackQueue.empty();
  }

  bool get isLibraryQueue => _queue.value.current?.logicalEpisodeKey != null;
  bool get hasPreviousLocalEpisode => _queue.value.hasPrevious;
  bool get hasNextLocalEpisode => _queue.value.hasNext;
  String? get previousLocalEpisodeTitle => localQueueTitle(_queue.value.previous);
  String? get nextLocalEpisodeTitle => localQueueTitle(_queue.value.next);
  PlaybackQueue localQueueSnapshot() => refreshLocalQueue(_queue.value, historyStore);

  void _replacePlaylist() {
    _playlistId++;
    _queueTarget = null;
    _revisions.cancelPlaylist();
  }

  RecentWatchEntry? recentEntryForLocator(String locator) => historyStore.findByLocator(locator);

  static const _externalAudioExtensions = {'.flac', '.mka', '.aac', '.mp3', '.ogg', '.opus', '.wav'};

  Future<void> handleDroppedPaths(List<String> paths) => _enqueue(paths, true, launch: false);
  Future<void> enqueueLocalPaths(List<String> paths, {required bool expandFolders}) =>
      _enqueue(paths, expandFolders, launch: true);

  Future<void> _enqueue(List<String> rawPaths, bool expandFolders, {required bool launch}) {
    if (_disposed || rawPaths.isEmpty) return Future<void>.value();
    final paths = rawPaths.map((p) => p.trim()).toList();
    final video = paths.any(LocalFileMediaSourceProvider.isSupportedVideoPath);
    final previous = _directDropReplacement;
    int? request = video ? beginSelection(preparing: true) : null;
    if (video && previous != null && !previous.replaced.isCompleted) previous.replaced.complete();
    final submitted = _mediaSessionGeneration;
    if (_localDropTail != null && _dropGeneration != null && _dropGeneration != submitted) {
      _localDropTail = null;
      _dropId++;
    }
    final id = _dropId;
    final scan = expandFolders && (paths.length != 1 || _mediaProvider is LocalFileMediaSourceProvider ||
        !video && !_externalAudioExtensions.contains(p.extension(paths.single).toLowerCase()));
    final folder = scan && !video && paths.any((path) {
      final ext = p.extension(path).toLowerCase();
      return path.isNotEmpty && !LocalFileMediaSourceProvider.isSupportedDanmakuPath(path) &&
          !LocalFileMediaSourceProvider.subtitleExtensions.contains(ext) && !_externalAudioExtensions.contains(ext);
    });
    if (folder) _pendingFolder = (id, paths);
    Future<int?> consume(int? owner) async {
      if (_disposed || id != _dropId) return null;
      final generation = _mediaSessionGeneration;
      final recovered = video && previous?.recovery == generation;
      if (submitted != generation && owner != generation && !recovered) return null;
      _dropGeneration = generation;
      ({List<String> paths, bool expandedDirectory})? selection;
      if (scan) {
        final cancel = _dropScan = Completer<void>();
        try {
          selection = await Future.any<({List<String> paths, bool expandedDirectory})?>([
            expandDroppedPaths(paths),
            cancel.future.then((_) => null),
          ]);
          if (selection == null) return null;
        } finally {
          if (identical(_dropScan, cancel)) _dropScan = null;
        }
      }
      if (!_isCurrentMediaSession(generation) || id != _dropId) return null;
      if (!video && selection != null && selection.paths.any(LocalFileMediaSourceProvider.isSupportedVideoPath)) {
        request = beginSelection(preparing: true, folder: true);
        if (_disposed || id != _dropId) return null;
        _dropGeneration = _mediaSessionGeneration;
      }
      if (_pendingFolder == (id, paths)) _pendingFolder = null;
      return _openLocalSelection(selection?.paths ?? paths, owner, selection?.expandedDirectory ?? false, launch);
    }
    // Release the candidate before EOF or queued sidecars can resume, even on scan failure.
    final next = (_localDropTail?.then(consume) ?? consume(submitted)).whenComplete(() {
      if (_pendingFolder == (id, paths)) _pendingFolder = null;
      _finishSelection(request);
    });
    final settled = _localDropTail = next.catchError((Object _) => null);
    settled.whenComplete(() {
      if (identical(_localDropTail, settled)) _localDropTail = null;
    });
    return next;
  }

  Future<int?> _openLocalSelection(List<String> rawPaths, int? owner, bool expandedDirectory, bool launch) async {
    final videos = <String>[], danmakuPaths = <String>[], subtitlePaths = <String>[], audioPaths = <String>[];
    for (final path in rawPaths) {
      final ext = p.extension(path).toLowerCase();
      if (LocalFileMediaSourceProvider.isSupportedVideoPath(path)) {
        videos.add(path.replaceAll('\\', '/'));
      } else if (LocalFileMediaSourceProvider.isSupportedDanmakuPath(path)) {
        danmakuPaths.add(path);
      } else if (LocalFileMediaSourceProvider.subtitleExtensions.contains(ext)) {
        subtitlePaths.add(path);
      } else if (_externalAudioExtensions.contains(ext)) {
        audioPaths.add(p.normalize(path).replaceAll('\\', '/'));
      }
    }
    var generation = _mediaSessionGeneration;
    if (videos.isEmpty && owner != generation) return null;
    if (videos.isNotEmpty) {
      final id = _dropId, request = _navigationRequest;
      bool currentRequest() => _isCurrentMediaSession(generation) &&
          id == _dropId && request == _navigationRequest;
      videos.sort(compareLocalDropPaths);
      final seen = <String>{};
      final paths = videos.where((p) => seen.add(localQueuePathKey(p))).take(maxLocalDropVideos);
      final entries = launch && videos.length == 1 && _mediaProvider is! LocalFileMediaSourceProvider
          ? _revisions.placeholders([videos.first])
          : await _revisions.prepare(paths.toList(), videos.first, currentRequest, directory: expandedDirectory);
      while (currentRequest()) {
        final pending = _pendingManualSwitch?.call();
        if (pending == null) break;
        await pending;
      }
      if (!currentRequest() || entries.isEmpty) return null;
      final existing = isLibraryQueue ? const PlaybackQueue.empty() : localQueueSnapshot();
      final queue = expandedDirectory || videos.length > 1
          ? existing.mergeLocalFiles(entries, pathKey: localQueuePathKey) : null;
      final current = existing.current?.localPath;
      if (queue != null && current != null && _hasCurrentMedia(generation) &&
          localQueuePathKey(current) == localQueuePathKey(videos.first)) {
        if (!identical(queue, existing)) {
          _replacePlaylist();
          _queue.value = queue;
          _onChanged();
        }
      } else {
        final item = entries.first.item, open = _openDroppedMedia;
        if (open == null) {
          await _openMediaItem(item, localQueue: queue);
          return null; // Standalone clients cannot attest to a media generation.
        }
        _dropGeneration = null;
        final drop = _directDropReplacement = DroppedOpen();
        final int? opened;
        try {
          opened = await open(item, queue, drop);
        } finally {
          if (identical(_directDropReplacement, drop)) _directDropReplacement = null;
        }
        if (opened == null || !_hasCurrentMedia(opened)) return null;
        if (id != _dropId) return opened;
        _dropGeneration = generation = opened;
      }
    }
    if (!_isCurrentMediaSession(generation)) return null;
    await _attachDroppedFiles(danmakuPaths, subtitlePaths, audioPaths, generation);
    return generation;
  }

  Future<void> pickAndOpenLocalVideo() => _selectLocal();
  Future<void> openRecentEntry(RecentWatchEntry entry) => homeShelf.open(entry);

  Future<void> _selectLocal([RecentWatchEntry? recent]) async {
    if (_disposed || recent == null && _mediaProvider is! LocalFileMediaSourceProvider) return;
    await runSelection((request) async {
      final generation = _mediaSessionGeneration;
      bool current() => _isCurrentMediaSession(generation) && request == _navigationRequest;
      if (recent != null && isStreamRecentLocator(recent.locator)) return await _openStreamRecentEntry?.call(recent);
      final path = recent?.locator ?? await (_mediaProvider as LocalFileMediaSourceProvider).pickLocalVideoPath();
      if (path == null || !current()) return;
      final entries = await _revisions.prepare([path], path, current, recent: recent);
      if (current() && entries.isNotEmpty) await _openMediaItem(entries.single.item, recent: recent);
    });
  }

  Future<void> removeRecentEntry(String locator, {RecentWatchEntry? expected}) =>
      homeShelf.remove(locator, expected: expected);

  /// Claim a match once, synchronously. The sink merges its evidence before
  /// any seek, slot restoration or downstream notification can observe it.
  RecentWatchEntry? claimInheritance(MediaItem item, MediaEpisodeIdentity identity, int generation,
      {required bool lateConfirmation}) =>
      _progressTracker.claimInheritance(item, identity, generation, lateConfirmation: lateConfirmation);

  Future<void> discardConflictingDirectResume(int generation) =>
      _progressTracker.discardConflictingDirectResume(generation);

  Future<void> applyInheritance(RecentWatchEntry entry, int generation) =>
      _progressTracker.applyInheritance(entry, generation);

  Future<List<String>> findLocalPlaylist(MediaItem item, LocalFileMediaSourceProvider? provider) async {
    if (_disposed || provider == null || !LocalFileMediaSourceProvider.isSupportedVideoPath(item.locator)) return [];
    _replacePlaylist();
    final owner = (_mediaSessionGeneration, _playlistId);
    final entries = await _revisions.prepare(const [], item.locator, () => _ownsPlaylist(owner),
        playlist: true, siblings: provider, known: item);
    return PreparedLocalPlaylist(owner, entries);
  }

  bool _ownsPlaylist((int?, int) owner) => !_disposed && owner.$2 == _playlistId &&
      (owner.$1 == null || owner.$1 == _mediaSessionGeneration);

  Future<void> setLocalPlaylist(Iterable<String> paths, String currentPath) async {
    if (_disposed) return;
    if (paths is PreparedLocalPlaylist) {
      if (_ownsPlaylist(paths.owner)) setQueue(PlaybackQueue(entries: paths.entries), currentPath);
      return;
    }
    final raw = paths.toList();
    final probe = raw.isNotEmpty && _mediaProvider is LocalFileMediaSourceProvider;
    _replacePlaylist();
    // Standalone filename clients need no session to navigate the placeholder.
    final owner = (_openDroppedMedia == null ? null : _mediaSessionGeneration, _playlistId);
    if (_openDroppedMedia == null || !probe) {
      setQueue(PlaybackQueue(entries: _revisions.placeholders(raw)), currentPath, seed: true);
      if (!probe || !_ownsPlaylist(owner)) return;
    }
    final entries = await _revisions.prepare(raw, currentPath, () => _ownsPlaylist(owner), playlist: true);
    if (entries.isNotEmpty && _ownsPlaylist(owner)) setQueue(PlaybackQueue(entries: entries), currentPath);
  }

  void setQueue(PlaybackQueue queue, String locator, {bool selected = false, bool seed = false, bool fromOpen = false}) {
    if (fromOpen) {
      _localOpen = null;
      _progressTracker.bindOpenZone();
    }
    if (!seed) _replacePlaylist();
    // Logical identity already selected the index. Locators can be shared.
    final locate = !selected && queue.current?.logicalEpisodeKey == null;
    _queue.value = locate ? selectLocalLocator(queue, locator) : queue;
    if (locate) _sourceChapters?.bindLocal(() => _queue.value, historyStore);
  }

  Future<void> playPreviousLocalEpisode() => _playLocalPlaylistIndex(_queue.value.currentIndex - 1);

  ({int? index, PlaybackQueueEntry? next, String? issue}) _automaticTarget() {
    final queue = localQueueSnapshot();
    final index = queue.nextPlayableIndex(skipNonMainFeature: _skipNonMainFeatureOnAutoNext());
    final next = index == null ? null : queue.entries[index];
    final issue = next == null ? null : automaticEpisodeIssue(queue.current!, next);
    return issue == null ? (index: index, next: next, issue: null) : (index: null, next: null, issue: issue);
  }

  int? nextAutoPlayIndex() => _automaticTarget().index;
  PlaybackQueueEntry? nextAutoPlayEntry() => _automaticTarget().next;

  PlaybackEndState buildCompletedEndState({String message = ''}) {
    final target = _automaticTarget();
    return PlaybackEndState(reason: PlaybackEndReason.completed,
        canAutoAdvance: target.next != null, next: target.next, message: target.issue ?? message);
  }

  /// Manual navigation includes every entry. Completion uses the live preference.
  Future<void> playNextLocalEpisode({bool silent = false, bool respectSkipNonMainFeature = false}) =>
      _playLocalPlaylistIndex(
        respectSkipNonMainFeature ? nextAutoPlayIndex() : _queue.value.currentIndex + 1,
        silent: silent, automatic: respectSkipNonMainFeature,
      );

  /// Opens an entry by index while retaining the active queue across folders.
  Future<void> playLocalQueueIndex(int index) => index == _queue.value.currentIndex &&
      (_openDroppedMedia == null || _hasCurrentMedia(_mediaSessionGeneration))
      ? Future<void>.value() : _playLocalPlaylistIndex(index);

  Future<void> _playLocalPlaylistIndex(int? target, {bool silent = false, bool automatic = false}) async {
    if (_disposed || target == null || target < 0 || target >= _queue.value.length) return;
    final manual = _manualNavigationGeneration;
    if (automatic && manual != null && (hasPendingQueueTarget || _hasCurrentMedia(manual))) return;
    if (automatic && _pendingFolder?.$1 == _dropId) {
      final revision = _navigationRequest, generation = _mediaSessionGeneration;
      while (_pendingFolder?.$1 == _dropId) {
        final wait = _localDropTail;
        if (wait == null) break;
        await wait;
        if (!_isCurrentMediaSession(generation) || revision != _navigationRequest) return;
      }
      if (!_canResumeAutoNext(target)) return;
    }
    final entry = _queue.value.entries[target];
    final logical = entry.logicalEpisodeKey;
    if (logical != null && _pendingLogical == (_mediaSessionGeneration, logical)) return;
    final source = _sourceChapters;
    // Logical navigation must let the confirmed first frame finish its handoff.
    final request = beginSelection(preparing: !automatic && _openDroppedMedia != null, cancelPending: false);
    if (!automatic && logical == null && source?.handlesNavigation != true) _cancelPendingOpen?.call();
    try {
      if (_disposed || request != _navigationRequest) return;
      final probe = logical == null && source?.handlesNavigation != true && needsProbe(entry.item);
      PlaybackQueue? candidate;
      if (probe || _pendingManualSwitch?.call() != null) {
        candidate = await prepareQueueTarget(target, probe: probe, automatic: automatic);
        if (candidate == null || request != _navigationRequest || probe && !identical(_queueTarget?.original, entry.item)) return;
      }
      if (_isOpeningBlocked()) return;
      if (source != null && source.handlesNavigation) {
        await (automatic ? source.autoNext((index: target, item: entry.item)) : source.select(target));
      } else if (logical != null) {
        final generation = _mediaSessionGeneration;
        _pendingLogical = (generation, logical);
        if (isStreamRecentLocator(entry.item.locator)) onLogicalNavigation?.call();
        await _openLogicalEpisode?.call(logical, showToast: !silent, automatic: automatic);
      } else {
        final queue = candidate ?? localQueueSnapshot();
        await _openMediaItem(queue.entries[target].item, showToast: !silent, localQueue: queue);
      }
    } finally {
      _finishSelection(request);
    }
  }

  bool needsProbe(MediaItem item) => _revisions.needsProbe(item);

  Future<PlaybackQueue?> prepareQueueTarget(int target, {bool probe = true, bool? automatic}) async {
    final request = _navigationRequest;
    final standalone = _openDroppedMedia == null && _revisions.preparingPlaylist;
    if (standalone) _replacePlaylist();
    final owner = (standalone ? null : _mediaSessionGeneration, _playlistId);
    final from = _queue.value.currentIndex, entry = _queue.value.entries[target];
    automatic ??= _manualNavigationGeneration != owner.$1 && _playbackState.status == PlaybackStatus.completed;
    bool current() => request == _navigationRequest && _ownsPlaylist(owner) &&
        retainsLocalTarget(_queue.value, from, target, entry);
    // A disconnect can route this same selection through chapter admission.
    var item = identical(_queueTarget?.original, entry.item) ? _queueTarget?.result : null;
    while (current()) {
      if (probe && _localOpen?.playlist == _playlistId) _localOpen = (playlist: _playlistId, yielded: true);
      if (probe) _queueTarget = (original: entry.item, result: item);
      final wait = _pendingManualSwitch?.call() ??
          (automatic && _pendingFolder?.$1 == _dropId ? _localDropTail : null);
      if (wait != null) {
        await wait;
        final takeover = probe && !automatic && _localOpen == (playlist: owner.$2, yielded: true);
        if (!current() || !takeover && !_hasCurrentMedia(_mediaSessionGeneration)) return null;
        continue;
      }
      if (_isOpeningBlocked() || automatic && !_canResumeAutoNext(target)) return null;
      if (!probe) return localQueueSnapshot();
      if (item != null) return refreshLocalQueue(_queue.value, historyStore, target: target, replacement: item);
      item = await _revisions.probeTarget(entry.item.locator, current);
      if (item == null) return null;
    }
    return null;
  }

  bool _canResumeAutoNext(int target) => _playbackState.status == PlaybackStatus.completed &&
      _allowDeferredAutoNext?.call() != false && target == nextAutoPlayIndex();

  void maybePersistProgress() => _progressTracker.maybePersistProgress(persistCurrentWatchProgress);

  Future<void> persistCurrentWatchProgress({required bool force}) =>
      _progressTracker.persistCurrentWatchProgress(force: force);

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _queueTarget = null;
    _progressTracker.clearOpenState();
    _revisions.dispose();
    _cancelDropScan();
    _localDropTail = null;
    _progressTracker.dispose();
    _queue.dispose();
  }
}
