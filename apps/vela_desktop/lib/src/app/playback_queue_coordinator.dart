import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import '../config/index.dart';
import 'home_shelf_coordinator.dart';
import 'playback_orchestrator/resume_admission.dart';
import 'stream_session_binding.dart';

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
  final Future<void> Function(RecentWatchEntry entry)?
  _openStreamRecentEntry;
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
  Future<void>? _localDropTail;
  int _navigationRequest = 0;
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

  DateTime _lastHistoryPersistAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _manualSeekSinceOpen = false;
  bool _openedWithoutDirectHistory = false;
  bool _exactInheritanceHit = false;
  bool _bangumiInheritanceTried = false;
  Duration? _pendingInheritedPosition;
  Duration? _pendingInheritedDuration;

  void resetInheritance({bool hadDirectHistory = true}) {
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
    _protectedTarget = null;
  }

  void clearQueue() {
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

  PlaybackQueueEntry _localQueueEntry(String path) => PlaybackQueueEntry(
    item: _localPlaybackItem(path),
    localPath: path,
    duration: historyStore.findByLocator(path)?.duration,
  );

  /// Resume/progress lookup for a queue locator (delegates to history).
  RecentWatchEntry? recentEntryForLocator(String locator) =>
      historyStore.findByLocator(locator);

  static const _externalAudioExtensions = {
    '.flac', '.mka', '.aac', '.mp3', '.ogg', '.opus', '.wav',
  };

  /// Expands directories before handing the selection to the existing open path.
  Future<void> handleDroppedPaths(List<String> rawPaths) =>
      enqueueLocalPaths(rawPaths, expandFolders: true);

  Future<void> enqueueLocalPaths(
    List<String> rawPaths, {
    required bool expandFolders,
  }) {
    if (_disposed || rawPaths.isEmpty) return Future<void>.value();
    final paths = List<String>.of(rawPaths);
    final previous = _localDropTail;
    Future<void> consume() async {
      if (_disposed) return;
      var needsExpansion = expandFolders;
      if (needsExpansion && paths.length == 1) {
        final path = paths.single.trim().replaceAll('\\', '/');
        if (!path.startsWith('//')) {
          // Keep the single-file drop responsive. Only stat the path here;
          // all directory traversal happens on the worker isolate.
          needsExpansion = FileSystemEntity.typeSync(path, followLinks: false) ==
              FileSystemEntityType.directory;
        }
      }
      final generation = _mediaSessionGeneration;
      final selection = needsExpansion ? await expandDroppedPaths(paths) : null;
      if (!_isCurrentMediaSession(generation)) return;
      await _openLocalSelection(
        selection?.paths ?? paths,
        expandedDirectory: selection?.expandedDirectory ?? false,
      );
    }

    final next = previous == null ? consume() : previous.then((_) => consume());
    final settled = next.then<void>((_) {}, onError: (Object _) {});
    _localDropTail = settled;
    return next.whenComplete(() {
      if (identical(_localDropTail, settled)) _localDropTail = null;
    });
  }

  Future<void> _openLocalSelection(
    List<String> rawPaths, {
    required bool expandedDirectory,
  }) async {
    final videos = <String>[];
    final danmakuPaths = <String>[];
    final subtitlePaths = <String>[];
    final audioPaths = <String>[];

    for (final raw in rawPaths) {
      final cleaned = raw.trim();
      if (cleaned.isEmpty) continue;
      if (LocalFileMediaSourceProvider.isSupportedVideoPath(cleaned)) {
        videos.add(cleaned.replaceAll('\\', '/'));
      } else if (LocalFileMediaSourceProvider.isSupportedDanmakuPath(cleaned)) {
        danmakuPaths.add(cleaned);
      } else {
        final ext = p.extension(cleaned).toLowerCase();
        if (LocalFileMediaSourceProvider.subtitleExtensions.contains(ext)) {
          subtitlePaths.add(cleaned);
        } else if (_externalAudioExtensions.contains(ext)) {
          audioPaths.add(p.normalize(cleaned).replaceAll('\\', '/'));
        }
      }
    }

    var generation = _mediaSessionGeneration;
    if (videos.isNotEmpty) {
      // Drops and forwarded launches share this serialized input path. A
      // user-selected file takes priority over an EOF from the outgoing item.
      var pending = _pendingManualSwitch?.call();
      if (pending != null) {
        final request = ++_navigationRequest;
        _manualNavigationGeneration = generation;
        try {
          while (pending != null) {
            await pending;
            if (!_isCurrentMediaSession(generation) ||
                request != _navigationRequest) {
              return;
            }
            pending = _pendingManualSwitch?.call();
          }
        } finally {
          if (request == _navigationRequest) _manualNavigationGeneration = null;
        }
      }
      videos.sort(compareLocalDropPaths);
      final first = videos.first;
      final existing = isLibraryQueue ? const PlaybackQueue.empty() : localQueueSnapshot();
      final useExplicitQueue = expandedDirectory || videos.length > 1;
      final seen = <String>{};
      final queue = useExplicitQueue
          ? existing.mergeLocalFiles(
              videos
                  .where((path) => seen.add(localQueuePathKey(path)))
                  .take(maxLocalDropVideos)
                  .map(_localQueueEntry),
              pathKey: localQueuePathKey,
            )
          : null;
      final current = existing.current?.localPath;
      if (queue != null &&
          current != null &&
          localQueuePathKey(current) == localQueuePathKey(first) &&
          _hasCurrentMedia(generation)) {
        if (!identical(queue, existing)) {
          _queue.value = queue;
          _onChanged();
        }
      } else {
        final item = _localPlaybackItem(first);
        final open = _openDroppedMedia;
        if (open == null) {
          await _openMediaItem(item, localQueue: queue);
          return; // Standalone clients cannot attest to a media generation.
        }
        final opened = await open(item, queue);
        if (opened == null || !_hasCurrentMedia(opened)) return;
        generation = opened;
      }
    }
    if (!_isCurrentMediaSession(generation)) return;
    await _attachDroppedFiles(danmakuPaths, subtitlePaths, audioPaths, generation);
  }

  MediaItem _localPlaybackItem(String path, {RecentWatchEntry? recent}) {
    final provider = _mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      return provider.createLocalPlaybackItem(path);
    }
    return MediaItem(
      id: recent?.episodeKey ?? path,
      providerId: provider.providerId,
      kind: MediaSourceKind.localFile,
      displayTitle: recent?.displayTitle ?? p.basename(path),
      locator: path,
    );
  }

  /// Opens a [RecentWatchEntry] from the empty-home card list.
  Future<void> openRecentEntry(RecentWatchEntry entry) => homeShelf.open(entry);

  Future<void> _openRecentEntry(RecentWatchEntry entry) {
    if (isStreamRecentLocator(entry.locator)) {
      final openStream = _openStreamRecentEntry;
      if (openStream == null) return Future<void>.value();
      return openStream(entry);
    }
    return _openMediaItem(
      _localPlaybackItem(entry.locator, recent: entry),
      recent: entry,
    );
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
    if (match == null) {
      return null;
    }
    _exactInheritanceHit = true;
    return match.entry;
  }

  Future<void> discardConflictingDirectResume(int generation) async {
    if (!_isCurrentMediaSession(generation) || !_currentItemIsOpen) return;
    if (_manualSeekSinceOpen) return;
    final playback = _playbackState;
    if (playback.position <= Duration.zero ||
        playback.status == PlaybackStatus.completed ||
        playback.status == PlaybackStatus.error) {
      return;
    }
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
    _protectedTarget = null;
    _exactInheritanceHit = true;
    try {
      await _seekToInheritedPosition(Duration.zero);
    } catch (_) {
      // A rejected correction must keep the original saved entry untouched.
    }
  }

  Future<void> applyInheritance(RecentWatchEntry entry, int generation) async {
    if (!_isCurrentMediaSession(generation) || _manualSeekSinceOpen) return;
    if (!_autoResume()) return;
    final playback = _playbackState;
    if (playback.position > Duration.zero ||
        playback.status == PlaybackStatus.completed ||
        playback.status == PlaybackStatus.error) {
      return;
    }

    var resumeAt = entry.lastPosition;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : entry.duration;
    if (duration > const Duration(seconds: 30) &&
        resumeAt >= duration - const Duration(seconds: 15)) {
      resumeAt = Duration.zero;
    }
    if (resumeAt > Duration.zero && _currentItemIsOpen) {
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

  Future<List<String>> findLocalPlaylist(
    MediaItem item,
    LocalFileMediaSourceProvider? provider,
  ) async {
    if (provider == null ||
        !LocalFileMediaSourceProvider.isSupportedVideoPath(item.locator) ||
        !await File(item.locator).exists()) {
      return const <String>[];
    }
    return provider.listSiblingVideoPaths(item.locator);
  }

  void setLocalPlaylist(Iterable<String> paths, String currentPath) {
    setQueue(PlaybackQueue(entries: paths.map(_localQueueEntry).toList()), currentPath);
  }

  void setQueue(PlaybackQueue queue, String locator, {bool selected = false}) {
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

  Future<void> playPreviousLocalEpisode() => _playLocalPlaylistOffset(-1);

  int? nextAutoPlayIndex() =>
      localQueueSnapshot().nextPlayableIndex(
        skipNonMainFeature: _skipNonMainFeatureOnAutoNext(),
      );

  PlaybackQueueEntry? nextAutoPlayEntry() =>
      localQueueSnapshot().nextPlayable(
        skipNonMainFeature: _skipNonMainFeatureOnAutoNext(),
      );

  PlaybackEndState buildCompletedEndState({String message = ''}) =>
      PlaybackEndState.completed(
        queue: localQueueSnapshot(),
        skipNonMainFeature: _skipNonMainFeatureOnAutoNext(),
        message: message,
      );

  /// Manual navigation includes every entry. Completion uses the live preference.
  Future<void> playNextLocalEpisode({
    bool silent = false,
    bool respectSkipNonMainFeature = false,
  }) => _playLocalPlaylistIndex(
        respectSkipNonMainFeature ? nextAutoPlayIndex() : _queue.value.currentIndex + 1,
        silent: silent,
        automatic: respectSkipNonMainFeature,
      );

  /// Opens an entry by index while retaining the active queue across folders.
  Future<void> playLocalQueueIndex(int index) => _playLocalPlaylistIndex(index);

  Future<void> _playLocalPlaylistOffset(int delta) =>
      _playLocalPlaylistIndex(_queue.value.currentIndex + delta);

  Future<void> _playLocalPlaylistIndex(
    int? target, {bool silent = false, bool automatic = false}
  ) async {
    if (_disposed ||
        target == null ||
        target < 0 ||
        target >= _queue.value.length ||
        (target == _queue.value.currentIndex && _hasCurrentMedia(_mediaSessionGeneration))) {
      return;
    }
    if (automatic && _manualNavigationGeneration != null &&
        _manualNavigationGeneration == _mediaSessionGeneration) {
      return;
    }
    final entry = _queue.value.entries[target];
    final logical = entry.logicalEpisodeKey;
    if (logical != null && _pendingLogical == (_mediaSessionGeneration, logical)) return;
    _pendingLogical = null;
    final request = ++_navigationRequest;
    var pending = _pendingManualSwitch?.call();
    if (pending != null) {
      final generation = _mediaSessionGeneration;
      // The shell emits completion only once. Keep one navigation intent
      // through a burst of manual slot changes, preferring explicit input.
      final index = _queue.value.currentIndex;
      if (!automatic) _manualNavigationGeneration = generation;
      try {
        while (pending != null) {
          await pending;
          if (!_isCurrentMediaSession(generation) ||
              request != _navigationRequest ||
              !_hasCurrentMedia(generation)) {
            return;
          }
          pending = _pendingManualSwitch?.call();
        }
        final queue = _queue.value;
        if (queue.currentIndex != index || target >= queue.length ||
            !identical(queue.entries[target].item, entry.item) ||
            queue.entries[target].logicalEpisodeKey != entry.logicalEpisodeKey) {
          return;
        }
        if (automatic && (_playbackState.status != PlaybackStatus.completed ||
            _allowDeferredAutoNext?.call() == false ||
            target != nextAutoPlayIndex())) {
          return;
        }
      } finally {
        if (request == _navigationRequest) _manualNavigationGeneration = null;
      }
    } else {
      _manualNavigationGeneration = null;
    }
    if (_isOpeningBlocked()) return;
    final source = _sourceChapters;
    if (source != null && source.handlesNavigation) {
      await (automatic
          ? source.autoNext((index: target, item: entry.item))
          : source.select(target));
      return;
    }
    if (logical != null) {
      final generation = _mediaSessionGeneration;
      if (!automatic) _manualNavigationGeneration = generation;
      _pendingLogical = (generation, logical);
      try {
        if (isStreamRecentLocator(entry.item.locator)) onLogicalNavigation?.call();
        await _openLogicalEpisode?.call(logical, showToast: !silent, automatic: automatic);
      } finally {
        if (request == _navigationRequest) {
          _pendingLogical = null;
          _manualNavigationGeneration = null;
        }
      }
      return;
    }
    await _openMediaItem(
      entry.item,
      showToast: !silent,
      localQueue: localQueueSnapshot(),
    );
  }

  void maybePersistProgress() {
    if (_disposed || !_mediaVisible || _currentItem == null) return;
    unawaited(persistCurrentWatchProgress(force: false));
  }

  Future<void> persistCurrentWatchProgress({required bool force}) async {
    final item = _currentItem;
    if (item == null || !_currentItemIsOpen) return;
    if (_shouldPersistWatchProgress != null && !_shouldPersistWatchProgress()) {
      return;
    }
    final target = _protectedTarget;
    if (target != null) {
      if (_playbackState.position <= target && _playbackState.status != PlaybackStatus.completed) return;
      _protectedTarget = null;
    }
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastHistoryPersistAt) < const Duration(seconds: 5)) {
      return;
    }
    _lastHistoryPersistAt = now;
    final previous = historyStore.findByLocator(item.locator);
    final identity = _currentIdentity;
    if (previous != null &&
        identity != null &&
        previous.conflictsWithEpisodeMetadata(identity)) {
      return;
    }
    final itemRevision = item.metadata['localFileRevision'] ??
        (item.kind == MediaSourceKind.localFile
            ? LocalFileMediaSourceProvider.localFileRevisionFor(item.locator)
            : null);
    final itemStrong = item.metadata['strongVersionKey']?.trim();
    final partitionPrevious = historyStore.findByLocator(
      item.locator,
      fileRevision: itemRevision,
      partialHash16Mb: identity?.partialFileHash16Mb,
    );
    final position = _pendingInheritedPosition ?? _playbackState.position;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : (_pendingInheritedDuration ?? Duration.zero);
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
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
    await historyStore.upsert(
      RecentWatchEntry(
        locator: item.locator,
        displayTitle: titles?.episodeTitle.isNotEmpty == true
            ? titles!.episodeTitle
            : item.displayTitle,
        bangumiChineseTitle: titles?.seriesTitle,
        episodeKey: identity?.episodeKey ??
            partitionPrevious?.episodeKey ??
            previous?.episodeKey ??
            item.id,
        lastPosition: position,
        duration: duration,
        lastOpenedAt: now,
        lastSlot: _readPersistableSlot(),
        partialHash16Mb: identity?.partialFileHash16Mb ??
            partitionPrevious?.partialHash16Mb,
        bangumiSubjectId: identity?.series.bangumiId,
        seriesKey: identity?.series.seriesKey,
        episodeNumber: identity?.episodeNumber,
        localFileRevision: itemRevision ?? partitionPrevious?.localFileRevision,
        strongVersionKey: (itemStrong != null && itemStrong.isNotEmpty)
            ? itemStrong
            : partitionPrevious?.strongVersionKey,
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
    _queue.dispose();
  }
}
