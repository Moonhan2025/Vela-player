import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';
import '../startup/dropped_folder_scanner.dart';
import 'home_shelf_coordinator.dart';

/// Owns the local episode queue and the watch history for the playback session.
class PlaybackQueueCoordinator {
  PlaybackQueueCoordinator({
    required this.historyStore,
    required this._mediaProvider,
    required this._readSession,
    required Future<void> Function(
      MediaItem item, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}
    ) openMedia,
    required this._isOpeningBlocked,
    required this._hasCurrentMedia,
    required this._attachDroppedFiles,
    required this._writeIdentity,
    required this._onConfirmedIdentity,
    required this._autoResume,
    required this._seekToInheritedPosition,
    required this._restoreInheritedSlot,
    required this._readPersistableSlot,
    required this._onChanged,
    bool Function()? skipNonMainFeatureOnAutoNext,
  }) : _openMediaItem = openMedia,
       _skipNonMainFeatureOnAutoNext = skipNonMainFeatureOnAutoNext ?? (() => true);

  final LocalWatchHistoryStore historyStore;
  final MediaSourceProvider _mediaProvider;
  final ({
    int generation, MediaItem? item, MediaEpisodeIdentity? identity,
    PlaybackState playback, bool visible, bool open,
  }) Function() _readSession;
  final Future<void> Function(
    MediaItem item, {bool showToast, RecentWatchEntry? recent, PlaybackQueue? localQueue}
  ) _openMediaItem;
  final bool Function() _isOpeningBlocked;
  final bool Function(int) _hasCurrentMedia;
  final Future<void> Function(List<String>, List<String>, List<String>, int)
      _attachDroppedFiles;
  final void Function(MediaEpisodeIdentity) _writeIdentity;
  final void Function(MediaEpisodeIdentity) _onConfirmedIdentity;
  final bool Function() _autoResume;
  final Future<void> Function(Duration) _seekToInheritedPosition;
  final Future<void> Function(RecentWatchEntry, int) _restoreInheritedSlot;
  final int Function() _readPersistableSlot;
  final VoidCallback _onChanged;
  final bool Function() _skipNonMainFeatureOnAutoNext;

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
  List<String> _localPlaylist = const [];
  int _localPlaylistIndex = -1;
  Future<void>? _localDropTail;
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
  int? _confirmedBangumiId;
  Duration? _pendingInheritedPosition;
  Duration? _pendingInheritedDuration;

  void resetInheritance({bool hadDirectHistory = true}) {
    _manualSeekSinceOpen = false;
    _openedWithoutDirectHistory = !hadDirectHistory;
    _exactInheritanceHit = false;
    _bangumiInheritanceTried = false;
    _confirmedBangumiId = null;
  }

  void clearPendingInheritance() {
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
  }

  void markManualSeek() => _manualSeekSinceOpen = true;

  void clearQueue() {
    _localPlaylist = const [];
    _localPlaylistIndex = -1;
    _queue.value = const PlaybackQueue.empty();
  }

  bool get hasPreviousLocalEpisode => _localPlaylistIndex > 0;
  bool get hasNextLocalEpisode =>
      _localPlaylistIndex >= 0 &&
      _localPlaylistIndex < _localPlaylist.length - 1;
  String? get previousLocalEpisodeTitle => hasPreviousLocalEpisode
      ? p.basenameWithoutExtension(_localPlaylist[_localPlaylistIndex - 1])
      : null;
  String? get nextLocalEpisodeTitle => hasNextLocalEpisode
      ? p.basenameWithoutExtension(_localPlaylist[_localPlaylistIndex + 1])
      : null;

  /// Snapshot shared by the drawer and playback navigation.
  PlaybackQueue localQueueSnapshot() {
    if (_localPlaylist.isEmpty) {
      return const PlaybackQueue.empty();
    }
    final entries = <PlaybackQueueEntry>[
      for (final path in _localPlaylist) _localQueueEntry(path),
    ];
    final index = _localPlaylistIndex >= 0 &&
            _localPlaylistIndex < entries.length
        ? _localPlaylistIndex
        : -1;
    return PlaybackQueue(entries: entries, currentIndex: index);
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
      final selection = needsExpansion ? await expandDroppedPaths(paths) : null;
      if (_disposed) return;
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
      videos.sort(compareLocalDropPaths);
      final first = videos.first;
      final existing = localQueueSnapshot();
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
          setLocalPlaylist(queue.entries.map((entry) => entry.localPath!), current);
          _onChanged();
        }
      } else {
        final pending = _openMediaItem(_localPlaybackItem(first), localQueue: queue);
        final openedGeneration = _mediaSessionGeneration;
        await pending;
        // A busy controller can decline the video open without changing media.
        if (openedGeneration == generation) return;
        generation = openedGeneration;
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

  Future<void> _openRecentEntry(RecentWatchEntry entry) =>
      _openMediaItem(_localPlaybackItem(entry.locator, recent: entry), recent: entry);

  Future<void> removeRecentEntry(String locator) => homeShelf.remove(locator);

  Future<void> inheritExactIdentityEvidence(
    MediaItem item,
    MediaEpisodeIdentity? identity,
    int generation, {
    MediaEpisodeMatchTier? requiredTier,
  }) async {
    if (identity == null || _manualSeekSinceOpen) return;
    final match = historyStore.findExactIdentityInheritance(
      identity,
      excludeLocator: item.locator,
    );
    if (match == null ||
        (requiredTier != null && match.tier != requiredTier) ||
        !_isCurrentMediaSession(generation)) {
      return;
    }
    final entry = match.entry;
    _exactInheritanceHit = true;
    _writeIdentity(_identityWithEvidence(identity, entry));

    if (!_autoResume()) return;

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

  /// Confirmed evidence from the inherited record fills the gaps; guessed
  /// fields are never synthesized here.
  static MediaEpisodeIdentity _identityWithEvidence(
    MediaEpisodeIdentity identity,
    RecentWatchEntry source,
  ) {
    final seriesKey = identity.series.seriesKey ?? source.seriesKey;
    final episodeNumber = identity.episodeNumber ?? source.episodeNumber;
    final bangumiId = identity.series.bangumiId ?? source.bangumiSubjectId;
    if (seriesKey == identity.series.seriesKey &&
        episodeNumber == identity.episodeNumber &&
        bangumiId == identity.series.bangumiId) {
      return identity;
    }
    return MediaEpisodeIdentity(
      episodeKey: identity.episodeKey,
      series: MediaIdentity(
        canonicalId: identity.series.canonicalId,
        title: identity.series.title,
        bangumiId: bangumiId,
        seriesKey: seriesKey,
        tmdbId: identity.series.tmdbId,
        dandanAnimeId: identity.series.dandanAnimeId,
        coverUri: identity.series.coverUri,
      ),
      episodeIndex: episodeNumber ?? identity.episodeIndex,
      episodeNumber: episodeNumber,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
  }

  static MediaEpisodeIdentity identityWithBangumiId(
    MediaEpisodeIdentity identity,
    int bangumiId,
  ) {
    if (identity.series.bangumiId == bangumiId) return identity;
    return MediaEpisodeIdentity(
      episodeKey: identity.episodeKey,
      series: MediaIdentity(
        canonicalId: identity.series.canonicalId,
        title: identity.series.title,
        bangumiId: bangumiId,
        seriesKey: identity.series.seriesKey,
        tmdbId: identity.series.tmdbId,
        dandanAnimeId: identity.series.dandanAnimeId,
        coverUri: identity.series.coverUri,
      ),
      episodeIndex: identity.episodeIndex,
      episodeNumber: identity.episodeNumber,
      episodeTitle: identity.episodeTitle,
      dandanEpisodeId: identity.dandanEpisodeId,
      partialFileHash16Mb: identity.partialFileHash16Mb,
    );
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
    final currentKey = localQueuePathKey(currentPath);
    final entries = paths.toList(growable: false);
    _localPlaylistIndex = entries.indexWhere(
      (path) => localQueuePathKey(path) == currentKey,
    );
    _localPlaylist = _localPlaylistIndex < 0 ? const <String>[] : entries;
    _queue.value = localQueueSnapshot();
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
        respectSkipNonMainFeature ? nextAutoPlayIndex() : _localPlaylistIndex + 1,
        silent: silent,
      );

  /// Opens an entry by index while retaining the active queue across folders.
  Future<void> playLocalQueueIndex(int index) async {
    if (_isOpeningBlocked() ||
        index < 0 ||
        index >= _localPlaylist.length ||
        index == _localPlaylistIndex) {
      return;
    }
    await _openMediaItem(
      _localPlaybackItem(_localPlaylist[index]),
      localQueue: localQueueSnapshot(),
    );
  }

  Future<void> _playLocalPlaylistOffset(int delta) =>
      _playLocalPlaylistIndex(_localPlaylistIndex + delta);

  Future<void> _playLocalPlaylistIndex(int? target, {bool silent = false}) async {
    if (_isOpeningBlocked() ||
        target == null ||
        target < 0 ||
        target >= _localPlaylist.length) {
      return;
    }
    await _openMediaItem(
      _localPlaybackItem(_localPlaylist[target]),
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
    final now = DateTime.now();
    if (!force &&
        now.difference(_lastHistoryPersistAt) < const Duration(seconds: 5)) {
      return;
    }
    _lastHistoryPersistAt = now;
    final previous = historyStore.findByLocator(item.locator);
    final identity = _currentIdentity;
    final position = _pendingInheritedPosition ?? _playbackState.position;
    final duration = _playbackState.duration > Duration.zero
        ? _playbackState.duration
        : (_pendingInheritedDuration ?? Duration.zero);
    _pendingInheritedPosition = null;
    _pendingInheritedDuration = null;
    await historyStore.upsert(
      RecentWatchEntry(
        locator: item.locator,
        displayTitle: item.displayTitle,
        episodeKey: identity?.episodeKey ?? previous?.episodeKey ?? item.id,
        lastPosition: position,
        duration: duration,
        lastOpenedAt: now,
        lastSlot: _readPersistableSlot(),
        partialHash16Mb: identity?.partialFileHash16Mb ??
            previous?.partialHash16Mb,
        bangumiSubjectId: identity?.series.bangumiId,
        seriesKey: identity?.series.seriesKey,
        episodeNumber: identity?.episodeNumber,
      ),
    );
    if (_disposed) return;
    final key = localQueuePathKey(item.locator);
    final entry = _queue.value.entries
        .where((entry) => localQueuePathKey(entry.localPath!) == key)
        .firstOrNull;
    if (entry != null && entry.duration != historyStore.findByLocator(item.locator)?.duration) {
      _queue.value = localQueueSnapshot();
    }
  }

  /// Merges a confirmed Bangumi subject into the live identity, backfills the
  /// persisted evidence, and retries Tier 2 inheritance once for a file that
  /// opened without direct history or an earlier exact match.
  void confirmBangumiIdentity(int bangumiId) {
    if (_disposed || bangumiId <= 0) return;
    final item = _currentItem;
    final identity = _currentIdentity;
    if (item == null || identity == null) return;
    if (_confirmedBangumiId == bangumiId &&
        identity.series.bangumiId == bangumiId) {
      return;
    }
    _confirmedBangumiId = bangumiId;
    final merged = identityWithBangumiId(identity, bangumiId);
    _writeIdentity(merged);

    if (historyStore.findByLocator(item.locator) != null) {
      unawaited(
        historyStore.updateRecentMetadata(
          item.locator,
          bangumiSubjectId: bangumiId,
          seriesKey: merged.series.seriesKey,
          episodeNumber: merged.episodeNumber,
        ),
      );
    }

    _onConfirmedIdentity(merged);

    if (_currentItemIsOpen &&
        _openedWithoutDirectHistory &&
        !_exactInheritanceHit &&
        !_manualSeekSinceOpen &&
        !_bangumiInheritanceTried) {
      _bangumiInheritanceTried = true;
      final generation = _mediaSessionGeneration;
      unawaited(() async {
        await inheritExactIdentityEvidence(
          item,
          merged,
          generation,
          requiredTier: MediaEpisodeMatchTier.bangumiEpisode,
        );
        if (_isCurrentMediaSession(generation)) {
          await persistCurrentWatchProgress(force: true);
        }
      }());
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _localDropTail = null;
    _queue.dispose();
  }
}
