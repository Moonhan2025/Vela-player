import 'dart:async';
import 'dart:io' show File;

import 'package:flutter/foundation.dart' show ValueListenable, mapEquals;
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:vela_core/vela_core.dart';

import '../app/playback_orchestrator/index.dart';
import '../media/bangumi/index.dart';

/// Owns the home cover cache, playback captures and splash prefetch.
class HomeShelfCoverCoordinator {
  HomeShelfCoverCoordinator({
    required this._readController,
    required this._readCache,
    required this._readLibmpvPath,
    required this._readContext,
    required this._isMounted,
    DateTime Function()? clock,
    Future<int?> Function(File)? sampleAmbientTint,
  }) : _clock = clock ?? DateTime.now,
       _sampleAmbientTint = sampleAmbientTint ?? CoverTintSampler().sample;

  final VelaPlayerController Function() _readController;
  final RecentThumbCache Function() _readCache;
  final String? Function() _readLibmpvPath;
  final BuildContext Function() _readContext;
  final bool Function() _isMounted;
  final DateTime Function() _clock;
  final Future<int?> Function(File) _sampleAmbientTint;
  final _ambientTint = ValueNotifier<int?>(null);
  String? _ambientCoverPath;
  int _ambientGeneration = 0;

  late final RecentThumbCache _recentThumbCache = _readCache();
  bool get _mounted => !_disposed && _isMounted();

  ValueListenable<Map<String, File>> get thumbnails => _homeThumbnails;
  ValueListenable<int?> get ambientTintArgb => _ambientTint;

  Future<void> selectAmbientCover(File? file) async {
    if (!_mounted || file?.path == _ambientCoverPath) return;
    _ambientCoverPath = file?.path;
    final generation = ++_ambientGeneration;
    _ambientTint.value = null;
    if (file == null) return;
    final tint = await _sampleAmbientTint(file);
    if (_mounted && generation == _ambientGeneration) _ambientTint.value = tint;
  }

  void _syncAmbientCover(VelaPlayerController controller) {
    final covers = _homeThumbnails.value;
    if (!controller.mediaVisible && covers.isNotEmpty) {
      for (final entry in controller.homeShelf.entries.take(
        RecentThumbCache.homeEntryLimit,
      )) {
        final cover = covers['bgm_${entry.bangumiCoverKey}'] ??
            covers[entry.thumbnailKey];
        if (cover != null) {
          unawaited(selectAmbientCover(cover));
          return;
        }
      }
    }
    unawaited(selectAmbientCover(null));
  }

  void _publishThumbnails(Map<String, File> covers) {
    if (!mapEquals(_homeThumbnails.value, covers)) {
      _homeThumbnails.value = covers;
    }
    if (_mounted) _syncAmbientCover(_readController());
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _retryTimer?.cancel();
    _detachMetadataRevisionListener();
    _cancelInspection();
    unawaited(_drainCoverJobs());
    _detachCoverShutdown();
    _homeThumbnails.dispose();
    _ambientTint.dispose();
  }

  void onControllerChanged() {
    _retryTimer?.cancel();
    _inspectedLocators.clear();
    _detachMetadataRevisionListener();
    _cancelInspection();
    unawaited(selectAmbientCover(null));
    _coverJobGeneration++;
    _coverJobsStopped = false;
    _detachCoverShutdown();
    _coverItem = null;
    _coverEntry = null;
    _coverRequestedKey = null;
    _coverDuration = null;
    _coverFailed = false;
    _matchedRecentTitle = null;
  }

  final _homeThumbnails = ValueNotifier<Map<String, File>>(const {});
  final _preparedThumbnails = <String, File>{};
  final _diskBacked = <String, Future<bool>>{};
  Completer<void>? _homeInspection;
  Future<void>? _homeBackfill;
  final _inspectedLocators = <String>{};
  Timer? _retryTimer;

  bool _transient(String? reason) => const {
    'bangumi_search_failed',
    'bangumi_subject_unavailable',
    'bangumi_cover_download_failed',
  }.contains(reason);

  void _scheduleCoverRetry(VelaPlayerController ctrl) {
    _retryTimer?.cancel();
    if (!_mounted || ctrl.isDisposed || !identical(_readController(), ctrl) || ctrl.mediaVisible ||
        !ctrl.canInspectRecentBangumi || ctrl.openingMediaNotifier.value.isOpening) {
      return;
    }
    final now = _clock().toUtc();
    DateTime? next;
    for (final entry in ctrl.historyStore.entries) {
      if (isStreamRecentLocator(entry.locator)) continue;
      final due = entry.nextRetryAt;
      if (due == null || !due.isAfter(now) || !_transient(entry.failureReason) ||
          entry.retryCount > 2 || ctrl.historyStore.findManualBangumiBindingForEntry(entry) != null) {
        continue;
      }
      if (next == null || due.isBefore(next)) next = due;
    }
    if (next != null) {
      _retryTimer = Timer(next.difference(now), () {
        if (_mounted && identical(ctrl, _readController())) unawaited(backfillHomeCovers());
      });
    }
  }
  DateTime? _lastInspectionFinishedAt;
  Future<void>? _coverJobs;
  VelaPlayerController? _coverController;
  VelaPlayerController? _revisionController;
  int _lastHandledMetadataRevision = 0;
  int _coverJobGeneration = 0;
  bool _coverJobsStopped = false;
  bool _disposed = false;
  MediaItem? _coverItem;
  RecentWatchEntry? _coverEntry;
  Duration _coverPosition = Duration.zero;
  Duration? _coverDuration;
  String? _coverRequestedKey;
  bool _coverFailed = false;
  ({String normalizedLocator, MediaDisplayInfo info})? _matchedRecentTitle;
  Map<String, MediaDisplayInfo>? _lastSyncedDisplayInfo;
  String? _lastSyncedLocator;
  String? _lastSyncedThumbSourceKey;

  void _attachMetadataRevisionListener(VelaPlayerController ctrl) {
    if (_disposed || ctrl.isDisposed || identical(_revisionController, ctrl)) return;
    _detachMetadataRevisionListener();
    _revisionController = ctrl;
    _lastHandledMetadataRevision = ctrl.homeMetadataRevision;
    ctrl.homeMetadataRevisionListenable.addListener(_onHomeMetadataRevisionChanged);
  }

  void _detachMetadataRevisionListener() {
    final ctrl = _revisionController;
    if (ctrl != null) {
      ctrl.homeMetadataRevisionListenable.removeListener(
        _onHomeMetadataRevisionChanged,
      );
      _revisionController = null;
    }
  }

  void _onHomeMetadataRevisionChanged() {
    if (_disposed || !_mounted) return;
    final ctrl = _revisionController ?? _readController();
    if (ctrl.isDisposed || !identical(ctrl, _readController())) return;
    final currentRev = ctrl.homeMetadataRevision;
    if (currentRev == _lastHandledMetadataRevision) return;
    _lastHandledMetadataRevision = currentRev;

    final resetLocators = <String>{
      for (final e in ctrl.historyStore.entries)
        if (e.bangumiSubjectId == null &&
            e.bangumiCoverUrl == null &&
            e.failureReason == null)
          _normalizeTitleLocator(e.locator),
    };
    _inspectedLocators.removeAll(resetLocators);
    _cancelInspection();
    _publishThumbnails(Map.unmodifiable(_preparedThumbnails));
    if (!ctrl.mediaVisible && !ctrl.openingMediaNotifier.value.isOpening) {
      unawaited(backfillHomeCovers());
    }
  }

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
    if (!historyReady || !_mounted || !splashContext.mounted || splashDone()) return;
    final ctrl = _readController();
    if (ctrl.isDisposed) return;
    _attachMetadataRevisionListener(ctrl);
    final covers = await _recentThumbCache.precacheTopEntries(
      splashContext,
      ctrl.homeShelf.entries,
      timeout: budget - watch.elapsed,
    );
    if (!_mounted || ctrl.isDisposed || !identical(ctrl, _readController()) || splashDone()) return;
    _rememberRecentThumbnails(covers, publish: false);
    _publishThumbnails(covers);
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
    if (_disposed || ctrl.isDisposed) return;
    _attachMetadataRevisionListener(ctrl);
    final targetLocator =
        locator ?? (ctrl.mediaVisible ? ctrl.currentItem?.locator : null);
    if (targetLocator == null || targetLocator.trim().isEmpty ||
        isStreamRecentLocator(targetLocator)) {
      return;
    }
    final entry = ctrl.recentEntryForLocator(targetLocator);
    if (entry != null &&
        locator != null &&
        _lastSyncedLocator == locator &&
        _lastSyncedThumbSourceKey == entry.thumbnailSourceKey &&
        identical(_lastSyncedDisplayInfo, ctrl.displayInfoListenable.value)) {
      return;
    }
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
      _lastSyncedLocator = targetLocator;
      _lastSyncedThumbSourceKey = entry.thumbnailSourceKey;
      _lastSyncedDisplayInfo = ctrl.displayInfoListenable.value;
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
    if (!_mounted) return;
    final ctrl = _readController();
    if (ctrl.isDisposed) return;
    _attachMetadataRevisionListener(ctrl);
    if (ctrl.mediaVisible || ctrl.openingMediaNotifier.value.isOpening) return;
    final running = _homeBackfill;
    if (running != null) {
      if (_homeInspection?.isCompleted == true) {
        await running;
        await backfillHomeCovers();
      }
      return;
    }
    await (_homeBackfill = _backfillHomeCovers(ctrl).whenComplete(() {
      _homeBackfill = null;
      _scheduleCoverRetry(ctrl);
    }));
  }

  Future<void> _backfillHomeCovers(VelaPlayerController ctrl) async {
    final inspection = _homeInspection = Completer<void>();
    void onOpening() {
      if (ctrl.openingMediaNotifier.value.isOpening) _cancelInspection();
    }

    ctrl.openingMediaNotifier.addListener(onOpening);
    try {
      // Recover disk covers that missed the splash's decode deadline.
      unawaited(_prepareRecentThumbnails());
      final visibleEntries = ctrl.homeShelf.entries.take(
        RecentThumbCache.homeEntryLimit,
      );
      // An invalid shared ID can hide one work on the deduplicated shelf.
      // Never inspect or overwrite series with an active manual Bangumi binding.
      final recent = ctrl.canInspectRecentBangumi
          ? ctrl.historyStore.entries
              .where(
                (entry) =>
                    !isStreamRecentLocator(entry.locator) &&
                    _isSuspicious(entry) &&
                    ctrl.historyStore.findManualBangumiBindingForEntry(entry) ==
                        null,
              )
              .toList()
          : <RecentWatchEntry>[];
      recent.sort((a, b) {
        final priority = _inspectionPriority(a).compareTo(_inspectionPriority(b));
        return priority == 0 ? b.lastOpenedAt.compareTo(a.lastOpenedAt) : priority;
      });
      for (final entry in recent) {
        final due = entry.nextRetryAt;
        if (_transient(entry.failureReason) && due != null && !due.isAfter(_clock())) {
          _inspectedLocators.remove(_normalizeTitleLocator(entry.locator));
        }
      }
      for (final entry in recent) {
        if (!_canInspect(ctrl, inspection)) return;
        if (_inspectedLocators.length >= 5) break;
        final locator = _normalizeTitleLocator(entry.locator);
        if (!_isSuspicious(entry) ||
            ctrl.historyStore.findManualBangumiBindingForEntry(entry) != null ||
            _inspectedLocators.contains(locator) ||
            (entry.nextRetryAt?.isAfter(_clock()) ?? false) ||
            entry.titleClaims.isSpecialOrExtra) {
          continue;
        }
        final lastFinished = _lastInspectionFinishedAt;
        if (lastFinished != null) {
          final pause = const Duration(milliseconds: 500) -
              _clock().difference(lastFinished);
          if (pause > Duration.zero) {
            final elapsed = Completer<void>();
            final timer = Timer(pause, elapsed.complete);
            try {
              await Future.any([elapsed.future, inspection.future]);
            } finally {
              timer.cancel();
            }
          }
        }
        if (!_canInspect(ctrl, inspection)) return;
        _inspectedLocators.add(locator);
        await _inspectRecentCover(ctrl, entry, inspection);
        _lastInspectionFinishedAt = _clock();
      }
      for (final entry in visibleEntries) {
        if (!_canInspect(ctrl, inspection)) return;
        if (isStreamRecentLocator(entry.locator)) {
          await _prepareBangumiCover(entry);
          continue;
        }
        if (entry.bangumiCoverUrl != null &&
            (!_isSuspicious(entry) ||
                ctrl.historyStore.findManualBangumiBindingForEntry(entry) !=
                    null)) {
          await _prepareBangumiCover(entry);
        } else if (entry.bangumiSubjectId == null &&
            entry.bangumiCoverUrl == null &&
            ctrl.historyStore.findManualBangumiBindingForEntry(entry) == null) {
          final poster = await ctrl.workspaceLibrary.thumbCache.matchedPoster(
            entry, online: true,
            allowCatalog: ctrl.canInspectRecentBangumi &&
                ctrl.historyStore.findByLocator(entry.locator)?.failureReason == 'bangumi_search_failed',
          );
          final now = ctrl.historyStore.findByLocator(entry.locator);
          if (poster != null && _canInspect(ctrl, inspection) && now != null &&
              now.thumbnailSourceKey == entry.thumbnailSourceKey &&
              now.rejectedBangumiSubjectId == null &&
              now.bangumiCoverUrl == null && now.bangumiSubjectId == null &&
              ctrl.historyStore.findManualBangumiBindingForEntry(now) == null) {
            _rememberRecentThumbnails({'hint_${entry.thumbnailSourceKey}': poster});
          }
        }
      }
    } finally {
      ctrl.openingMediaNotifier.removeListener(onOpening);
      _cancelInspection();
      _homeInspection = null;
    }
  }

  bool _isSuspicious(RecentWatchEntry entry) =>
      entry.bangumiCoverUrl == null ||
      BangumiTitleMatcher.isMergedTitle(entry.bangumiChineseTitle ?? '') ||
      (entry.failureReason != null && !_onlyPosterFailed(entry));

  bool _onlyPosterFailed(RecentWatchEntry entry) =>
      entry.bangumiSubjectId != null && entry.bangumiCoverUrl != null &&
      entry.failureReason == 'bangumi_cover_download_failed';

  int _inspectionPriority(RecentWatchEntry entry) {
    if (entry.bangumiSubjectId != null ||
        BangumiTitleMatcher.isMergedTitle(entry.bangumiChineseTitle ?? '')) {
      return 0;
    }
    return entry.thumbnailKey == null ? 1 : 2;
  }

  bool _canInspect(VelaPlayerController ctrl, Completer<void> inspection) =>
      !inspection.isCompleted && _mounted && identical(ctrl, _readController()) &&
      !ctrl.isDisposed && !ctrl.mediaVisible && !ctrl.openingMediaNotifier.value.isOpening;

  void _cancelInspection() {
    final inspection = _homeInspection;
    if (inspection != null && !inspection.isCompleted) inspection.complete();
  }

  Future<void> _inspectRecentCover(
    VelaPlayerController ctrl,
    RecentWatchEntry entry,
    Completer<void> inspection,
  ) async {
    final store = ctrl.historyStore;
    if (store.findManualBangumiBindingForEntry(entry) != null) return;
    final oldId = entry.bangumiSubjectId;
    final merged = BangumiTitleMatcher.isMergedTitle(entry.bangumiChineseTitle ?? '');
    final lookup = oldId == null || merged
        ? null
        : await ctrl.lookupRecentBangumiSubject(
            oldId,
            abortTrigger: inspection.future,
          );
    if (!_canInspect(ctrl, inspection) ||
        store.findManualBangumiBindingForEntry(entry) != null) {
      return;
    }
    final subject = lookup?.subject;
    final claims = MediaTitleSanitizer.parseFilename(entry.locator);
    final mismatched = subject != null &&
        BangumiTitleMatcher.scoreCandidate(
          cleanQuery: claims.cleanSeriesTitle,
          candidate: subject,
          querySeasonNumber: claims.seasonNumber,
        ) < BangumiTitleMatcher.defaultConfidenceThreshold;
    if (merged || lookup?.invalid == true || mismatched) {
      final cleared = await store.updateRecentBangumi(
        entry,
        retryCount: entry.retryCount,
        rejectedSubjectId: oldId ?? entry.rejectedBangumiSubjectId,
      );
      if (cleared == null || !_canInspect(ctrl, inspection)) return;
      entry = cleared;
      _publishThumbnails(Map.unmodifiable(_preparedThumbnails));
    } else if (lookup?.failureReason case final reason?) {
      await _recordInspectionFailure(store, entry, reason);
      return;
    }

    int? id;
    String? title;
    String? coverUrl;
    String? matchFailure;
    if (!mismatched && subject?.coverUrl != null) {
      id = subject!.id;
      title = subject.nameCn;
      coverUrl = subject.coverUrl;
    } else {
      final info = await ctrl.resolveRecentDisplayInfo(
        entry,
        coverInspection: inspection,
      );
      if (!_canInspect(ctrl, inspection) ||
          store.findManualBangumiBindingForEntry(entry) != null ||
          info == null ||
          info.source == DisplayTitleSource.manualOverride) {
        return;
      }
      id = info.bangumiSubjectId;
      title = info.primaryTitle;
      coverUrl = info.coverUrl;
      matchFailure = info.failureReason;
    }
    if (id == null || coverUrl == null) {
      await _recordInspectionFailure(
        store,
        entry,
        matchFailure ?? 'bangumi_cover_missing',
      );
      return;
    }

    // A valid subject survives a later image request failure. The cover is
    // shown only after the cache has a usable file.
    final bound = await store.updateRecentBangumi(
      entry,
      subjectId: id,
      chineseTitle: title,
      coverUrl: coverUrl,
      failureReason: entry.failureReason,
      nextRetryAt: entry.nextRetryAt,
      retryCount: entry.retryCount,
      rejectedSubjectId: entry.rejectedBangumiSubjectId,
    );
    if (bound == null || !_canInspect(ctrl, inspection)) return;
    _publishThumbnails(Map.unmodifiable(_preparedThumbnails));

    final key = deriveThumbnailCacheKey(coverUrl);
    final prepared = await _validPreparedThumbnail('bgm_$key');
    if (!_canInspect(ctrl, inspection)) return;
    final file = prepared ??
        await _recentThumbCache.ensureRemoteCover(key, coverUrl);
    if (!_canInspect(ctrl, inspection) ||
        store.findManualBangumiBindingForEntry(bound) != null) {
      return;
    }
    if (file == null) {
      await _recordInspectionFailure(store, bound, 'bangumi_cover_download_failed');
      return;
    }
    final updated = await store.updateRecentBangumi(
      bound,
      subjectId: id,
      chineseTitle: title,
      coverUrl: coverUrl,
      rejectedSubjectId: entry.rejectedBangumiSubjectId,
    );
    if (updated != null && _canInspect(ctrl, inspection)) {
      _rememberRecentThumbnails({'bgm_$key': file});
    }
  }

  Future<void> _recordInspectionFailure(
    LocalWatchHistoryStore store,
    RecentWatchEntry entry,
    String reason,
  ) async {
    if (store.findManualBangumiBindingForEntry(entry) != null) return;
    final delays = _transient(reason)
        ? const [Duration(seconds: 30), Duration(minutes: 2), Duration(hours: 1)]
        : const [Duration(hours: 1), Duration(hours: 6), Duration(hours: 24)];
    final attempt = (entry.retryCount + 1).clamp(1, delays.length);
    await store.updateRecentBangumi(
      entry,
      subjectId: entry.bangumiSubjectId,
      chineseTitle: entry.bangumiChineseTitle,
      coverUrl: entry.bangumiCoverUrl,
      failureReason: reason,
      nextRetryAt: _clock().toUtc().add(delays[attempt - 1]),
      retryCount: attempt,
      rejectedSubjectId: entry.rejectedBangumiSubjectId,
    );
  }

  Future<File?> _validPreparedThumbnail(String key) async {
    final file = _preparedThumbnails[key];
    if (file == null) return null;
    final original = _diskBacked[key]!;
    if (await original && !await file.exists()) {
      if (!_mounted || !identical(original, _diskBacked[key])) {
        return _preparedThumbnails[key];
      }
      _preparedThumbnails.remove(key);
      _diskBacked.remove(key);
      return null;
    }
    return _preparedThumbnails[key];
  }

  Future<void> _prepareBangumiCover(RecentWatchEntry entry) async {
    final url = entry.bangumiCoverUrl;
    final key = entry.bangumiCoverKey;
    if (url == null || key == null) return;
    final generation = _coverJobGeneration;
    bool active() => _mounted && generation == _coverJobGeneration;
    if (await _validPreparedThumbnail('bgm_$key') != null || !active()) return;
    final file = await _recentThumbCache.ensureRemoteCover(key, url);
    if (!active() || file == null) return;
    if (!isStreamRecentLocator(entry.locator) && _onlyPosterFailed(entry)) {
      final saved = await _readController().historyStore.updateRecentBangumi(
        entry,
        subjectId: entry.bangumiSubjectId,
        chineseTitle: entry.bangumiChineseTitle,
        coverUrl: url,
        rejectedSubjectId: entry.rejectedBangumiSubjectId,
      );
      if (!active() || saved == null) return;
    }
    _rememberRecentThumbnails({'bgm_$key': file});
  }

  void _rememberRecentThumbnails(
    Map<String, File> covers, {
    bool publish = true,
  }) {
    if (covers.isEmpty) return;
    for (final entry in covers.entries) {
      _preparedThumbnails[entry.key] = entry.value;
      _diskBacked[entry.key] = entry.value.exists();
    }
    while (_preparedThumbnails.length > _recentThumbCache.maxEntries * 2) {
      final oldestKey = _preparedThumbnails.keys.first;
      _preparedThumbnails.remove(oldestKey);
      _diskBacked.remove(oldestKey);
    }
    if (publish && !_readController().mediaVisible) {
      _publishThumbnails(Map.unmodifiable(_preparedThumbnails));
    }
  }

  void _deferAfterFirstFrame(VoidCallback action) {
    final generation = _coverJobGeneration;
    void runIfActive() {
      if (_disposed || !_mounted || generation != _coverJobGeneration) return;
      action();
    }

    try {
      final scheduler = SchedulerBinding.instance;
      scheduler.addPostFrameCallback((_) => runIfActive());
      if (scheduler.schedulerPhase == SchedulerPhase.idle &&
          !scheduler.hasScheduledFrame) {
        scheduler.scheduleFrame();
      }
    } on AssertionError {
      Timer.run(runIfActive);
    }
  }

  void syncRecentCover({required bool wasMediaVisible}) {
    final ctrl = _readController();
    if (_disposed || ctrl.isDisposed) return;
    _attachMetadataRevisionListener(ctrl);
    if (ctrl.homeMetadataRevision != _lastHandledMetadataRevision) {
      _onHomeMetadataRevisionChanged();
    }
    if (_coverController != null && !identical(_coverController, ctrl)) {
      onControllerChanged();
    }
    if (ctrl.mediaVisible) _cancelInspection();
    final item = ctrl.mediaVisible ? ctrl.currentItem : null;
    final enteringPlayback = !wasMediaVisible && item != null;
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
        _publishThumbnails(Map.unmodifiable(_preparedThumbnails));
      } else if (!wasMediaVisible) {
        _deferAfterFirstFrame(() => unawaited(_prepareRecentThumbnails()));
      }
    }
    if (!ctrl.mediaVisible) {
      _syncAmbientCover(ctrl);
    } else if (!wasMediaVisible) {
      _deferAfterFirstFrame(() {
        if (identical(ctrl, _readController()) && ctrl.mediaVisible) {
          _syncAmbientCover(ctrl);
        }
      });
    }
    if (item == null || item.kind != MediaSourceKind.localFile) return;

    if (enteringPlayback) {
      _deferAfterFirstFrame(() {
        if (identical(ctrl, _readController()) &&
            identical(ctrl.currentItem, item)) {
          persistRecentTitle(locator: item.locator);
        }
      });
    } else {
      persistRecentTitle(locator: item.locator);
    }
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
    final generation = _coverJobGeneration;
    final entries = _readController().homeShelf.entries;
    final pending = <RecentWatchEntry>[];
    for (final entry in entries.take(RecentThumbCache.homeEntryLimit)) {
      final shot = entry.thumbnailKey;
      final cover = entry.bangumiCoverKey;
      if ((shot != null && await _validPreparedThumbnail(shot) == null) ||
          (cover != null && await _validPreparedThumbnail('bgm_$cover') == null)) {
        pending.add(entry);
      }
      if (!_mounted || generation != _coverJobGeneration) return;
    }
    if (pending.isEmpty) return;
    final covers = await _recentThumbCache.precacheTopEntries(
      _readContext(), pending, timeout: null,
    );
    if (_mounted && generation == _coverJobGeneration) _rememberRecentThumbnails(covers);
  }

  void _requestRecentCover(
    RecentWatchEntry entry,
    Duration position, {
    bool onExit = false,
  }) {
    if (_disposed || _coverJobsStopped) return;
    final key = entry.thumbnailKey ?? entry.thumbnailSourceKey;
    if (_coverRequestedKey == key && !(onExit && _coverFailed)) return;
    _coverRequestedKey = key;
    final ctrl = _readController();
    persistRecentTitle(locator: entry.locator, episodeKey: entry.episodeKey);
    final libmpvPath = _readLibmpvPath();
    if (libmpvPath == null) return;
    _coverController = ctrl;
    ctrl.drainHomeCoverJobsBeforeShutdown = _drainCoverJobs;
    final generation = _coverJobGeneration;
    bool isCurrent() => !_disposed && !ctrl.isDisposed &&
        generation == _coverJobGeneration &&
        identical(ctrl, _readController());
    final mediaDuration = _coverDuration;
    Future<void> capture() async {
      if (!isCurrent()) return;
      final file = await _recentThumbCache.store(key, (path) {
        if (!isCurrent()) return Future<bool>.value(false);
        return captureRecentCover(
          libmpvPath: libmpvPath,
          locator: entry.locator,
          position: position,
          mediaDuration: mediaDuration,
          temporaryPath: path,
        );
      });
      if (!isCurrent()) return;
      if (file == null) {
        if (_coverEntry?.locator == entry.locator &&
            _coverRequestedKey == key) {
          _coverFailed = true;
        }
        return;
      }
      await ctrl.historyStore.updateRecentMetadata(
        entry.locator,
        expectedThumbnailSourceKey: entry.thumbnailSourceKey,
        thumbnailKey: key,
      );
      if (!isCurrent() || !_mounted) return;
      final latest = ctrl.recentEntryForLocator(entry.locator);
      if (latest?.thumbnailKey != key) return;
      final context = _readContext();
      if (!context.mounted) return;
      final covers = await _recentThumbCache.precacheTopEntries(context, [
        latest!,
      ]);
      if (!isCurrent() || !_mounted) return;
      _rememberRecentThumbnails(covers);
    }

    final job = (_coverJobs ?? Future<void>.value()).then((_) => capture());
    final settled = job.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _coverJobs = settled;
    unawaited(settled.then((_) {
      if (identical(_coverJobs, settled)) _coverJobs = null;
    }));
  }

  Future<void> _drainCoverJobs() async {
    _coverJobsStopped = true;
    _coverJobGeneration++;
    // An active native call must reach the decoder's finally block. Queued
    // jobs and callbacks from the invalidated generation do no further work.
    await _coverJobs;
  }

  void _detachCoverShutdown() {
    final controller = _coverController;
    if (controller?.drainHomeCoverJobsBeforeShutdown == _drainCoverJobs) {
      controller?.drainHomeCoverJobsBeforeShutdown = null;
    }
    _coverController = null;
  }
}
