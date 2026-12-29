import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import '../config/index.dart';
import 'home_shelf_coordinator.dart';
import 'playback_orchestrator/resume_admission.dart';
import 'stream_session_binding.dart';

// Carry revisions through the existing filename-only sibling contract.
class _LocalPlaylist extends UnmodifiableListView<String> {
  _LocalPlaylist(this.entries) : super(entries.map((e) => e.item.locator));
  final List<PlaybackQueueEntry> entries;
}

/// Owns the episode queue and the watch history for the playback session.
class PlaybackQueueCoordinator {
  PlaybackQueueCoordinator({
    required this.historyStore,
    required this._mediaProvider,
    required this._readSession,
    required Future<void> Function(
      MediaItem item, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}
    ) openMedia,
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
    // Source compatibility for standalone queue clients. Only the session
    // accepts identity evidence now. The queue retains no writer callbacks.
    void Function(MediaEpisodeIdentity)? writeIdentity,
    void Function(MediaEpisodeIdentity)? onConfirmedIdentity,
    required this._autoResume,
    required this._seekToInheritedPosition,
    required this._restoreInheritedSlot,
    required this._readPersistableSlot,
    required this._onChanged,
    bool Function()? skipNonMainFeatureOnAutoNext,
    this._shouldPersistWatchProgress,
  }) : _openMediaItem = openMedia,
       _skipNonMainFeatureOnAutoNext = skipNonMainFeatureOnAutoNext ?? (() => true);

  final LocalWatchHistoryStore historyStore;
  final SourceChapters? _sourceChapters;
  final MediaSourceProvider _mediaProvider;
  final ({
    int generation, MediaItem? item, MediaEpisodeIdentity? identity,
    PlaybackState playback, bool visible, bool open,
  }) Function() _readSession;
  final Future<void> Function(
    MediaItem item, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}
  ) _openMediaItem;
  final Future<int?> Function(MediaItem, PlaybackQueue?)? _openDroppedMedia;
  final Future<void> Function(
    LogicalEpisodeKey, {required bool showToast, required bool automatic}
  )? _openLogicalEpisode;
  final Future<void> Function(RecentWatchEntry entry)? _openStreamRecentEntry;
  final VoidCallback? _cancelPendingOpen;
  final bool Function() _isOpeningBlocked;
  final Future<void>? Function()? _pendingManualSwitch;
  final bool Function()? _allowDeferredAutoNext;
  final bool Function(int) _hasCurrentMedia;
  final Future<void> Function(List<String>, List<String>, List<String>, int)
      _attachDroppedFiles;
  final bool Function() _autoResume;
  final Future<void> Function(Duration) _seekToInheritedPosition;
  final Future<void> Function(RecentWatchEntry, int) _restoreInheritedSlot;
  final int Function() _readPersistableSlot;
  final VoidCallback _onChanged;
  final bool Function() _skipNonMainFeatureOnAutoNext;
  final bool Function()? _shouldPersistWatchProgress;

  late final HomeShelfCoordinator<RecentWatchEntry> homeShelf =
      LocalHomeShelfCoordinator(
        historyStore: historyStore,
        openEntry: _openRecentEntry,
        onChanged: () {
          if (_disposed) return;
          _queue.value = localQueueSnapshot();
          _onChanged();
        },
      );
  final _queue = ValueNotifier<PlaybackQueue>(const PlaybackQueue.empty());
  ValueListenable<PlaybackQueue> get queueListenable => _queue;
  Future<int?>? _localDropTail;
  int? _dropGeneration; // Unbound while a queued open is assigning its own generation.
  int _navigationRequest = 0;
  int get selectionRevision => _navigationRequest;
  int beginSelection({bool preparing = false, bool folder = false, bool cancelPending = true}) {
    final request = ++_navigationRequest;
    if (!folder) _dropId++; // A scanned folder must not invalidate the next queued folder.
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
    _pendingLogical = null;
    _manualNavigationGeneration = null;
  }
  (int, List<String>)? _pendingFolder; // Only the last candidate in the serial chain can clear it.
  int? _manualNavigationGeneration;
  (int, LogicalEpisodeKey)? _pendingLogical;
  VoidCallback? onLogicalNavigation;
  bool _disposed = false;

  int get _mediaSessionGeneration => _readSession().generation;
  MediaItem? get _currentItem => _readSession().item;
  MediaEpisodeIdentity? get _currentIdentity => _readSession().identity;
  PlaybackState get _playbackState => _readSession().playback;
  bool get _mediaVisible => _readSession().visible;
  bool get _currentItemIsOpen => _readSession().open;

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && _mediaSessionGeneration == generation;

  (int, DateTime)? _unresolvedWrite;
  DateTime _lastHistoryPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _manualSeekSinceOpen = false;
  bool _openedWithoutDirectHistory = false;
  bool _exactInheritanceHit = false;
  bool _bangumiInheritanceTried = false;
  Duration? _pendingInheritedPosition;
  Duration? _pendingInheritedDuration;

  void resetInheritance({bool hadDirectHistory = true}) {
    _playlistId++;
    _unresolvedWrite = null;
    _manualSeekSinceOpen = false;
    _openedWithoutDirectHistory = !hadDirectHistory;
    _exactInheritanceHit = false;
    _bangumiInheritanceTried = false;
  }

  void clearPendingInheritance() {
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
  }

  Duration? _protectedTarget;

  void protectResume(Duration? target) => _protectedTarget = target;

  void markManualSeek() {
    _manualSeekSinceOpen = true;
    clearPendingInheritance();
    _protectedTarget = null;
  }

  void clearQueue() {
    _playlistId++;
    _queue.value = const PlaybackQueue.empty();
  }

  bool get isLibraryQueue => _queue.value.current?.logicalEpisodeKey != null;

  bool get hasPreviousLocalEpisode => _queue.value.hasPrevious;
  bool get hasNextLocalEpisode => _queue.value.hasNext;
  String? get previousLocalEpisodeTitle => _title(_queue.value.previous);
  String? get nextLocalEpisodeTitle => _title(_queue.value.next);

  String? _title(PlaybackQueueEntry? entry) {
    if (entry?.logicalEpisodeKey != null) return entry!.item.displayTitle;
    final path = entry?.localPath;
    return path == null ? entry?.item.displayTitle : p.basenameWithoutExtension(path);
  }

  /// Keep provider identity and metadata when refreshing local history.
  PlaybackQueue localQueueSnapshot() {
    final queue = _queue.value;
    // Library duration and identity belong to the resolved episode, not to
    // the last file version seen by local history.
    if (queue.isEmpty || isLibraryQueue) return queue;
    return PlaybackQueue(
      entries: queue.entries.map((entry) {
        final path = entry.localPath;
        if (path == null || entry.item.kind != MediaSourceKind.localFile) return entry;
        final duration = historyStore.findByLocator(path)?.duration;
        if (duration == entry.duration) return entry;
        return PlaybackQueueEntry(
          item: entry.item,
          localPath: path,
          partialFileHash16Mb: entry.partialFileHash16Mb,
          duration: duration,
          isNonMainFeatureOverride: entry.isNonMainFeatureOverride,
        );
      }).toList(),
      currentIndex: queue.currentIndex,
    );
  }

  int _dropId = 0;
  int _playlistId = 0;

  PlaybackQueueEntry _entry(MediaItem item) => PlaybackQueueEntry(
    item: item, localPath: item.locator,
    duration: historyStore.findByLocator(item.locator)?.duration,
  );

  Future<List<PlaybackQueueEntry>> _prepare(
    List<String> paths, String selected, bool Function() current, [MediaItem? known]
  ) async {
    if (paths.isEmpty) return const [];
    final first = known ?? await _localPlaybackItem(selected);
    final entries = <PlaybackQueueEntry>[];
    final key = localQueuePathKey(selected);
    for (final batch in paths.slices(8)) {
      if (!current()) return const [];
      final items = await Future.wait(batch.map((path) =>
          localQueuePathKey(path) == key ? Future.value(first) : _localPlaybackItem(path)));
      entries.addAll(items.map(_entry));
    }
    return current() ? entries : const [];
  }

  /// Resume/progress lookup for a queue locator (delegates to history).
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      historyStore.findByLocator(locator);

  static const _externalAudioExtensions = {
    '.flac', '.mka', '.aac', '.mp3', '.ogg', '.opus', '.wav',
  };

  Future<void> handleDroppedPaths(List<String> paths) => _enqueue(paths, true, launch: false);
  Future<void> enqueueLocalPaths(List<String> paths, {required bool expandFolders}) =>
      _enqueue(paths, expandFolders, launch: true);

  Future<void> _enqueue(List<String> rawPaths, bool expandFolders, {required bool launch}) {
    if (_disposed || rawPaths.isEmpty) return Future<void>.value();
    final paths = rawPaths.map((p) => p.trim()).toList();
    final video = paths.any(LocalFileMediaSourceProvider.isSupportedVideoPath);
    int? request = video ? beginSelection(preparing: true) : null;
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
      if (submitted != generation && owner != generation) return null;
      _dropGeneration = generation;
      final selection = scan ? await expandDroppedPaths(paths) : null;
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
          ? [_entry(_fallback(videos.first))]
          : await _prepare(paths.toList(), videos.first, currentRequest);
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
        final opened = await open(item, queue);
        if (opened == null || !_hasCurrentMedia(opened)) return null;
        if (id != _dropId) return opened;
        _dropGeneration = generation = opened;
      }
    }
    if (!_isCurrentMediaSession(generation)) return null;
    await _attachDroppedFiles(danmakuPaths, subtitlePaths, audioPaths, generation);
    return generation;
  }

  Future<MediaItem> _localPlaybackItem(String path, {RecentWatchEntry? recent}) async {
    if (_mediaProvider case LocalFileMediaSourceProvider provider) {
      return provider.createLocalPlaybackItemAsync(path).timeout(
          const Duration(seconds: 5), onTimeout: () => _fallback(path, recent));
    }
    return _fallback(path, recent);
  }

  MediaItem _fallback(String path, [RecentWatchEntry? recent]) => MediaItem(
    id: recent?.episodeKey ?? path, providerId: _mediaProvider.providerId,
    kind: MediaSourceKind.localFile,
    displayTitle: recent?.displayTitle ?? p.basename(path), locator: path,
  );

  /// Opens a [RecentWatchEntry] from the empty-home card list.
  Future<void> openRecentEntry(RecentWatchEntry entry) => homeShelf.open(entry);

  Future<void> _openRecentEntry(RecentWatchEntry entry) async {
    if (_disposed) return;
    await runSelection((request) async {
      final generation = _mediaSessionGeneration;
      if (isStreamRecentLocator(entry.locator)) return await _openStreamRecentEntry?.call(entry);
      final item = await _localPlaybackItem(entry.locator, recent: entry);
      if (_isCurrentMediaSession(generation) && request == _navigationRequest) await _openMediaItem(item, recent: entry);
    });
  }

  Future<void> removeRecentEntry(String locator) => homeShelf.remove(locator);

  /// Claim a match once, synchronously. The sink merges its evidence before
  /// any seek, slot restoration or downstream notification can observe it.
  RecentWatchEntry? claimInheritance(
    MediaItem item,
    MediaEpisodeIdentity identity,
    int generation, {
    required bool lateConfirmation,
  }) {
    if (!_isCurrentMediaSession(generation) ||
        !_currentItemIsOpen ||
        !_openedWithoutDirectHistory ||
        _manualSeekSinceOpen ||
        _exactInheritanceHit) {
      return null;
    }
    if (lateConfirmation) {
      if (_bangumiInheritanceTried) return null;
      _bangumiInheritanceTried = true;
    }
    final match = historyStore.findExactIdentityInheritance(
      identity,
      excludeLocator: item.locator,
      queryLocator: item.locator,
      queryFileRevision: item.metadata['localFileRevision'],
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
  bool _ownsWrite(RecentWatchEntry? row) => _unresolvedWrite?.$1 == _mediaSessionGeneration &&
      identical(row?.lastOpenedAt, _unresolvedWrite?.$2);

  bool _unboundLocator(MediaItem item, RecentWatchEntry row, String? revision) =>
      item.kind == MediaSourceKind.localFile && row.episodeKey == item.locator && row.locator == item.locator &&
      row.seriesKey == null && row.episodeNumber == null && row.bangumiSubjectId == null &&
      row.normalizedStrongVersionKey == null && historyStore.getManualTitle(row.episodeKey) == null &&
      historyStore.findManualBangumiBindingForEntry(row) == null &&
      revision != null && revision.isNotEmpty && revision == row.localFileRevision;

  Future<void> discardConflictingDirectResume(int generation) async {
    if (!_canRestore(generation) || !_currentItemIsOpen || _playbackState.position <= Duration.zero) return;
    final item = _currentItem;
    if (_openedWithoutDirectHistory && item != null && _unresolvedWrite != null) {
      final row = historyStore.findByLocator(item.locator);
      if (row != null && _ownsWrite(row) && row.partialHash16Mb == null &&
          _unboundLocator(item, row, item.metadata['localFileRevision'])) {
        return;
      }
    }
    clearPendingInheritance();
    _protectedTarget = null;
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

  Future<List<String>> findLocalPlaylist(MediaItem item, LocalFileMediaSourceProvider? provider) async {
    if (provider == null || !LocalFileMediaSourceProvider.isSupportedVideoPath(item.locator)) return [];
    final generation = _mediaSessionGeneration;
    final paths = await provider.listSiblingVideoPaths(item.locator);
    if (!_isCurrentMediaSession(generation) || !paths.contains(item.locator)) return [];
    return _LocalPlaylist(await _prepare(paths, item.locator,
        () => _isCurrentMediaSession(generation), item));
  }

  Future<void> setLocalPlaylist(Iterable<String> paths, String currentPath) async {
    if (_disposed) return;
    if (paths is _LocalPlaylist) {
      setQueue(PlaybackQueue(entries: paths.entries), currentPath);
      return;
    }
    // Standalone queue clients can navigate a list of filenames immediately,
    // even without a bound playback session. Never invent a file revision.
    final raw = paths.toList();
    if (_openDroppedMedia == null || raw.isEmpty || _mediaProvider is! LocalFileMediaSourceProvider) {
      final entries = raw.map((path) => _entry(_fallback(path))).toList();
      setQueue(PlaybackQueue(entries: entries), currentPath);
      if (raw.isEmpty || _mediaProvider is! LocalFileMediaSourceProvider) return;
    }
    final request = ++_playlistId;
    bool current() => !_disposed && request == _playlistId;
    final entries = await _prepare(raw, currentPath, current);
    if (current()) setQueue(PlaybackQueue(entries: entries), currentPath);
  }

  void setQueue(PlaybackQueue queue, String locator, {bool selected = false}) {
    _playlistId++;
    // Logical identity already selected the index. Locators can be shared.
    if (selected || queue.current?.logicalEpisodeKey != null) {
      _queue.value = queue;
      return;
    }
    // Preserve case-sensitive stream locators. Only local files use path keys.
    var index = queue.entries.indexWhere((entry) => entry.item.locator == locator);
    if (index < 0) {
      final key = localQueuePathKey(locator);
      index = queue.entries.indexWhere((entry) =>
          entry.item.kind == MediaSourceKind.localFile &&
          localQueuePathKey(entry.localPath ?? entry.item.locator) == key);
    }
    _queue.value = index < 0
        ? const PlaybackQueue.empty()
        : PlaybackQueue(entries: queue.entries, currentIndex: index);
    _sourceChapters?.bindLocal(() => _queue.value, historyStore);
  }

  Future<void> playPreviousLocalEpisode() => _playLocalPlaylistIndex(_queue.value.currentIndex - 1);

  int? nextAutoPlayIndex() => localQueueSnapshot().nextPlayableIndex(skipNonMainFeature: _skipNonMainFeatureOnAutoNext());
  PlaybackQueueEntry? nextAutoPlayEntry() => localQueueSnapshot().nextPlayable(skipNonMainFeature: _skipNonMainFeatureOnAutoNext());

  PlaybackEndState buildCompletedEndState({String message = ''}) => PlaybackEndState.completed(
    queue: localQueueSnapshot(), skipNonMainFeature: _skipNonMainFeatureOnAutoNext(), message: message,
  );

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
    if (automatic && manual != null && _hasCurrentMedia(manual)) return;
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
    var pending = _pendingManualSwitch?.call();
    final request = beginSelection();
    if (!automatic && logical == null && source?.handlesNavigation != true) _cancelPendingOpen?.call();
    try {
      if (pending != null) {
        final generation = _mediaSessionGeneration, index = _queue.value.currentIndex;
        if (!automatic) _manualNavigationGeneration = generation;
        while (pending != null || automatic && _pendingFolder?.$1 == _dropId) {
          final wait = pending ?? _localDropTail;
          if (wait == null) break;
          await wait;
          if (!_isCurrentMediaSession(generation) || request != _navigationRequest || !_hasCurrentMedia(generation)) return;
          pending = _pendingManualSwitch?.call();
        }
        final queue = _queue.value;
        if (queue.currentIndex != index || target >= queue.length) return;
        final updated = queue.entries[target];
        if (!identical(updated.item, entry.item) || updated.logicalEpisodeKey != logical) return;
        if (automatic && !_canResumeAutoNext(target)) return;
      }
      if (_isOpeningBlocked()) return;
      if (source != null && source.handlesNavigation) {
        await (automatic ? source.autoNext((index: target, item: entry.item)) : source.select(target));
      } else if (logical != null) {
        final generation = _mediaSessionGeneration;
        if (!automatic) _manualNavigationGeneration = generation;
        _pendingLogical = (generation, logical);
        if (isStreamRecentLocator(entry.item.locator)) onLogicalNavigation?.call();
        await _openLogicalEpisode?.call(logical, showToast: !silent, automatic: automatic);
      } else {
        await _openMediaItem(entry.item, showToast: !silent, localQueue: localQueueSnapshot());
      }
    } finally {
      _finishSelection(request);
    }
  }

  bool _canResumeAutoNext(int target) => _playbackState.status == PlaybackStatus.completed &&
      _allowDeferredAutoNext?.call() != false && target == nextAutoPlayIndex();

  void maybePersistProgress() {
    if (_disposed || !_mediaVisible || _currentItem == null) return;
    unawaited(persistCurrentWatchProgress(force: false));
  }

  Future<void> persistCurrentWatchProgress({required bool force}) async {
    final item = _currentItem;
    if (item == null || !_currentItemIsOpen || _shouldPersistWatchProgress?.call() == false) return;
    final target = _protectedTarget;
    if (target != null) {
      if (_playbackState.position <= target && _playbackState.status != PlaybackStatus.completed) return;
      _protectedTarget = null;
    }
    final now = DateTime.now();
    if (!force && now.difference(_lastHistoryPersistAt) < const Duration(seconds: 5)) return;
    _lastHistoryPersistAt = now;
    final generation = _mediaSessionGeneration;
    final itemRevision = item.metadata['localFileRevision'] ??
        (item.kind == MediaSourceKind.localFile && _mediaProvider is LocalFileMediaSourceProvider
            ? await LocalFileMediaSourceProvider.localFileRevisionForAsync(item.locator)
            : null);
    if (!_isCurrentMediaSession(generation) || _currentItem != item) return;
    final previous = historyStore.findByLocator(item.locator);
    final identity = _currentIdentity;
    final own = _ownsWrite(previous);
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
    final partitionPrevious = historyStore.findByLocator(item.locator,
        fileRevision: itemRevision, partialHash16Mb: identity?.partialFileHash16Mb);
    final position = _pendingInheritedPosition ?? _playbackState.position;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : (_pendingInheritedDuration ?? Duration.zero);
    clearPendingInheritance();
    // Only the structured stream queue owns the series name. Generic
    // community items may have nothing but an episode display label.
    final queued = _queue.value.current;
    final stream = parseStreamRecentLocator(item.locator) != null;
    final titles = stream ? StreamWatchTitles(
      seriesTitle: queued?.item.locator == item.locator
          ? streamWorkTitle(queued?.seriesDisplayTitle)
          : null,
      episodeTitle: item.episodeIdentity?.episodeTitle ?? item.displayTitle,
    ) : null;
    _unresolvedWrite = identity == null && (previous == null || own) &&
        item.kind == MediaSourceKind.localFile ? (generation, now) : null;
    await historyStore.upsert(
      RecentWatchEntry(
        locator: item.locator,
        displayTitle: titles?.episodeTitle.isNotEmpty == true ? titles!.episodeTitle : item.displayTitle,
        bangumiChineseTitle: titles?.seriesTitle,
        episodeKey: episodeKey ?? partitionPrevious?.episodeKey ?? previous?.episodeKey ?? item.id,
        lastPosition: position,
        duration: duration,
        lastOpenedAt: now,
        lastSlot: _readPersistableSlot(),
        partialHash16Mb: identity?.partialFileHash16Mb ?? partitionPrevious?.partialHash16Mb,
        bangumiSubjectId: identity?.series.bangumiId,
        seriesKey: identity?.series.seriesKey,
        episodeNumber: identity?.episodeNumber,
        localFileRevision: itemRevision ?? partitionPrevious?.localFileRevision,
        strongVersionKey: itemStrong?.isNotEmpty == true ? itemStrong : partitionPrevious?.strongVersionKey,
      ),
    );
    // The legacy upsert suppresses a retired ID. Only lift a known false
    // filename rejection after the verified stream actually supplied a title.
    if (partitionPrevious != null && partitionPrevious.hasSweepRejection &&
        partitionPrevious.episodeKey == identity?.episodeKey &&
        partitionPrevious.streamSubjectId == identity?.series.bangumiId &&
        titles?.seriesTitle != null &&
        historyStore.getManualTitle(partitionPrevious.episodeKey) == null) {
      await historyStore.updateRecentBangumi(partitionPrevious,
          subjectId: partitionPrevious.streamSubjectId,
          chineseTitle: titles!.seriesTitle, coverUrl: partitionPrevious.bangumiCoverUrl);
    }
    if (_disposed || isLibraryQueue || item.kind != MediaSourceKind.localFile) return;
    final key = localQueuePathKey(item.locator);
    final entry = _queue.value.entries
        .where((entry) => entry.item.kind == MediaSourceKind.localFile &&
            localQueuePathKey(entry.localPath ?? entry.item.locator) == key)
        .firstOrNull;
    if (entry != null && entry.duration != historyStore.findByLocator(item.locator)?.duration) {
      _queue.value = localQueueSnapshot();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _localDropTail = null;
    _unresolvedWrite = null;
    _queue.dispose();
  }
}
