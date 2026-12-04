import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../app/vela_player_controller.dart';
import '../media/local_file_media_source_provider.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/libmpv_thumbnail_worker.dart';

/// Owns the home cover cache, playback captures and splash prefetch.
class HomeShelfCoverCoordinator {
  HomeShelfCoverCoordinator({
    required this._readController,
    required this._readCache,
    required this._readLibmpvPath,
    required this._readContext,
    required this._isMounted,
  });

  final VelaPlayerController Function() _readController;
  final RecentThumbCache Function() _readCache;
  final String? Function() _readLibmpvPath;
  final BuildContext Function() _readContext;
  final bool Function() _isMounted;

  late final RecentThumbCache _recentThumbCache = _readCache();
  BuildContext get _context => _readContext();
  bool get _mounted => _isMounted();

  ValueListenable<Map<String, File>> get thumbnails => _homeThumbnails;

  void dispose() => _homeThumbnails.dispose();

  final _homeThumbnails = ValueNotifier<Map<String, File>>(const {});
  final _preparedThumbnails = <String, File>{};
  bool _homeCoverBackfillRunning = false;
  Future<void> _coverJobs = Future<void>.value();
  MediaItem? _coverItem;
  RecentWatchEntry? _coverEntry;
  Duration _coverPosition = Duration.zero;
  Duration? _coverDuration;
  String? _coverRequestedKey;
  bool _coverFailed = false;
  ({String normalizedLocator, MediaDisplayInfo info})? _matchedRecentTitle;

  Future<void> prepareStartupCovers(
    BuildContext splashContext, {
    required Future<void> startupSetup,
    required bool Function() splashDone,
  }) async {
    const budget = Duration(milliseconds: 450);
    final watch = Stopwatch()..start();
    final historyReady = await startupSetup
        .then((_) => true)
        .timeout(budget, onTimeout: () => false);
    if (!historyReady || !splashContext.mounted || splashDone()) return;
    final covers = await _recentThumbCache.precacheTopEntries(
      splashContext,
      _readController().homeShelf.entries,
      timeout: budget - watch.elapsed,
    );
    if (!_mounted || splashDone()) return;
    _preparedThumbnails.addAll(covers);
    _homeThumbnails.value = covers;
  }

  static String _normalizeTitleLocator(String locator) =>
      locator.trim().replaceAll('\\', '/').toLowerCase();

  MediaDisplayInfo? _resolveMatchedRecentTitle(
    VelaPlayerController ctrl,
    String locator, {
    String? episodeKey,
  }) {
    final normalized = _normalizeTitleLocator(locator);
    final info = ctrl.displayInfoListenable.value;
    final currentLocator = ctrl.currentItem?.locator;
    final isCurrentItem =
        currentLocator != null &&
        _normalizeTitleLocator(currentLocator) == normalized;

    final candidates = <String?>[
      if (episodeKey != null && episodeKey.isNotEmpty) episodeKey,
      if (isCurrentItem) ctrl.currentIdentity?.episodeKey,
      ctrl.displayIdentityKeyFor(locator),
      normalized,
    ];

    for (final key in candidates) {
      if (key == null || key.isEmpty) continue;
      final display = info[key];
      if (display != null &&
          display.source == DisplayTitleSource.bangumiMatched &&
          display.primaryTitle.trim().isNotEmpty) {
        _matchedRecentTitle = (normalizedLocator: normalized, info: display);
        return display;
      }
    }

    final cached = _matchedRecentTitle;
    if (cached != null && cached.normalizedLocator == normalized) {
      return cached.info;
    }
    return null;
  }

  void persistRecentTitle({String? locator, String? episodeKey}) {
    final ctrl = _readController();
    final targetLocator =
        locator ?? (ctrl.mediaVisible ? ctrl.currentItem?.locator : null);
    if (targetLocator == null || targetLocator.trim().isEmpty) return;
    final entry = ctrl.recentEntryForLocator(targetLocator);
    // Capture any active Bangumi match even before historyStore inserts the
    // entry so closing/switching episodes never drops a fast match.
    final matched = _resolveMatchedRecentTitle(
      ctrl,
      targetLocator,
      episodeKey: episodeKey ?? entry?.episodeKey,
    );
    if (entry == null || matched == null) return;
    if (entry.bangumiSubjectId == matched.bangumiSubjectId &&
        entry.bangumiChineseTitle == matched.primaryTitle &&
        (matched.coverUrl == null ||
            entry.bangumiCoverUrl == matched.coverUrl)) {
      return;
    }
    unawaited(
      ctrl.historyStore.updateRecentMetadata(
        targetLocator,
        expectedThumbnailSourceKey: entry.thumbnailSourceKey,
        bangumiSubjectId: matched.bangumiSubjectId,
        bangumiChineseTitle: matched.primaryTitle,
        bangumiCoverUrl: matched.coverUrl,
      ),
    );
    final updated = ctrl.recentEntryForLocator(targetLocator);
    if (updated != null && matched.coverUrl != null) {
      unawaited(_prepareBangumiCover(updated));
    }
  }

  Future<void> backfillHomeCovers() async {
    final ctrl = _readController();
    if (_homeCoverBackfillRunning || ctrl.mediaVisible) return;
    _homeCoverBackfillRunning = true;
    try {
      // Recover disk covers that missed the splash's decode deadline.
      unawaited(_prepareRecentThumbnails());
      final visibleEntries = ctrl.homeShelf.entries.take(
        RecentThumbCache.homeEntryLimit,
      );
      for (var entry in visibleEntries) {
        if (!_mounted || ctrl.mediaVisible) return;
        if (entry.bangumiCoverUrl == null) {
          final info = await ctrl.resolveRecentDisplayInfo(entry);
          if (!_mounted || ctrl.mediaVisible) return;
          if (info == null || info.coverUrl == null) continue;
          await ctrl.historyStore.updateRecentMetadata(
            entry.locator,
            expectedThumbnailSourceKey: entry.thumbnailSourceKey,
            bangumiSubjectId: info.bangumiSubjectId,
            bangumiChineseTitle: info.primaryTitle,
            bangumiCoverUrl: info.coverUrl,
          );
          if (!_mounted) return;
          final latest = ctrl.recentEntryForLocator(entry.locator);
          if (latest == null || latest.bangumiCoverUrl != info.coverUrl) {
            continue;
          }
          entry = latest;
        }
        await _prepareBangumiCover(entry);
      }
    } finally {
      _homeCoverBackfillRunning = false;
    }
  }

  Future<void> _prepareBangumiCover(RecentWatchEntry entry) async {
    final url = entry.bangumiCoverUrl;
    final key = entry.bangumiCoverKey;
    if (url == null ||
        key == null ||
        _preparedThumbnails.containsKey('bgm_$key')) {
      return;
    }
    final file = await _recentThumbCache.ensureRemoteCover(key, url);
    if (!_mounted || file == null) return;
    _rememberRecentThumbnails({'bgm_$key': file});
  }

  void _rememberRecentThumbnails(Map<String, File> covers) {
    if (covers.isEmpty) return;
    _preparedThumbnails.addAll(covers);
    while (_preparedThumbnails.length > _recentThumbCache.maxEntries * 2) {
      _preparedThumbnails.remove(_preparedThumbnails.keys.first);
    }
    if (!_readController().mediaVisible) {
      _homeThumbnails.value = Map.unmodifiable(_preparedThumbnails);
    }
  }

  void syncRecentCover({required bool wasMediaVisible}) {
    final ctrl = _readController();
    final item = ctrl.mediaVisible ? ctrl.currentItem : null;
    if (!identical(_coverItem, item)) {
      final previous = _coverEntry;
      final previousItem = _coverItem;
      if (previousItem != null) {
        persistRecentTitle(
          locator: previousItem.locator,
          episodeKey: previous?.episodeKey,
        );
      }
      if (previous != null) {
        _requestRecentCover(previous, _coverPosition, onExit: true);
      }
      if (item == null ||
          (previousItem != null &&
              _normalizeTitleLocator(previousItem.locator) !=
                  _normalizeTitleLocator(item.locator))) {
        _matchedRecentTitle = null;
      }
      _coverItem = item;
      _coverEntry = null;
      _coverDuration = null;
      _coverRequestedKey = null;
      _coverFailed = false;
      if (item == null) {
        _homeThumbnails.value = Map.unmodifiable(_preparedThumbnails);
      } else if (!wasMediaVisible) {
        unawaited(_prepareRecentThumbnails());
      }
    }
    if (item == null || item.kind != MediaSourceKind.localFile) return;

    persistRecentTitle(locator: item.locator);
    final state = ctrl.playbackState;
    if (state.currentUri != item.locator ||
        state.duration <= Duration.zero ||
        (state.status != PlaybackStatus.playing &&
            state.status != PlaybackStatus.paused &&
            state.status != PlaybackStatus.completed)) {
      return;
    }
    final entry = ctrl.recentEntryForLocator(item.locator);
    if (entry == null) return;

    // Keep a safe position for close or episode switches, when the backend may
    // already have moved on. Avoid very late frames and seek-before-EOF races.
    final safeEnd = state.duration ~/ 2;
    const coverLimit = Duration(seconds: 30);
    final limit = safeEnd < coverLimit ? safeEnd : coverLimit;
    final position = state.position > limit ? limit : state.position;
    if (_coverEntry?.partialHash16Mb != entry.partialHash16Mb) {
      _coverRequestedKey = null;
      _coverFailed = false;
    }
    _coverEntry = entry;
    _coverDuration = state.duration;
    _coverPosition =
        position == Duration.zero && safeEnd > const Duration(seconds: 1)
        ? const Duration(seconds: 1)
        : position;
    if (_coverRequestedKey == null &&
        state.isPlaying &&
        state.position > const Duration(seconds: 3)) {
      _requestRecentCover(entry, _coverPosition);
    }
  }

  Future<void> _prepareRecentThumbnails() async {
    final entries = _readController().homeShelf.entries
        .take(RecentThumbCache.homeEntryLimit)
        .where((entry) {
          final screenshot = entry.thumbnailKey;
          final cover = entry.bangumiCoverKey;
          return (screenshot != null &&
                  !_preparedThumbnails.containsKey(screenshot)) ||
              (cover != null && !_preparedThumbnails.containsKey('bgm_$cover'));
        });
    final covers = await _recentThumbCache.precacheTopEntries(
      _context,
      entries,
      timeout: null,
    );
    if (_mounted) _rememberRecentThumbnails(covers);
  }

  void _requestRecentCover(
    RecentWatchEntry entry,
    Duration position, {
    bool onExit = false,
  }) {
    final key = entry.thumbnailKey ?? entry.thumbnailSourceKey;
    if (_coverRequestedKey == key && !(onExit && _coverFailed)) return;
    _coverRequestedKey = key;
    final ctrl = _readController();
    final matchedTitle = _resolveMatchedRecentTitle(
      ctrl,
      entry.locator,
      episodeKey: entry.episodeKey,
    );
    persistRecentTitle(locator: entry.locator, episodeKey: entry.episodeKey);
    final libmpvPath = _readLibmpvPath();
    if (libmpvPath == null) return;
    final mediaDuration = _coverDuration;
    _coverJobs = _coverJobs.then((_) async {
      final file = await _recentThumbCache.store(
        key,
        (path) => LibmpvThumbnailFrameDecoder.writeRecentCoverJpeg(
          libmpvPath: libmpvPath,
          locator: entry.locator,
          position: position,
          mediaDuration: mediaDuration,
          temporaryPath: path,
        ),
      );
      if (file == null) {
        if (_coverEntry?.locator == entry.locator &&
            _coverRequestedKey == key) {
          _coverFailed = true;
        }
        return;
      }
      final currentEntry = ctrl.recentEntryForLocator(entry.locator);
      await ctrl.historyStore.updateRecentMetadata(
        entry.locator,
        expectedThumbnailSourceKey: entry.thumbnailSourceKey,
        thumbnailKey: key,
        bangumiSubjectId:
            currentEntry?.bangumiSubjectId ?? matchedTitle?.bangumiSubjectId,
        bangumiChineseTitle:
            currentEntry?.bangumiChineseTitle ?? matchedTitle?.primaryTitle,
      );
      if (!_mounted) return;
      final latest = ctrl.recentEntryForLocator(entry.locator);
      if (latest?.thumbnailKey != key) return;
      final context = _readContext();
      if (!context.mounted) return;
      final covers = await _recentThumbCache.precacheTopEntries(context, [
        latest!,
      ]);
      if (!_mounted) return;
      _rememberRecentThumbnails(covers);
    });
  }
}
