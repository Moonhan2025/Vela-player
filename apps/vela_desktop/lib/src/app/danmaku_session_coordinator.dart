import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmu_search_terms.dart';
import '../danmaku/danmu_search_service.dart';
import '../danmaku/danmu_match_service.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/local_file_media_source_provider.dart';
import '../startup/startup_timing.dart';
import '../ui/vela_toast.dart';
import 'display_info_coordinator.dart';

enum _PreloadStatus {
  success,
  noMatch,
  startupFailed,
  insufficientBudget,
  cancelled,
}

typedef _StreamPool = ({
  _PreloadStatus status,
  DanmakuEpisodeBinding? bound,
  DanmuMatchFetchResult? result,
});

/// Counts visible comments after filtering and deduplication. A failed refresh
/// never claims that the old pool is current.
typedef DanmakuRefreshResult = ({
  DateTime? lastUpdatedAt,
  int addedEffectiveCount,
  bool isLatest,
  bool failed,
  bool usedFallback,
});

/// Owns danmaku loading, presentation settings and bindings for the active media.
///
/// A sidecar's `bangumiId` can be its own `animeId`. Keep it in sidecar
/// requests and bindings, never use it as a Bangumi subject ID.
class DanmakuSessionCoordinator {
  DanmakuSessionCoordinator({
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this._readSession,
    required MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) readDisplayInfo,
    required this._readInterpolatedPosition,
    required this._seekTo,
    required this._publishToast,
    this._publishActionToast,
    this._rememberMatchedPoster,
    this._cachedSubjectYear,
    required this._onChanged,
    required bool persistToDisk,
    this._readSeriesPreference,
    DanmakuBindingCacheStore? bindingCache,
    DanmakuAutoLoadCoordinator? autoLoad,
    DanmakuBlockRuleStore? blockRuleStore,
    DateTime Function()? clock,
  }) : _displayInfoForItem = readDisplayInfo,
       _danmakuBindingCache = bindingCache ?? InMemoryDanmakuBindingCacheStore(),
       _clock = clock ?? DateTime.now {
    final pipeline = danmakuPipeline;
    _danmakuBlockRuleStore = blockRuleStore ??
        (pipeline is VelaDanmakuPipeline ? pipeline.blockRuleStore : null) ??
        DanmakuBlockRuleStore(persistToDisk: persistToDisk);
    _danmakuAutoLoad = autoLoad ??
        DanmakuAutoLoadCoordinator(bindingCache: _danmakuBindingCache);
    if (pipeline is VelaDanmakuPipeline) {
      _offlineArchiveMaxBytes = pipeline.offlineArchiveMaxBytes;
      _refreshBurstPeaks();
      pipeline.timelineChanges.addListener(_refreshBurstPeaks);
    }
  }

  final int? Function(int)? _cachedSubjectYear;
  final DanmakuPipeline danmakuPipeline;
  final MediaSourceProvider mediaProvider;
  final Future<SeriesPreference?> Function(String)? _readSeriesPreference;
  final ({
    int generation, MediaItem? item, MediaEpisodeIdentity? identity,
    PlaybackState playback, bool visible,
  }) Function() _readSession;
  final MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) _displayInfoForItem;
  final Duration Function() _readInterpolatedPosition;
  final Future<void> Function(Duration) _seekTo;
  final void Function(String, {String? subtitle, VelaToastKind kind}) _publishToast;
  final void Function(
    String, {
    String? subtitle,
    VelaToastKind kind,
    required String actionLabel,
    required VoidCallback onAction,
  })? _publishActionToast;
  final void Function(MediaItem, String)? _rememberMatchedPoster;
  final VoidCallback _onChanged;
  final DateTime Function() _clock;

  int get mediaGeneration => _mediaSessionGeneration;
  int get _mediaSessionGeneration => _readSession().generation;
  MediaItem? get _currentItem => _readSession().item;
  MediaEpisodeIdentity? get _currentIdentity => _readSession().identity;
  PlaybackState get _playbackState => _readSession().playback;
  bool get _mediaVisible => _readSession().visible;

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && generation == _mediaSessionGeneration;

  /// Two-phase (local 2.5 s / remote 18 s) progressive danmaku loader with
  /// episode-generation fencing and a `(MediaIdentity, episodeKey)` binding
  /// cache fast path.
  late final DanmakuAutoLoadCoordinator _danmakuAutoLoad;

  /// `(MediaIdentity, episodeKey)` bindings, hot path for already-resolved
  /// episodes. Disk-backed in production, in-memory in tests.
  final DanmakuBindingCacheStore _danmakuBindingCache;

  late final DanmakuBlockRuleStore _danmakuBlockRuleStore;
  final _burstPeaks = ValueNotifier<List<DanmakuBurstPeak>>(const []);
  int? _closingBurstGeneration;

  List<DanmakuSourceInfo> _danmakuSources = const <DanmakuSourceInfo>[];
  List<DanmakuDensityBucket> _densityBuckets = const <DanmakuDensityBucket>[];

  bool _danmakuVisible = true;
  bool _globalDanmakuVisible = true;
  int _globalDanmakuOffsetMs = 0;
  bool? _seriesDanmakuEnabled;
  int? _seriesDanmakuOffsetMs;
  DanmakuFilterConfig? _seriesDanmakuFilter;
  final Map<String, int> _sourceAdjustmentsMs = <String, int>{};
  final Set<String> _appliedExplicitOffsetSources = <String>{};
  final Map<String, int> _lastWrittenOffsetMs = <String, int>{};
  bool _syncingSourceOffsets = false;
  int? _offsetSessionGeneration;
  String? _offsetIdentityKey;
  DanmakuPresentationStyle _danmakuStyle = defaultDanmakuPresentationStyle;
  DanmakuPresentationExtension _presentationExtension =
      DanmakuPresentationExtension.defaults;
  int _offlineArchiveMaxBytes = kDefaultOfflineArchiveMaxBytes;
  DanmakuFilterConfig _globalDanmakuFilter = DanmakuFilterConfig.defaults;
  DanmakuFilterConfig _fallbackDanmakuFilter = DanmakuFilterConfig.defaults;
  final _danmakuSettingsChanges = ValueNotifier<int>(0);
  Future<void>? _danmakuPreferencesLoad;

  int _danmakuSearchPromptVersion = 0;
  String _suggestedSearchKeyword = '';
  bool _lastSearchPromptAuto = false;
  bool _localDanmakuHintShown = false;
  bool _danmakuLoadStartedForCurrentItem = false;
  int _danmakuBangumiRetryGeneration = -1;
  int? _rateLimitedGeneration;
  ({int load, int binding})? _supplementAttempt;
  bool _supplementPending = false;
  void Function(Duration)? _recheckSupplement;

  Future<void>? _pendingDanmakuLoad;
  Completer<void>? _loadCancelled;
  StreamSubscription<List<DanmakuSourceInfo>>? _sourcesSubscription;
  bool _disposed = false;

  void attach() {
    final bindingCache = _danmakuBindingCache;
    if (bindingCache is DiskDanmakuBindingStore) bindingCache.warmUp();
    _sourcesSubscription ??= danmakuPipeline.sourcesStream.listen((sources) {
      if (_disposed) return;
      _danmakuSources = sources;
      final pipeline = danmakuPipeline;
      if (pipeline is VelaDanmakuPipeline) {
        _densityBuckets = pipeline.currentDensityBuckets;
      }
      if (!_syncingSourceOffsets) {
        unawaited(_syncAllSourceOffsets());
      }
      _danmakuSettingsChanges.value++;
      _onChanged();
    });
  }

  Future<void> loadPreferences() =>
      _danmakuPreferencesLoad ??= _loadDanmakuPreferences();

  /// Keep a single load barrier while replacing memoized profile data.
  Future<void> reloadAfterProfileImport() async {
    await _danmakuPreferencesLoad;
    if (_disposed) return;
    await (_danmakuPreferencesLoad = _reloadImportedPreferences());
  }

  Future<void> _reloadImportedPreferences() async {
    final bindings = _danmakuBindingCache;
    if (bindings is DiskDanmakuBindingStore) await bindings.reload();
    if (_disposed) return;
    await _danmakuBlockRuleStore.reload();
    if (_disposed) return;
    _lastWrittenOffsetMs.clear();
    await _loadDanmakuPreferences(replaceSourceStates: true);
    if (_disposed) return;
    _danmakuSettingsChanges.value++;
    _onChanged();
  }

  Completer<int> _firstMeasured = Completer<int>();
  bool _retriedFeature = false;

  int? _measurementGeneration;
  int _measuredSeconds = 0;

  void _resetMeasurement(int generation) {
    _measurementGeneration = generation;
    _measuredSeconds = 0;
    if (!_firstMeasured.isCompleted) _firstMeasured.complete(0);
    _firstMeasured = Completer<int>();
    _retriedFeature = false;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.recordSessionDuration(Duration.zero);
  }

  void onMediaOpening([int? generation]) {
    _resetMeasurement(generation ?? _mediaSessionGeneration);
    StartupTimingRecorder.instance.beginPlaybackTrace();
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: _danmakuVisible,
      ));
    }
  }

  void recordMeasurement(PlaybackState state, int generation) {
    if (generation != _measurementGeneration || !_isCurrentMediaSession(generation) ||
        _firstMeasured.isCompleted || state.duration.inSeconds <= 0 ||
        state.status == PlaybackStatus.idle || state.status == PlaybackStatus.error) {
      return;
    }
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) pipeline.recordSessionDuration(state.duration);
    _measuredSeconds = state.duration.inSeconds;
    _firstMeasured.complete(_measuredSeconds);
  }

  bool onPlaybackSample(PlaybackState state, {int? generation}) {
    final current = generation ?? _mediaSessionGeneration;
    if (!_isCurrentMediaSession(current) ||
        (generation == null && state.currentUri != null && state.currentUri != _currentItem?.locator)) {
      return false;
    }
    recordMeasurement(state, current);
    final previousBuckets = _densityBuckets;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.setPlaybackRate(state.rate);
      pipeline.updateMediaDuration(state.duration);
      _densityBuckets = pipeline.currentDensityBuckets;
      final recheck = _recheckSupplement;
      if (state.duration > Duration.zero && recheck != null) {
        _recheckSupplement = null;
        recheck(state.duration);
      }
    }
    return !identical(previousBuckets, _densityBuckets);
  }

  void _clearPreview() {
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore) store.showPreview(null);
  }

  // A match can still own a sparse-pool lookup after handle.completed.
  // Keep that lifetime separate from the next route's speculative request.
  DanmuMatchRun? _automaticRun;
  Timer? _loadingHint;

  void _retireRemoteWork() {
    _loadingHint?.cancel();
    _loadingHint = null;
    _automaticRun?.cancel();
    _automaticRun = null;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      final client = pipeline.sidecarLifecycle;
      if (client is DanmuApiSidecarClient) client.cancelBoundSupplement();
    }
    _supplementPending = false;
    _recheckSupplement = null;
  }

  DanmuMatchRun _startMatch(bool Function()? current) {
    _automaticRun?.cancel();
    return _automaticRun = DanmuMatchRun(isCurrent: current);
  }

  void _cancelAutomaticWork() {
    _clearPreview();
    _danmakuAutoLoad.cancelActive();
    _retireRemoteWork();
    _loadCancelled?.complete();
    _loadCancelled = null;
    _pendingDanmakuLoad = null;
    _danmakuLoadStartedForCurrentItem = false;
  }

  int? _playingGeneration;
  void cancelLoad() {
    // Logical navigation also calls this before it knows whether it can
    // open the next episode. Only a committed media change retires the pool.
    if (_playingGeneration == _mediaSessionGeneration &&
        _currentItem != null && isOnline(_currentItem!)) {
      return;
    }
    _cancelManualQueries();
    _sourceAdjustmentsMs.remove(VelaDanmakuPipeline.supplementalSourceId);
    _appliedExplicitOffsetSources.remove(VelaDanmakuPipeline.supplementalSourceId);
    _cancelAutomaticWork();
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.advanceSessionGeneration();
    }
    _localDanmakuHintShown = false;
    _lastWrittenOffsetMs.clear();
  }

  void onMediaClosing(int generation) {
    _measurementGeneration = null;
    if (!_firstMeasured.isCompleted) _firstMeasured.complete(0);
    _playingGeneration = null;
    _closingBurstGeneration = generation;
    _burstPeaks.value = const [];
    cancelLoad();
  }

  void clearSources() {
    _danmakuSources = const [];
    _densityBuckets = const [];
    _lastWrittenOffsetMs.clear();
  }

  void loadForCurrent(MediaItem item, int generation, {String? confirmedUri}) {
    if (!_isCurrentMediaSession(generation)) return;
    if (_measurementGeneration != generation) _resetMeasurement(generation);
    final snapshot = _playbackState;
    if (snapshot.currentUri == (confirmedUri ?? item.locator)) {
      recordMeasurement(snapshot, generation);
    }
    _retireRemoteWork();
    _playingGeneration = generation;
    _clearPreview();
    _localDanmakuHintShown = false;
    final cancelled = _loadCancelled = Completer<void>();
    final pending = Future.any([
      _loadDanmakuForCurrent(item, generation),
      cancelled.future,
    ]);
    _pendingDanmakuLoad = pending;
    unawaited(pending.whenComplete(() {
      if (!identical(_pendingDanmakuLoad, pending)) return;
      _pendingDanmakuLoad = null;
      _loadCancelled = null;
    }));
  }

  void refreshIdentity(MediaEpisodeIdentity identity, int generation) {
    _observeIdentityForOffsets(identity, generation);
    final bindingStore = _danmakuBindingCache;
    if (bindingStore is! DiskDanmakuBindingStore) return;
    // Late local identification enriches the original hash-keyed binding.
    // Other cuts must still be able to inherit that manual choice.
    final item = _currentItem;
    final key = item != null && isOnline(item)
        ? _key(item, identity)
        : DanmakuBindingKey(
            mediaCanonicalId: identity.series.canonicalId,
            episodeKey: identity.episodeKey,
          );
    unawaited(() async {
      await bindingStore.load();
      if (!_isCurrentMediaSession(generation) || !identical(_currentIdentity, identity)) return;
      final direct = bindingStore.confirmed(key);
      if (direct != null && !direct.isManual &&
          bindingStore.conflictsWithSubject(key, _subject(identity.series))) {
        return;
      }
      if (direct == null) {
        // resolveInherited already persists the enriched binding on a hit.
        await bindingStore.resolveInherited(key: key, identity: identity);
      } else {
        await bindingStore.putWithIdentity(direct, identity);
      }
    }());
  }

  /// Removes non-manual danmaku bindings for a series while preserving any
  /// manually bound danmaku episode or series records.
  Future<int> invalidateAutoBindingsForSeries({
    Iterable<String> episodeKeys = const <String>[],
    Iterable<String> seriesKeys = const <String>[],
    int? oldBangumiId,
  }) async {
    final owners = {
      for (final id in seriesKeys) if (id.trim().isNotEmpty) id.trim().toLowerCase(),
      if (oldBangumiId != null && oldBangumiId > 0) ...['bangumi:$oldBangumiId', '$oldBangumiId'],
    };
    if (owners.isEmpty) return 0;
    final episodes = episodeKeys.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    bool includes(DanmakuBindingKey key) =>
        owners.contains(key.mediaCanonicalId.trim().toLowerCase()) &&
        (episodes.isEmpty || episodes.contains(key.episodeKey) ||
            key.mediaCanonicalId == 'bangumi:$oldBangumiId');
    final pipeline = danmakuPipeline;
    final active = _key(_currentItem, _currentIdentity);
    final keys = <DanmakuBindingKey>{};
    if (includes(active)) {
      if (pipeline is VelaDanmakuPipeline && pipeline.ownsPersonalKey(active)) {
        final restored = pipeline.lastRestoreDecision?.bindingKey;
        if (restored != null) keys.add(restored);
      }
      _cancelAutomaticWork();
      keys.add(active);
    }
    discardStreamPreload();
    if (pipeline is VelaDanmakuPipeline) pipeline.advanceBindingRevision();
    final store = _danmakuBindingCache;
    var removed = 0;
    if (store is DiskDanmakuBindingStore) {
      removed = await store.invalidateAutoBindingsForSeries(
        episodeKeys: episodes, seriesKeys: owners, oldBangumiId: oldBangumiId,
        removedKeys: keys,
      );
    } else if (store is InMemoryDanmakuBindingCacheStore) {
      for (final binding in store.exportAll()) {
        if (!binding.isManual && includes(binding.key)) {
          keys.add(binding.key);
          await store.remove(binding.key);
          removed++;
        }
      }
      for (final series in store.exportAllSeries()) {
        if (!series.isManual && owners.contains(series.seriesKey.trim().toLowerCase())) {
          await store.removeSeries(series.storageKey);
          removed++;
        }
      }
    }
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.invalidateRemoteArchives(
        keys: keys, includes: includes,
        protected: (key) => store.get(key)?.isManual == true ||
            (store is DiskDanmakuBindingStore && store.getDirectTarget(key) != null),
      );
    }
    return removed;
  }

  Future<bool> restoreAutomaticMatch() async {
    final item = _currentItem;
    final identity = _currentIdentity;
    final pipeline = danmakuPipeline;
    if (item == null || pipeline is! VelaDanmakuPipeline) return false;
    final generation = _mediaSessionGeneration;
    final store = _danmakuBindingCache;
    final key = _key(item, identity);
    final titles = _titles(item, identity, null);
    final seriesKey = _seriesKeyFor(item, identity, fallbackTitle:
        LocalFileMediaSourceProvider.parseTitleAndEpisode(_matchName(item, identity)).title);
    _cancelAutomaticWork();
    discardStreamPreload();
    pipeline.advanceBindingRevision();
    final fence = pipeline.currentFence;
    bool current() => _isCurrentMediaSession(generation) && pipeline.matchesFence(fence);
    if (store is DiskDanmakuBindingStore) await store.load();
    if (!current()) return false;
    await store.remove(key);
    if (!current()) return false;
    final series = _seriesFor(seriesKey, titles);
    if (series != null) await _seriesBindingStore?.removeSeries(series.storageKey);
    if (!current()) return false;
    await pipeline.invalidateRemoteArchives(
      keys: {
        key,
        if (pipeline.ownsPersonalKey(key)) ?pipeline.lastRestoreDecision?.bindingKey,
      },
      includes: (_) => false,
      protected: (candidate) => candidate != key && store.get(candidate)?.isManual == true,
      includeManual: true,
    );
    if (!current()) return false;
    final result = await refreshCurrentDanmaku();
    return !result.failed && _isCurrentMediaSession(generation);
  }

  Future<void> attachLocalFiles(List<String> danmakuPaths, int generation) async {
    if (danmakuPaths.isNotEmpty) {
      await _pendingDanmakuLoad;
      if (!_isCurrentMediaSession(generation)) return;
      final pipeline = danmakuPipeline;
      if (pipeline is VelaDanmakuPipeline) {
        for (final dmPath in danmakuPaths) {
          if (!_isCurrentMediaSession(generation)) return;
          await pipeline.attachLocalDanmakuFile(dmPath);
        }
        if (!_isCurrentMediaSession(generation)) return;
        _publishToast(
          '已挂载本地弹幕（${danmakuPaths.length} 个文件）',
          subtitle: p.basename(danmakuPaths.first),
          kind: VelaToastKind.success,
        );
      }
    }
  }

  DanmakuBlockRuleStore get danmakuBlockRuleStore => _danmakuBlockRuleStore;
  ValueListenable<List<DanmakuBurstPeak>> get burstPeaksNotifier => _burstPeaks;

  void _refreshBurstPeaks() {
    // A rule edit can rebuild the old timeline while the backend is stopping.
    if (_closingBurstGeneration == _mediaSessionGeneration) return;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      _burstPeaks.value = pipeline.currentBurstPeaks;
    }
  }

  Future<void> jumpToNextDanmakuBurst() async {
    if (_disposed || !_mediaVisible) return;
    final target = DanmakuBurstPeakExtractor.findNextPeakTimestamp(
      peaks: _burstPeaks.value,
      currentPosition: _playbackState.position,
    );
    if (target == null) {
      _publishToast('后方暂无更高能波峰');
      return;
    }
    final generation = _mediaSessionGeneration;
    await _seekTo(target);
    if (_isCurrentMediaSession(generation)) _publishToast('已跳至下一高能波峰');
  }

  SidecarLifecycle? get sidecarLifecycle {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.sidecarLifecycle : null;
  }

  /// Last danmu_api sidecar launch/probe error, empty when healthy.
  String get danmakuSidecarError {
    final reason = sidecarLifecycle?.lastError ?? '';
    return reason.isEmpty ? '' : '弹幕服务启动失败，请稍后重试';
  }

  // UI feedback belongs only to the current manual selection.
  int? _manualLimitedGeneration;
  bool get commentRateLimited =>
      _manualLimitedGeneration == _danmakuAutoLoad.currentGeneration;

  void _beginManualRetry() {
    final client = sidecarLifecycle;
    if (client is DanmuApiSidecarClient) client.clearFailureBackoff();
  }

  bool _reportStartupFailure() {
    final client = sidecarLifecycle;
    if (client is! DanmuApiSidecarClient ||
        client.lastFailureKind == SidecarFailureKind.none) {
      return false;
    }
    _publishToast(
      '弹幕服务启动失败',
      subtitle: '弹幕服务未就绪，请稍后重试',
      kind: VelaToastKind.warning,
    );
    return true;
  }

  bool get danmakuVisible => _danmakuVisible;
  double get danmakuOpacity => danmakuFilterConfig.opacity;
  double get danmakuDisplayArea => danmakuFilterConfig.displayArea;
  double get danmakuFontScale => danmakuFilterConfig.fontScale;
  double get danmakuScrollSpeed => _danmakuStyle.scrollSpeed;
  bool get danmakuScaleWithScreen => _danmakuStyle.scaleWithScreen;
  bool get danmakuAvoidSubtitles => _danmakuStyle.avoidSubtitles;
  String get danmakuFontFamily => _danmakuStyle.fontFamily;
  bool get danmakuBold => danmakuFilterConfig.fontWeightIndex == 2;
  DanmakuStrokeStyle get danmakuStrokeStyle => danmakuFilterConfig.strokeEnabled
      ? _danmakuStyle.strokeStyle
      : DanmakuStrokeStyle.none;
  Listenable get danmakuSettingsChanges => _danmakuSettingsChanges;
  Map<String, DanmakuAlignmentResult> get danmakuAlignmentResults {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline ? pipeline.alignmentResults : const {};
  }


  DanmakuFilterConfig get danmakuFilterConfig =>
      danmakuPipeline is VelaDanmakuPipeline
          ? (danmakuPipeline as VelaDanmakuPipeline).filterConfig
          : _fallbackDanmakuFilter;

  int get danmakuSearchPromptVersion => _danmakuSearchPromptVersion;
  String get suggestedSearchKeyword => _suggestedSearchKeyword;
  bool get lastSearchPromptAuto => _lastSearchPromptAuto;

  List<DanmakuSourceInfo> get danmakuSources => _danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline
        ? pipeline.currentDensityBuckets
        : _densityBuckets;
  }

  /// Opens the manual danmaku search-and-bind modal pre-filled with the
  /// Bangumi/manual title when resolved, or the top sanitized candidate for
  /// mixed-script/raw filenames.
  void openManualDanmakuSearch({bool automatic = false}) {
    if (_disposed) return;
    final item = _currentItem;
    final identity = _currentIdentity;
    final info = item != null ? _displayInfoForItem(item, identity) : null;
    var keyword = '';
    if (item != null &&
        isOnline(item) &&
        info?.source != DisplayTitleSource.manualOverride) {
      keyword = identity?.series.title ?? item.displayTitle;
    } else if (info != null &&
        (info.source == DisplayTitleSource.bangumiMatched ||
            info.source == DisplayTitleSource.manualOverride) &&
        info.primaryTitle.trim().isNotEmpty) {
      keyword = info.primaryTitle.trim();
    } else {
      final rawTitle = (identity?.series.title ?? '').trim().isNotEmpty
          ? identity!.series.title.trim()
          : (item != null
                ? LocalFileMediaSourceProvider.parseTitleAndEpisode(
                    _matchName(item, identity),
                  ).title
                : '');
      if (rawTitle.isNotEmpty) {
        final candidates = MediaTitleSanitizer.buildSearchCandidates(rawTitle);
        keyword = candidates.isNotEmpty ? candidates.first : rawTitle;
      }
    }
    _suggestedSearchKeyword =
        item == null ||
            isOnline(item) ||
            info?.source == DisplayTitleSource.manualOverride
        ? keyword.trim()
        : DanmuSearchTerms.preferredTitle(keyword, _matchName(item, identity), [
            if (identity != null) identity.series.title,
            ..._extraTitlesFromDisplayInfo(info),
          ]);
    _lastSearchPromptAuto = automatic;
    _danmakuSearchPromptVersion++;
    _onChanged();
  }

  List<String> get danmakuSearchTitles => danmakuSearchContext?.aliases ?? const [];

  DanmuSearchContext? get danmakuSearchContext {
    final item = _currentItem;
    return item == null
        ? null
        : _titles(
            item,
            _currentIdentity,
            _displayInfoForItem(item, _currentIdentity),
          );
  }

  final _manualQueries = <DanmuManualQuery>{};

  void _cancelManualQueries() {
    for (final query in _manualQueries) {
      query.cancel();
    }
    _manualQueries.clear();
  }

  Future<List<T>> _manualQuery<T>(
    DanmuManualQuery run,
    Future<List<T>> Function(VelaDanmakuPipeline pipeline) request,
  ) async {
    final pipeline = danmakuPipeline;
    if (_disposed || !run.active || pipeline is! VelaDanmakuPipeline) {
      run.startupFailure = SidecarFailureKind.launch;
      return const [];
    }
    final media = _mediaSessionGeneration;
    final lifecycle = sidecarLifecycle;
    final warm = lifecycle is DanmuApiSidecarClient && lifecycle.isRunningOrExternal;
    final budget = Duration(seconds: warm ? 8 : 15);
    run.start(budget);
    _manualQueries.add(run);
    try {
      _beginManualRetry();
      final results = await Future.any<List<T>>([
        request(pipeline),
        run.cancelled.then<List<T>>((_) => const []),
      ]).timeout(budget, onTimeout: () {
        if (run.preparing) {
          run.startupFailure = SidecarFailureKind.timeout;
        } else {
          run.timedOut = true;
        }
        run.cancel();
        return const [];
      });
      if (!_isCurrentMediaSession(media)) {
        run.cancel();
        return const [];
      }
      if (run.preparing && run.startupFailure == null && lifecycle?.lastError.isNotEmpty == true) {
        run.failed = true;
      }
      return results;
    } finally {
      _manualQueries.remove(run);
    }
  }

  /// Streams anime search candidates from the sidecar.
  ///
  /// [onPartialResults] receives new hits as each endpoint or fallback
  /// settles. It is forwarded untouched and deliberately never calls
  /// [`_onChanged`]: streaming state belongs to the search dialog's own
  /// `setState`, and notifying here would rebuild the whole stage (including
  /// the Plan B host sync) once per endpoint.
  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) {
    final run = query ?? DanmuManualQuery();
    final media = _mediaSessionGeneration;
    final titles = danmakuSearchTitles;
    if (titles.any((name) => DanmuSearchTerms.sameFullTitle(name, keyword)) ||
        keyword.trim() == suggestedSearchKeyword.trim()) {
      run.aliases = titles;
    }
    return _manualQuery(run, (pipeline) => pipeline.searchSidecarAnime(
      keyword,
      query: run,
      onPartialResults: (batch) {
        if (run.active && _isCurrentMediaSession(media)) onPartialResults?.call(batch);
      },
    ));
  }

  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(
    String bangumiId, {
    String? serverUrl,
    DanmuManualQuery? query,
  }) {
    final run = query ?? DanmuManualQuery();
    return _manualQuery(run, (pipeline) => pipeline.fetchSidecarEpisodes(
      bangumiId, serverUrl: serverUrl, query: run,
    ));
  }

  Future<bool> bindDanmakuEpisode({
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    Object? sidecarSessionId,
    String? catalogId,
    int? bangumiId,
    String? bangumiTitle,
    int? providerEpisodeNumber,
    bool inheritSeries = true,
  }) async {
    final pipeline = danmakuPipeline;
    if (_disposed || pipeline is! VelaDanmakuPipeline) return false;
    final generation = _mediaSessionGeneration;
    final item = _currentItem;
    if (item == null) return false;
    final identity = _currentIdentity;
    final key = _key(item, identity);
    final episodeKey = key.episodeKey;
    final resolvedSeriesId = key.mediaCanonicalId;
    _cancelAutomaticWork();
    final load = _danmakuAutoLoad.currentGeneration;
    bool current() => _isCurrentMediaSession(generation) &&
        load == _danmakuAutoLoad.currentGeneration &&
        _currentItem?.locator == item.locator;
    pipeline.prepareEpisodeContext(
      mediaCanonicalId: resolvedSeriesId,
      subjectId: identity == null ? null : _subject(identity.series),
      releaseYear: _titles(item, identity, null).year,
      bindingForRestore: () => _danmakuBindingCache.get(key),
    );
    _beginManualRetry();
    Future<bool>? seriesWrite;
    final execution = DanmuMatchRun(isCurrent: current)
      ..sidecarSessionId = sidecarSessionId;
    void stageSeries() {
      if (!current() || seriesWrite != null || !inheritSeries) return;
      seriesWrite = _rememberManualSeries(
        providerEpisodeNumber: providerEpisodeNumber,
        item: item, identity: identity, label: label,
        serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
        serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
        catalogId: catalogId ?? bangumiId?.toString(),
        bangumiTitle: bangumiTitle,
      ).then((_) => true, onError: (Object _) => false);
    }
    if (providerEpisodeNumber != null || bangumiTitle?.isNotEmpty == true) {
      execution.onBindingReady = stageSeries;
    }
    final res = await pipeline.bindSidecarEpisode(
      execution: execution,
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      mediaDuration: _playbackState.duration,
    );
    if (!current()) return false;
    _manualLimitedGeneration = execution.rateLimited ? load : null;
    if (_reportStartupFailure()) return false;
    if (res.totalMergedCount > 0) {
      _danmakuSources = res.sources;
      _densityBuckets = res.densityBuckets;
      await _syncAllSourceOffsets();
      if (!current()) return false;
      try {
        stageSeries();
        if (key.isValid) {
          await _persistDanmakuBinding(DanmakuEpisodeBinding(
            mediaCanonicalId: key.mediaCanonicalId, episodeKey: episodeKey,
            episodeId: episodeId, label: label,
            serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
            serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
            sidecarSessionId: execution.sidecarSessionId,
            catalogId: catalogId ?? bangumiId?.toString(),
            providerEpisodeNumber: providerEpisodeNumber,
            bangumiTitle: bangumiTitle, updatedAt: _clock(), isManual: true,
          ), identity);
        }
        if (await seriesWrite == false) {
          if (current()) _publishToast('已绑定本集，本季后续集保存失败', kind: VelaToastKind.warning);
          return false;
        }
      } catch (_) {
        if (current()) _publishToast('弹幕绑定保存失败，请重试', kind: VelaToastKind.warning);
        return false;
      }
      if (!current()) return false;
      _publishToast(
        '弹幕绑定成功（共 ${res.totalMergedCount} 条）',
        subtitle: label,
        kind: VelaToastKind.success,
      );
      return true;
    }
    _publishToast(
      '该分集暂无可用弹幕',
      subtitle: label,
      kind: VelaToastKind.warning,
    );
    return false;
  }

  /// Loads danmaku from a validated public streaming URL via the out-of-process
  /// sidecar, mounts it into [sourceId], applies current offsets, archives the
  /// raw stream, and persists ONLY safe platform identifiers (`platformId` +
  /// `canonicalTargetKey`). Raw URLs and queries are never persisted.
  Future<DanmuDirectUrlFetchResult> loadCommentsByDirectUrl(
    String rawUrl, {
    String sourceId = 'danmu_api',
  }) async {
    final validation = DanmakuDirectUrlPolicy.validate(rawUrl);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      _publishToast(
        '直链不受支持',
        subtitle: validation.errorMessage,
        kind: VelaToastKind.warning,
      );
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: validation.errorCode ?? 'invalid_direct_url',
      );
    }

    final pipeline = danmakuPipeline;
    if (_disposed || pipeline is! VelaDanmakuPipeline) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'pipeline_unavailable',
      );
    }

    final generation = _mediaSessionGeneration;
    final item = _currentItem;
    final identity = _currentIdentity;
    final key = _key(item, identity);
    final episodeKey = key.episodeKey;
    final resolvedSeriesId = key.mediaCanonicalId;

    _beginManualRetry();
    final result = await pipeline.loadCommentsByDirectUrl(
      rawUrl,
      episodeKey: episodeKey,
      mediaCanonicalId: resolvedSeriesId,
      sourceId: sourceId,
    );
    if (!_isCurrentMediaSession(generation)) {
      return DanmuDirectUrlFetchResult(
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
        isRebuildable: result.isRebuildable,
        errorCode: 'superseded',
      );
    }

    if (result.isSuccess && result.comments.isNotEmpty) {
      _danmakuSources = pipeline.currentSources;
      _densityBuckets = pipeline.currentDensityBuckets;
      await _syncAllSourceOffsets();
      final store = _danmakuBindingCache;
      final platformId = result.platformId?.trim() ?? '';
      if (store is DiskDanmakuBindingStore && platformId.isNotEmpty) {
        final target = DanmakuDirectTargetBinding(
          mediaCanonicalId: resolvedSeriesId,
          episodeKey: episodeKey,
          platformId: platformId,
          canonicalTargetKey: result.canonicalTargetKey ?? '',
          updatedAt: _clock(),
        );
        if (target.isSafeToPersist) {
          await store.putDirectTarget(target);
        }
      }
      _danmakuSettingsChanges.value++;
      _onChanged();
      final safeSub = (result.canonicalTargetKey ?? '').isNotEmpty
          ? '${result.platformId} · ${result.canonicalTargetKey}'
          : result.platformId;
      _publishToast(
        '直链弹幕加载成功（共 ${result.comments.length} 条）',
        subtitle: safeSub,
        kind: VelaToastKind.success,
      );
    } else if (result.errorCode == 'sidecar_unavailable' && _reportStartupFailure()) {
      return result;
    } else if (!result.isSuccess) {
      _publishToast(
        '直链弹幕加载失败',
        subtitle: '请检查视频链接，稍后重试',
        kind: VelaToastKind.warning,
      );
    } else {
      _publishToast(
        '该链接暂无可用弹幕',
        subtitle: result.platformId,
        kind: VelaToastKind.warning,
      );
    }
    return result;
  }

  /// Explicitly refreshes remote danmaku for the current episode (waking the
  /// sidecar on user request without clobbering healthy archives on failure).
  Future<DanmakuRefreshResult> refreshCurrentDanmaku({
    bool reconsiderSparsePool = false,
  }) async {
    const cancelled = (
      lastUpdatedAt: null,
      addedEffectiveCount: 0,
      isLatest: false,
      failed: true,
      usedFallback: false,
    );
    final pipeline = danmakuPipeline;
    final item = _currentItem;
    if (_disposed || pipeline is! VelaDanmakuPipeline || item == null) {
      return cancelled;
    }
    final generation = _mediaSessionGeneration;
    final identity = _currentIdentity;
    final bindingKey = _key(item, identity);
    final episodeKey = bindingKey.episodeKey;
    final resolvedSeriesId = bindingKey.mediaCanonicalId;
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      _matchName(item, identity),
    );
    final seriesKey = _seriesKeyFor(
      item,
      identity,
      fallbackTitle: parsedName.title,
    );
    final context = _titles(
      item,
      identity,
      _displayInfoForItem(item, identity),
    );
    final expectedSources = <String>{
      'danmu_api',
      for (final s in pipeline.currentSources)
        if (s.sourceId != 'user_local' &&
            s.sourceId != 'local_sidecar' &&
            !s.sourceId.startsWith('file_'))
          s.sourceId,
    };
    _clearPreview();
    final bound = bindingKey.isValid ? _danmakuBindingCache.get(bindingKey) : null;
    final series = _seriesFor(seriesKey, context);
    final load = _danmakuAutoLoad.currentGeneration;
    final original = reconsiderSparsePool ? pipeline.activeRemotePool : null;
    final rematch = original != null && bound?.isManual != true &&
        series?.isManual != true &&
        needsSupplement(pipeline.mergedComments, _playbackState.duration);
    _beginManualRetry();
    Set<(String, int, String, DanmakuMode)> effective() => {
      for (final c in pipeline.mergedComments)
        if (expectedSources.contains(c.sourceId) && !c.isSelf)
          (c.sourceId, c.timestamp.inMilliseconds, c.text, c.mode),
    };
    final before = effective();
    final previousUpdate = pipeline.lastRefresh;
    final execution = DanmuMatchRun(isCurrent: () =>
        _isCurrentMediaSession(generation) && load == _danmakuAutoLoad.currentGeneration);
    if (bound?.isManual != true && series?.isManual != true) {
      DanmuMatchService.guardAutomaticLookup(execution, context,
          identity?.episodeNumber ?? parsedName.episodeNumber, seconds: () => _measuredSeconds);
    }
    final ok = await pipeline.refreshArchiveSources(
      execution: execution,
      sourceIds: expectedSources,
      isOpportunistic: false,
      fence: pipeline.currentFence,
      episodeKey: episodeKey,
      mediaCanonicalId: resolvedSeriesId,
      boundEpisode: rematch ? null : bound,
      seriesBinding: rematch ? null : series,
      fileName: _matchName(item, identity),
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: isOnline(item) ? 0 : _safeFileLengthSync(item.locator),
      mediaTitle: context.aliases.firstOrNull ?? identity?.series.title ?? parsedName.title,
      episodeNumber:
          identity?.episodeNumber ?? parsedName.episodeNumber,
      context: context,
      allowSidecarWakeup: true,
    );
    if (!_isCurrentMediaSession(generation) ||
        load != _danmakuAutoLoad.currentGeneration) {
      return cancelled;
    }
    if (ok && (rematch || bound == null)) {
      final updated = pipeline.activeRemotePool;
      if (updated != null && (original == null || updated.episodeId != original.episodeId ||
          updated.serverUrl != original.serverUrl)) {
        await _persistAutoDanmakuBindings(
          item: item,
          identity: identity,
          bindingKey: bindingKey,
          fallbackTitle: parsedName.title,
          matched: updated,
          generation: load,
        );
        if (!_isCurrentMediaSession(generation)) return cancelled;
      }
    }
    _reportStartupFailure();
    _danmakuSources = pipeline.currentSources;
    _densityBuckets = pipeline.currentDensityBuckets;
    await _syncAllSourceOffsets();
    if (!_isCurrentMediaSession(generation) ||
        load != _danmakuAutoLoad.currentGeneration) {
      return cancelled;
    }
    if (ok && !execution.rateLimited) {
      // An explicit refresh may retry a completed, unsuccessful supplement,
      // but must not duplicate an outstanding request for the same primary.
      if (!_supplementPending) _supplementAttempt = null;
      unawaited(_supplementIfSparse(pipeline, item, bindingKey, generation, load));
    }
    _danmakuSettingsChanges.value++;
    _onChanged();
    final added = effective().difference(before).length;
    return (
      lastUpdatedAt: ok ? pipeline.lastRefresh : previousUpdate,
      addedEffectiveCount: added,
      isLatest: ok && added == 0,
      failed: !ok,
      usedFallback: !ok && before.isNotEmpty,
    );
  }

  static int? _labelOffset(String label, String? title, int? ordinal) {
    final number = DanmuSearchTerms.episodeEvidence(
        DanmuSearchTerms.episodeLabel(label, title)).number;
    return number == null || ordinal == null || number == ordinal ? null : number - ordinal;
  }

  /// Stage a calibrated series before publishing the selected comments.
  Future<void> _rememberManualSeries({
    required int? providerEpisodeNumber,
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required String label,
    required String serverUrl,
    required String serverLabel,
    String? catalogId,
    String? bangumiTitle,
  }) async {
    final key = _key(item, identity);
    if (!key.isValid) return;
    final now = _clock();
    final context = _titles(item, identity, null);
    if (context.nonMain ||
        DanmuSearchTerms.nonTv(bangumiTitle ?? label) ||
        DanmuSearchTerms.special.hasMatch('$label ${bangumiTitle ?? ''}')) {
      return;
    }
    final sourceNumber =
        context.seasonEpisode ?? context.absolute ?? identity?.episodeNumber ??
        MediaTitleSanitizer.parseFilename(_matchName(item, identity))
            .episodeNumber;
    final selected =
        providerEpisodeNumber ??
        DanmuSearchTerms.episodeEvidence(
          DanmuSearchTerms.episodeLabel(label, bangumiTitle),
        ).number;
    final seriesStore = _seriesBindingStore;
    if (sourceNumber == null || (selected != null && selected <= 0)) return;
    if (catalogId != null && catalogId.isNotEmpty && seriesStore != null) {
      final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
        _matchName(item, identity),
      );
      final seriesKey = _seriesKeyFor(
        item,
        identity,
        fallbackTitle: parsedName.title,
      );
      if (seriesKey.isNotEmpty) {
        final resolvedBangumiTitle = (bangumiTitle ?? '').trim();
        await seriesStore.putSeries(
          DanmakuSeriesBinding(
            seriesKey: seriesKey,
            bangumiId: int.tryParse(catalogId) ?? 0,
            catalogId: catalogId,
            seasonNumber: context.season,
            partNumber: context.part,
            numberingMode: context.seasonEpisode == null ? 'absolute' : 'season',
            startEpisode: sourceNumber,
            labelOffset: _labelOffset(label, bangumiTitle, selected),
            episodeOffset: (selected ?? sourceNumber) - sourceNumber,
            mappingEvidence: 'manual',
            bangumiTitle: resolvedBangumiTitle.isNotEmpty
                ? resolvedBangumiTitle
                : label,
            serverUrl: serverUrl,
            serverLabel: serverLabel,
            updatedAt: now,
            isManual: true,
          ),
        );
      }
    }
  }

  /// Denoising aggressiveness for the three-layer danmaku deduplicator.
  ///
  /// This is the frozen entry point for the settings UI: it routes through
  /// [updateDanmakuFilter] so `DanmakuFilterConfig.deduplicate` and
  /// `dedupStrength` stay in sync via `copyWith`.
  Future<void> setDanmakuDedupStrength(DanmakuDedupStrength strength) async {
    await updateDanmakuFilter(
      (config) => config.copyWith(dedupStrength: strength),
    );
  }

  /// Currently effective deduplication aggressiveness.
  DanmakuDedupStrength get danmakuDedupStrength =>
      danmakuFilterConfig.effectiveDedupStrength;

  Future<void> _persistDanmakuBinding(
    DanmakuEpisodeBinding binding,
    MediaEpisodeIdentity? identity,
  ) {
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore && identity != null) {
      return store.putWithIdentity(binding, identity);
    }
    return store.put(binding);
  }


  bool _conflictingYear(DanmuSearchContext context) {
    final id = context.bangumiId;
    if (!context.online || id == null || context.year == null) return false;
    final cached = _cachedSubjectYear?.call(id);
    return cached != null && cached != context.year;
  }

  DanmakuSeriesBinding? _seriesFor(String key, DanmuSearchContext titles) {
    final store = _seriesBindingStore;
    if (store == null) return null;
    final binding = store.getSeries(key,
        seasonNumber: titles.season, partNumber: titles.part) ?? store.getSeries(key);
    if (binding == null ||
        (binding.seasonNumber != null && binding.seasonNumber != titles.season) ||
        (binding.partNumber != null && binding.partNumber != titles.part)) {
      return null;
    }
    if (!binding.isManual && (_conflictingYear(titles) ||
        !DanmuSearchTerms.yearCompatible(binding.bangumiTitle, titles.year))) {
      return null;
    }
    return binding;
  }

  DanmakuSeriesBindingStore? get _seriesBindingStore {
    final store = _danmakuBindingCache;
    if (store case final DanmakuSeriesBindingStore seriesStore) {
      return seriesStore;
    }
    return null;
  }

  static int _safeFileLengthSync(String path) {
    try {
      final f = File(path);
      if (f.existsSync()) {
        return f.lengthSync();
      }
    } catch (_) {}
    return 0;
  }

  static List<String> _extraTitlesFromDisplayInfo(MediaDisplayInfo? info) {
    if (info == null) return const <String>[];
    if (info.source != DisplayTitleSource.bangumiMatched &&
        info.source != DisplayTitleSource.manualOverride) {
      return const <String>[];
    }
    final out = <String>[];
    final seen = <String>{};
    void add(String? raw) {
      final trimmed = (raw ?? '').trim();
      if (trimmed.isEmpty) return;
      if (!seen.add(trimmed.toLowerCase())) return;
      out.add(trimmed);
    }

    add(info.primaryTitle);
    add(info.originalTitle);
    for (final alt in info.alternateTitles) {
      add(alt);
    }
    return List<String>.unmodifiable(out);
  }


  static bool _hasMatchedRemoteDanmaku(VelaDanmakuPipeline pipeline) {
    if (pipeline.lastMatchedEpisodeId != null) return true;
    return pipeline.currentSources.any(
      (s) => s.sourceId == 'danmu_api' && s.commentCount > 0,
    );
  }

  Future<void> _persistAutoDanmakuBindings({
    required MediaItem item,
    required MediaEpisodeIdentity? identity,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        generation != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    if (_danmakuBindingCache.get(bindingKey)?.isManual == true) return;
    final now = DateTime.now();
    Future<void>? episodeWrite;
    try {
      if (bindingKey.isValid &&
          _danmakuBindingCache.get(bindingKey)?.isManual != true) {
        final binding = DanmakuEpisodeBinding(
          mediaCanonicalId: bindingKey.mediaCanonicalId,
          episodeKey: bindingKey.episodeKey,
          episodeId: matched.episodeId,
          sidecarSessionId: matched.sidecarSessionId,
          catalogId: matched.catalogId ?? matched.bangumiId?.toString(),
          bangumiTitle: matched.bangumiTitle,
          providerEpisodeNumber: matched.providerEpisodeNumber,
          label: matched.label,
          serverUrl: matched.serverUrl,
          serverLabel: matched.serverLabel,
          updatedAt: now,
        );
        if (!matched.trusted) {
          final store = _danmakuBindingCache;
          if (store is DiskDanmakuBindingStore) store.showPreview(binding);
          return;
        }
        final poster = matched.posterHintUrl;
        if (poster != null && item.kind == MediaSourceKind.localFile) {
          _rememberMatchedPoster?.call(item, poster);
        }
        episodeWrite = _persistDanmakuBinding(binding, identity).catchError((Object _) {});
      }
      final seriesStore = _seriesBindingStore;
      if (matched is! VerifiedSeriesMatch) return;
      final context = _titles(item, identity, null);
      if (context.nonMain || _conflictingYear(context)) return;
      final catalogId = matched.catalogId ?? matched.bangumiId?.toString();
      if (catalogId != null && catalogId.isNotEmpty && seriesStore != null) {
        // Metadata can arrive while a match is in flight. Store both
        // bindings under the namespace that initiated this request.
        final seriesKey = identity != null && bindingKey.isValid
            ? bindingKey.mediaCanonicalId.toLowerCase()
            : DisplayInfoCoordinator.seriesKeyFor(
                item,
                identity,
                fallbackTitle: fallbackTitle,
              );
        if (seriesKey.isNotEmpty &&
            _seriesFor(seriesKey, context)?.isManual != true) {
          final resolvedTitle = (matched.bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: matched.bangumiId ?? 0,
              catalogId: catalogId,
              seasonNumber: context.season,
              partNumber: context.part,
              numberingMode: context.seasonEpisode == null ? 'absolute' : 'season',
              episodeOffset: matched.offset +
                  ((context.absolute ?? context.seasonEpisode ?? 0) - (context.seasonEpisode ?? context.absolute ?? 0)),
              labelOffset: _labelOffset(matched.label, matched.bangumiTitle,
                  (context.absolute ?? context.seasonEpisode ?? identity?.episodeNumber ?? 0) + matched.offset),
              mappingEvidence: 'verifiedCatalogue',
              bangumiTitle: resolvedTitle.isNotEmpty
                  ? resolvedTitle
                  : matched.label,
              serverUrl: matched.serverUrl,
              serverLabel: matched.serverLabel,
              updatedAt: now,
              isManual: false,
            ),
          );
        }
      }
    } catch (_) {
      // Cache persistence is best-effort.
    } finally {
      await episodeWrite;
    }
  }

  // 1A predates the catalog chapter keys. Check the same subject's earlier
  // spellings in place, without copying bodies or changing watch history.
  Future<DanmakuBindingKey?> _findStreamArchive(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    MediaEpisodeIdentity identity,
    DanmakuBindingKey key,
    bool Function() current,
  ) async {
    final archive = pipeline.offlineArchive;
    if (archive == null) return null;
    final subject = _subject(identity.series);
    final local = int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '');
    final raw = identity.episodeKey;
    // Never reinterpret an absolute E26 as season-local E26.
    final episodes = {
      key.episodeKey,
      if (local == null || !RegExp(r'^s\d+e\d+$', caseSensitive: false).hasMatch(raw))
        raw,
    };
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore) await store.load();
    final projection = store is DiskDanmakuBindingStore && subject != null
        ? store.archiveKeyForSubject(subject, key.episodeKey) : null;
    final ids = <String>{
      key.mediaCanonicalId,
      ?projection?.mediaCanonicalId,
      if (subject != null) ...['bangumi:$subject', '$subject'],
    };
    try {
      for (final id in ids) {
        for (final episode in episodes) {
          if (!current()) return null;
          final candidate = DanmakuBindingKey(
            mediaCanonicalId: id,
            episodeKey: episode,
          );
          if (store is DiskDanmakuBindingStore &&
              store.conflictsWithSubject(candidate, subject) &&
              store.confirmed(candidate)?.isManual != true) {
            continue;
          }
          final entries = await archive.list(candidate);
          for (final entry in entries) {
            if (!current()) return null;
            if (!pipeline.isSourceEnabled(entry.sourceId) ||
                entry.sourceId == VelaDanmakuPipeline.supplementalSourceId) {
              continue;
            }
            if (await pipeline.prepareArchiveBody(entry, current)) {
              return candidate;
            }
          }
        }
      }
    } catch (_) {
      // The normal fenced restore still handles corruption and eviction.
    }
    return null;
  }

  // A route may be resolving while a different episode is still on screen.
  // Keep only one speculative fetch. It cannot publish, bind or write 1A.
  ({
    DanmakuBindingKey key,
    bool Function() current,
    void Function(bool Function()) adopt,
    DanmuMatchRun run,
    Future<DanmakuBindingKey?> archive,
    Future<bool> ready,
    Future<_StreamPool> work,
  })?
  _preload;

  void discardStreamPreload() {
    _preload?.run.cancel();
    _preload?.adopt(() => false);
    _preload = null;
  }

  void preloadStream(MediaItem item, bool Function() ownsAttempt) {
    discardStreamPreload();
    final pipeline = danmakuPipeline;
    final identity = item.episodeIdentity;
    if (_disposed || pipeline is! VelaDanmakuPipeline || identity == null) {
      return;
    }
    final key = _key(item, identity);
    var owner = ownsAttempt;
    final epoch = pipeline.currentFence.archiveEpoch;
    final bindingRevision = pipeline.currentFence.bindingRevision;
    bool current() =>
        !_disposed &&
        owner() &&
        pipeline.currentFence.bindingRevision == bindingRevision &&
        pipeline.currentFence.archiveEpoch == epoch;

    bool allowed() =>
        current() &&
        pipeline.runtimeSettings?.lowMemoryMode != true &&
        pipeline.isSourceEnabled('danmu_api');
    final run = DanmuMatchRun(isCurrent: allowed);
    final archive = _findStreamArchive(pipeline, item, identity, key, current);
    final ready = Completer<bool>();
    Future<_StreamPool> fetch() async {
      _StreamPool miss(_PreloadStatus status) =>
          (status: status, bound: null, result: null);
      try {
        if (await archive != null || !current()) {
          return miss(_PreloadStatus.cancelled);
        }
        final client = pipeline.sidecarLifecycle;
        if (client is! DanmuApiSidecarClient || !pipeline.hasSidecarClient) {
          return miss(_PreloadStatus.cancelled);
        }
        final pref = await _readSeriesPreference?.call(key.mediaCanonicalId);
        if (!current() || !(pref?.danmakuEnabled ?? _globalDanmakuVisible)) {
          return miss(_PreloadStatus.cancelled);
        }
        final store = _danmakuBindingCache;
        if (store is DiskDanmakuBindingStore) await store.load();
        if (!allowed()) return miss(_PreloadStatus.cancelled);
        final entry = store is DiskDanmakuBindingStore ? store.confirmed(key) : store.get(key);
        final bound = entry != null && !entry.isExpired(_clock())
            ? entry
            : null;
        final budget = _danmakuAutoLoad.budgets.totalRemoteBudget;
        if (!await client.ensureSidecarAvailable().timeout(
          _danmakuAutoLoad.budgets.sidecarReadyBudget,
          onTimeout: () => false,
        )) {
          return miss(_PreloadStatus.startupFailed);
        }
        if (!allowed()) return miss(_PreloadStatus.cancelled);
        ready.complete(true);
        final timer = Stopwatch()..start();
        final remaining = budget;
        if (remaining <= Duration.zero) {
          return miss(_PreloadStatus.insufficientBudget);
        }
        DanmuMatchFetchResult? result;
        if (bound != null) {
          if (!bound.isManual) {
            DanmuMatchService.guardAutomaticLookup(run, _titles(item, identity, null), identity.episodeNumber);
          }
          result = await client.fetchBinding(bound,
              execution: run, budget: remaining);
        } else {
          result = await _runSeriesOrTitleDanmakuMatch(
            execution: run,
            pipeline: pipeline,
            seriesKey: key.mediaCanonicalId.toLowerCase(),
            fileName: _matchName(item, identity),
            fileHash16Mb: null,
            fileSizeBytes: 0,
            mediaTitle: identity.series.title,
            episodeNumber: identity.episodeNumber,
            context: _titles(item, identity, null),
            budget: remaining,
            preloadClient: client,
            preloadItem: item,
            current: allowed,
          );
        }
        if (!allowed()) return miss(_PreloadStatus.cancelled);
        if (result == null || result.comments.isEmpty) {
          return miss(
            timer.elapsed >= budget
                ? _PreloadStatus.insufficientBudget
                : _PreloadStatus.noMatch,
          );
        }
        return (status: _PreloadStatus.success, bound: bound, result: result);
      } on TimeoutException {
        return miss(_PreloadStatus.insufficientBudget);
      } catch (_) {
        return miss(_PreloadStatus.startupFailed);
      } finally {
        if (!ready.isCompleted) ready.complete(false);
      }
    }

    _preload = (
      key: key,
      current: current,
      adopt: (next) => owner = next,
      run: run,
      archive: archive,
      ready: ready.future,
      work: fetch(),
    );
  }

  Future<DanmuMatchFetchResult?> _fetchBinding(
    VelaDanmakuPipeline pipeline, DanmakuEpisodeBinding binding,
    DanmuMatchRun execution, Duration budget,
  ) async {
    final client = pipeline.sidecarLifecycle;
    if (client is DanmuApiSidecarClient) {
      return client.fetchBinding(binding, execution: execution, budget: budget);
    }
    // Non-sidecar backends own their own (stable) identifier namespace.
    final comments = await pipeline.fetchSidecarComments(binding.episodeId,
        execution: execution, serverUrl: binding.serverUrl, timeoutOverride: budget);
    return DanmuMatchFetchResult(label: binding.label, episodeId: binding.episodeId,
        comments: comments, serverUrl: binding.serverUrl, serverLabel: binding.serverLabel);
  }

  Future<DanmuMatchFetchResult?> _runSeriesOrTitleDanmakuMatch({
    DanmuMatchRun? execution,
    required VelaDanmakuPipeline pipeline,
    required String seriesKey,
    required String fileName,
    required String? fileHash16Mb,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required DanmuSearchContext context,
    required Duration budget,
    DanmuApiSidecarClient? preloadClient,
    MediaItem? preloadItem,
    bool Function()? current,
  }) async {
    execution ??= _startMatch(current);
    final startedAt = DateTime.now();
    DanmuMatchFetchResult? matched;
    final bindingStore = _seriesBindingStore;
    if (episodeNumber != null &&
        episodeNumber > 0 &&
        bindingStore != null &&
        seriesKey.isNotEmpty) {
      final seriesBinding = _seriesFor(seriesKey, context);
      final target = seriesBinding == null
          ? null
          : context.mapped(seriesBinding, episodeNumber);
      if (seriesBinding != null &&
          target != null &&
          !seriesBinding.isExpired(_clock())) {
        final lifecycle = pipeline.sidecarLifecycle;
        final direct = preloadClient ??
            (lifecycle is DanmuApiSidecarClient
                ? lifecycle : null);
        if (!seriesBinding.isManual) {
          DanmuMatchService.guardAutomaticLookup(execution, context, episodeNumber);
        }
        matched = direct != null
            ? await direct.fetchEpisodeByBangumiId(
                execution: execution,
                labelOffset: seriesBinding.labelOffset,
                sourceId: 'danmu_api',
                bangumiId: seriesBinding.catalogId,
                episodeNumber: target,
                bangumiTitle: seriesBinding.bangumiTitle,
                serverUrl: seriesBinding.serverUrl,
                serverLabel: seriesBinding.serverLabel,
                deadlineOverride: budget,
              )
            : await pipeline.fetchSeriesBoundSidecarEpisode(
                execution: execution,
                bangumiId: seriesBinding.bangumiId,
                episodeNumber: target,
                bangumiTitle: seriesBinding.bangumiTitle,
                serverUrl: seriesBinding.serverUrl,
                serverLabel: seriesBinding.serverLabel,
                deadlineOverride: budget,
              );
        if (seriesBinding.isManual) return matched;
        final requiredFeature = context.requiredFeature(episodeNumber);
        if (requiredFeature != null && matched?.verifiedFeature != requiredFeature) matched = null;
        if (execution.rateLimited) return matched;
      }
    }
    if (matched == null || matched.comments.isEmpty) {
      final elapsed = DateTime.now().difference(startedAt);
      final remaining = budget - elapsed;
      if (remaining > Duration.zero) {
        if (!execution.active || current?.call() == false) return null;
        context = context.withBudget(remaining);
        if (preloadClient != null) {
          return preloadClient.matchAndFetch(
            execution: execution,
            sourceId: 'danmu_api',
            fileName: fileName,
            videoDurationSeconds: 0,
            fallbackTitle: mediaTitle,
            fallbackEpisodeNumber: episodeNumber,
            fallbackSeasonNumber: int.tryParse(
              preloadItem?.metadata['seasonNumber'] ?? '',
            ),
            context: context,
            deadlineOverride: remaining,
          );
        }
        matched = await pipeline.matchSidecarEpisode(
          execution: execution,
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          fallbackTitle: mediaTitle,
          fallbackEpisodeNumber: episodeNumber,
          context: context,
          deadlineOverride: remaining,
        );
      }
    }
    return matched;
  }

  static final _onlineLocator = RegExp(
    r'^(?:vela-stream|https?)://',
    caseSensitive: false,
  );

  static bool isOnline(MediaItem item) =>
      item.kind == MediaSourceKind.communityExtension ||
      _onlineLocator.hasMatch(item.locator);

  static int? _subject(MediaIdentity series) {
    final raw = series.externalIds['bangumi'] ?? series.canonicalId;
    final digits = RegExp(r'^(?:bangumi:)?([0-9]+)$').firstMatch(raw.trim());
    final id = series.bangumiId ?? int.tryParse(digits?[1] ?? '');
    return id != null && id > 0 ? id : null;
  }

  // A library projection wins over subject-level fallback. Never change the
  // stream partition / recent locator just to share comments and preferences.
  static String seriesIdFor(MediaItem? item, MediaEpisodeIdentity? identity) {
    final series = identity?.series;
    // Library root IDs may be opaque and must remain byte-for-byte stable.
    final library = series?.librarySeriesId?.trim();
    if (library != null && library.isNotEmpty) return library;
    if (series != null) {
      final id = _subject(series);
      if (id != null) return 'bangumi:$id';
    }
    return _resolvedSeriesId(item, identity);
  }

  static String _seriesKeyFor(
    MediaItem item,
    MediaEpisodeIdentity? identity, {
    required String fallbackTitle,
  }) => identity != null
      ? seriesIdFor(item, identity).toLowerCase()
      : DisplayInfoCoordinator.seriesKeyFor(
          item,
          identity,
          fallbackTitle: fallbackTitle,
        );

  static String _digits(int n) => n.toString().padLeft(2, '0');

  static DanmakuBindingKey _key(
    MediaItem? item,
    MediaEpisodeIdentity? identity,
  ) {
    final seriesId = seriesIdFor(item, identity);
    final raw = identity?.episodeKey ?? item?.id ?? 'default-session';
    var episode = item?.metadata['danmakuEpisodeKey'] ?? raw;
    final local = int.tryParse(item?.metadata['seasonEpisodeNumber'] ?? '');
    final number = local ?? identity?.episodeNumber;
    if (item != null &&
        number != null &&
        number > 0 &&
        item.metadata['nonMain'] != 'true' &&
        item.metadata['danmakuEpisodeKey'] == null &&
        ((local != null && RegExp(r'^s\d+e\d+$', caseSensitive: false).hasMatch(raw)) ||
            RegExp(r'^bangumi:[0-9]+:ep:[0-9]+$').hasMatch(raw) ||
            (seriesId.startsWith('bangumi:') &&
                (raw.startsWith('md5-') || raw.startsWith('local-'))))) {
      final season =
          int.tryParse(item.metadata['seasonNumber'] ?? '') ??
          (isOnline(item)
              ? null
              : MediaTitleSanitizer.parseFilename(
                  p.basenameWithoutExtension(item.locator),
                ).seasonNumber) ??
          1;
      episode = 's${_digits(season)}e${_digits(number)}';
    }
    return DanmakuBindingKey(mediaCanonicalId: seriesId, episodeKey: episode);
  }

  static String _matchName(MediaItem item, MediaEpisodeIdentity? identity) {
    if (!isOnline(item)) return p.basenameWithoutExtension(item.locator);
    final title = (identity?.series.title ?? item.displayTitle).trim();
    final season = int.tryParse(item.metadata['seasonNumber'] ?? '');
    final number =
        int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ??
        identity?.episodeNumber;
    if (number == null || season == null || title.isEmpty) return title;
    return '$title S${_digits(season)}E${_digits(number)}';
  }

  @visibleForTesting
  static DanmuSearchContext streamTitles(MediaItem item) => _titles(item, null, null);

  static DanmuSearchContext _titles(
    MediaItem item,
    MediaEpisodeIdentity? identity,
    MediaDisplayInfo? info,
  ) {
    final online = isOnline(item);
    final counts = [
      int.tryParse(item.metadata['subjectEpisodeCount'] ?? ''),
      int.tryParse(item.metadata['mainEpisodeCount'] ?? ''),
    ].nonNulls.where((n) => n > 0);
    final count = !online || counts.isEmpty ? null : counts.reduce((a, b) => a > b ? a : b);
    final verified = _extraTitlesFromDisplayInfo(info);
    final names = <String>{
      if (online && identity != null) identity.series.title.trim(),
      ...verified,
      if (identity?.series.librarySeriesId != null) identity!.series.title.trim(),
      item.metadata['originalTitle']?.trim() ?? '',
      for (final entry in [
        ...item.metadata.entries,
        ...?identity?.series.externalIds.entries,
      ])
        if (entry.key.startsWith('alias_auto_')) entry.value.trim(),
    };
    try {
      final aliases = jsonDecode(item.metadata['aliases'] ?? '[]');
      if (aliases is List) {
        names.addAll(aliases.whereType<String>().map((s) => s.trim()));
      }
    } on FormatException {
      // A malformed optional alias cannot invalidate the primary title.
    }
    names.remove('');
    final raw = _matchName(item, identity);
    final edition = DanmuSearchTerms.edition(identity?.series.title ?? raw);
    final file = MediaTitleSanitizer.parseFilename(raw);
    final part = int.tryParse(item.metadata['partNumber'] ?? '') ?? edition.part;
    final episodeTitle = identity?.episodeTitle ?? item.displayTitle;
    final keySeason = RegExp(
      r'^s([0-9]+)e[0-9]+$',
      caseSensitive: false,
    ).firstMatch(identity?.episodeKey ?? '')?[1];
    return DanmuSearchContext(
      names,
      title: names.firstOrNull ?? identity?.series.title ?? file.cleanSeriesTitle,
      originalTitle: (verified.isEmpty ? null : info?.originalTitle) ??
          item.metadata['originalTitle'] ?? '',
      bangumiId: info?.bangumiSubjectId ?? (identity == null ? null : _subject(identity.series)),
      year: RegExp(r'^\d{4}$').hasMatch(item.metadata['year'] ?? '')
          ? int.parse(item.metadata['year']!) : null,
      absolute: int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
          (online && !item.metadata.containsKey('seasonEpisodeNumber')
              ? identity?.episodeNumber : null),
      seasonEpisode: int.tryParse(item.metadata['seasonEpisodeNumber'] ?? ''),
      season:
          int.tryParse(item.metadata['seasonNumber'] ?? '') ??
          (part == null ? file.seasonNumber : null) ??
          edition.season ??
          int.tryParse(keySeason ?? ''),
      part: part,
      complete: item.metadata['catalogComplete'] == 'true',
      online: online,
      isMovie: online && item.metadata['isMovie'] == 'true',
      isSpecial: online && item.metadata['isSpecial'] == 'true',
      singleFeature: count == 1 && item.metadata['singleFeature'] == 'true',
      mainEpisodeCount: count,
      nonMain:
          item.metadata['nonMain'] == 'true' ||
          RegExp(r'^sp[_-]', caseSensitive: false).hasMatch(identity?.episodeKey ?? '') ||
          DanmuSearchTerms.special.hasMatch('$episodeTitle $raw'),
      episodeTitle: episodeTitle,
    );
  }

  static String _resolvedSeriesId(
    MediaItem? item,
    MediaEpisodeIdentity? identity,
  ) {
    final canonical = identity?.series.canonicalId.trim() ?? '';
    if (canonical.isNotEmpty) return canonical;
    final itemId = item?.id.trim() ?? '';
    if (itemId.isNotEmpty) return itemId;
    return 'default-media';
  }

  Future<void> _loadDanmakuForCurrent(MediaItem item, int generation) async {
    _danmakuLoadStartedForCurrentItem = true;
    final timing = StartupTimingRecorder.instance;
    timing.milestone('load');
    final identity = _currentIdentity;
    final bindingKey = _key(item, identity);
    final pending = _preload;
    final preload =
        isOnline(item) &&
            pending != null &&
            pending.key == bindingKey &&
            pending.current()
        ? pending
        : null;
    bool current() => _isCurrentMediaSession(generation);
    if (preload != null) {
      _preload = null;
      _automaticRun = preload.run;
      preload.adopt(() => current() && identical(_automaticRun, preload.run));
    } else if (pending != null && !pending.current()) {
      discardStreamPreload();
    }
    _StreamPool? prefetched;
    final previousLoad = _danmakuAutoLoad.currentGeneration;
    bool canStart() =>
        current() && previousLoad == _danmakuAutoLoad.currentGeneration;
    final episodeKey = bindingKey.episodeKey;
    String? sidecarPath;
    final fileSize = isOnline(item) ? 0 : _safeFileLengthSync(item.locator);

    final provider = mediaProvider;
    if (!isOnline(item) && provider is LocalFileMediaSourceProvider) {
      sidecarPath = await provider.findSiblingDanmakuSidecar(item.locator);
    }
    if (!canStart()) return;

    // Identity resolution can still be in flight when the first media opens;
    // fall back to filename parsing so the danmaku match always receives the
    // absolute episode number (season mapping depends on it).
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      _matchName(item, identity),
    );

    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline) {
      final res = await danmakuPipeline.loadForEpisode(
        episodeKey: episodeKey,
        localSidecarPath: sidecarPath,
        mediaTitle: identity?.series.title ?? item.displayTitle,
        episodeNumber: isOnline(item)
            ? identity?.episodeNumber
            : identity?.episodeIndex,
      );
      if (!_isCurrentMediaSession(generation)) return;
      _danmakuSources = res.sources;
      _densityBuckets = res.densityBuckets;
      if (!_disposed) _onChanged();
      return;
    }

    var restoreKey = bindingKey;
    if (identity != null && (isOnline(item) || _subject(identity.series) != null)) {
      final hit =
          await (preload?.archive ??
              _findStreamArchive(pipeline, item, identity, bindingKey, canStart));
      if (!canStart()) return;
      if (hit != null) restoreKey = hit;
    }

    final mediaTitle = identity?.series.title ?? parsedName.title;
    // An unnumbered movie also gets playlist index 1. Passing that as an
    // episode number would skip the dedicated feature-film search path.
    final episodeNumber = identity?.episodeNumber ??
        int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ??
        int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
        parsedName.episodeNumber;
    final fileName = _matchName(item, identity);
    final seriesKey = _seriesKeyFor(
      item,
      identity,
      fallbackTitle: parsedName.title,
    );
    final context = _titles(
      item,
      identity,
      _displayInfoForItem(item, identity),
    );

    final bindingStore = _danmakuBindingCache;
    if (bindingStore is DiskDanmakuBindingStore && identity != null) {
      await bindingStore.load();
      if (!canStart()) return;
      final existing = bindingStore.confirmed(bindingKey);
      if (existing != null && !existing.isManual &&
          (bindingStore.conflictsWithSubject(bindingKey, _subject(identity.series)) ||
              !DanmuSearchTerms.yearCompatible(
                existing.bangumiTitle ?? existing.label.split(' · ').first, context.year))) {
        await bindingStore.remove(bindingKey);
        if (!canStart()) return;
        final oldSeries = _seriesBindingStore?.getSeries(DanmakuSeriesBinding.scopedKey(
            seriesKey, context.season, context.part));
        if (oldSeries != null && !oldSeries.isManual) {
          await bindingStore.removeSeries(oldSeries.storageKey);
        }
        if (!canStart()) return;
        await pipeline.invalidateRemoteArchives(keys: {bindingKey},
            includes: (_) => false, protected: (key) => bindingStore.get(key)?.isManual == true);
      } else {
        await bindingStore.resolveInherited(key: bindingKey, identity: identity);
      }
      if (!canStart()) return;
    }

    // A later calibration supersedes earlier automatic choices for the
    // covered episodes only. Explicit single-episode choices still win.
    final calibrated = _seriesFor(seriesKey, context);
    final number = context.absolute ?? context.seasonEpisode ?? episodeNumber;
    final hasMappedSeries = calibrated != null &&
        !calibrated.isExpired(_clock()) &&
        number != null &&
        context.mapped(calibrated, number) != null;
    final calibratedAt = hasMappedSeries && calibrated.isManual
        ? calibrated.updatedAt
        : null;
    if (calibratedAt != null) {
      final existing = bindingStore.get(bindingKey);
      if (existing != null && !existing.isManual && existing.updatedAt.isBefore(calibratedAt)) {
        await bindingStore.remove(bindingKey);
        if (!canStart()) return;
      }
    }

    // Ruling 1A: Never unconditionally warm up the sidecar here; check offline
    // archives first in Phase 1 before deciding if any network work is needed.
    var localReportedEmpty = false;
    var remoteReportedEmpty = false;
    var warmupSettled = false;
    DanmakuEpisodeBinding? originalManual;
    var partialTriggered = false;
    DanmuMatchFetchResult? autoMatchedResult;
    final decisionCompleter = Completer<OfflineArchiveRestoreDecision?>();
    DanmakuVersionFence? postLocalFence;

    void onUpdate(DanmakuAutoLoadUpdate update) {
      if (!current()) return;
      if (update.generation != _danmakuAutoLoad.currentGeneration) return;

      switch (update.phase) {
        case DanmakuAutoLoadPhase.localReady:
          // The pipeline publishes the local sources before the remote phase.
          if (!update.hasAnyExternalSource) localReportedEmpty = true;
          final decision = pipeline.lastRestoreDecision;
          if (isOnline(item) &&
              decision?.status == OfflineArchiveRestoreStatus.freshComplete) {
            return;
          }
          final fence = postLocalFence;
          // An archive hit must never wake the sidecar or delay publication.
          if (decision != null &&
              !decision.needsFirstScreenRemote &&
              !decision.shouldOpportunisticallyRefresh &&
              pipeline.sidecarLifecycle?.state == SidecarLifecycleState.running) {
            unawaited(_supplementIfSparse(
              pipeline, item, bindingKey, generation, update.generation,
            ));
          }
          if (decision != null &&
              !decision.needsFirstScreenRemote &&
              decision.shouldOpportunisticallyRefresh &&
              fence != null) {
            unawaited(
              _triggerOpportunisticSwrRefresh(
                pipeline: pipeline,
                item: item,
                sessionGeneration: generation,
                fence: fence,
                decision: decision,
                bindingKey: bindingKey,
                seriesKey: seriesKey,
                fileName: fileName,
                identity: _currentIdentity ?? identity,
                fileSizeBytes: fileSize,
                mediaTitle: mediaTitle,
                episodeNumber: episodeNumber,
                context: context,
              ),
            );
          }

        case DanmakuAutoLoadPhase.remoteSupplemented:
          final remote = update.remoteSnapshot;
          if (remote == null) return;
          final fence = postLocalFence;
          if (fence != null && !pipeline.matchesFence(fence)) return;
          final matchedMeta = remote.fromBindingCache ? null : autoMatchedResult;
          if (matchedMeta != null) {
            unawaited(
              _persistAutoDanmakuBindings(
                item: item,
                identity: _currentIdentity,
                bindingKey: bindingKey,
                fallbackTitle: parsedName.title,
                matched: matchedMeta,
                generation: update.generation,
              ),
            );
          }
          unawaited(
            _applyRemoteDanmaku(
              pipeline,
              item,
              remote,
              sessionGeneration: generation,
              loadGeneration: update.generation,
              bindingKey: bindingKey,
              matched: matchedMeta,
              fence: fence,
              bangumiId: matchedMeta?.bangumiId,
              bangumiTitle: matchedMeta?.bangumiTitle,
            ),
          );

        case DanmakuAutoLoadPhase.completed:
          _loadingHint?.cancel();
          _loadingHint = null;
          // The remote pool is merged exactly once, in `remoteSupplemented`;
          // re-applying it here would rebuild the timeline a second time.
          if (!update.hasAnyExternalSource) remoteReportedEmpty = true;
          final manualRecovery =
              update.remoteTimedOut &&
              !warmupSettled &&
              originalManual != null &&
              !_hasMatchedRemoteDanmaku(pipeline);
          if (pipeline.totalMergedCount > 0 && !manualRecovery) {
            if (!_localDanmakuHintShown) {
              _localDanmakuHintShown = true;
              final sources = pipeline.currentSources
                  .where((s) => s.sourceId != 'user_local' && s.commentCount > 0)
                  .toList(growable: false);
              final preview = autoMatchedResult?.trusted == false;
              final first = pipeline.mergedComments.firstOrNull?.timestamp;
              final quietOpening = isOnline(item) && first != null &&
                  first - _readInterpolatedPosition() > const Duration(seconds: 12);
              _publishToast(
                preview ? '弹幕匹配待确认 · 仅本集预览' : '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
                subtitle: quietOpening
                    ? '首条弹幕在 ${_digits(first.inMinutes)}:${_digits(first.inSeconds % 60)}'
                    : sources.firstOrNull?.label,
                kind: preview ? VelaToastKind.info : VelaToastKind.success,
              );
            }
          } else if ((manualRecovery ||
                  localReportedEmpty && remoteReportedEmpty) &&
              pipeline.canQuerySidecar &&
              pipeline.isSourceEnabled('danmu_api') &&
              (pipeline.lastRestoreDecision?.needsFirstScreenRemote ?? true)) {
            // Both phases came back with nothing. `canQuerySidecar` only proves
            // an endpoint is *configured*, so reachability still has to be
            // confirmed asynchronously before offering manual search.
            final starvedByWarmup = update.remoteTimedOut && !warmupSettled;
            unawaited(
              _promptManualDanmakuSearchWhenSidecarReady(
                pipeline: pipeline,
                item: item,
                generation: update.generation,
                sessionGeneration: generation,
                originalManual: originalManual,
                canRecoverFromWarmupTimeout: starvedByWarmup,
                seriesKey: seriesKey,
                bindingKey: bindingKey,
                fileName: fileName,
                fileHash16Mb: identity?.partialFileHash16Mb,
                fileSizeBytes: fileSize,
                mediaTitle: mediaTitle,
                episodeNumber: episodeNumber,
                parsedTitle: parsedName.title,
              ),
            );
          }
      }
    }

    final measurement = _firstMeasured;
    bool confirmedSingle(DanmuSearchContext target) => calibratedAt == null &&
        target.online && target.complete && target.singleFeature &&
        !target.vetoesFeature(episodeNumber);

    Future<int?> measuredFor(DanmuMatchFetchResult? result, Duration Function() remaining,
        DanmuMatchRun run, DanmakuVersionFence fence) async {
      bool active() => current() && identical(measurement, _firstMeasured) &&
          run.active && pipeline.matchesFence(fence) && remaining() > Duration.zero &&
          bindingStore.get(bindingKey)?.isManual != true;
      if (!active()) return null;
      final seconds = await measurement.future.timeout(remaining(), onTimeout: () => 0);
      if (!active() || seconds <= 0) return null;
      if (result != null && result.verifiedFeature &&
          !DanmuSearchService.featureDurationAgrees(DanmuMatchService.featureDuration(result), seconds)) {
        return null;
      }
      return seconds;
    }

    late final DanmakuAutoLoadHandle handle;
    handle = _danmakuAutoLoad.startLoad(
      bindingKey: bindingKey,
      loadLocal: () async {
        try {
          pipeline.prepareEpisodeContext(
            personalKey: bindingKey,
            calibratedAt: calibratedAt,
            bindingForRestore: () => _danmakuBindingCache.get(bindingKey),
            subjectId: identity == null ? null : _subject(identity.series),
            releaseYear: context.year,
            mediaCanonicalId: restoreKey.mediaCanonicalId,
          );
          final res = await pipeline.loadLocalOnly(
            episodeKey: restoreKey.episodeKey,
            localSidecarPath: sidecarPath,
            mediaDuration: _playbackState.duration,
          );
          if (_isCurrentMediaSession(generation)) {
            timing.milestone('local', count: res.totalMergedCount);
          }
          postLocalFence = pipeline.currentFence;
          if (!decisionCompleter.isCompleted) {
            decisionCompleter.complete(pipeline.lastRestoreDecision);
          }
          return DanmakuLocalLoadSnapshot(
            hasExternalSidecar:
                pipeline.hasLocalFileSidecar || pipeline.hasMatchedExternalSource,
            totalMergedCount: res.totalMergedCount,
          );
        } catch (_) {
          if (!decisionCompleter.isCompleted) {
            decisionCompleter.complete(null);
          }
          rethrow;
        }
      },
      queryRemote: pipeline.canQuerySidecar,
      prepareRemote: () async {
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        bool valid() =>
            current() &&
            handle.generation == _danmakuAutoLoad.currentGeneration &&
            pipeline.canQuerySidecar &&
            fence != null &&
            pipeline.matchesFence(fence);
        if (!valid() || decision == null || !decision.needsFirstScreenRemote) {
          return false;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          return true;
        }
        final entry = _danmakuBindingCache.get(bindingKey);
        if (entry != null && entry.isManual && !entry.isExpired(_clock())) {
          originalManual = entry;
        }
        if (isOnline(item) && pipeline.totalMergedCount == 0) {
          _loadingHint = Timer(const Duration(milliseconds: 1500), () {
            if (valid() && _danmakuVisible && pipeline.totalMergedCount == 0) {
              _publishToast('正在加载弹幕…');
            }
          });
        }
        if (await preload?.ready ?? false) {
          warmupSettled = true;
          return valid();
        }
        if (!valid()) return false;
        timing.milestone('sidecarStart');
        final ok = await pipeline.ensureSidecarAvailable();
        warmupSettled = true;
        if (!ok || !valid()) return false;
        timing.milestone('sidecarReady');
        return true;
      },
      joinPreload: preload == null ? null : () async {
        // Avoid reissuing a verified catalogue + comment pair just because
        // it outlasts the short join used for speculative title searches.
        final wait = hasMappedSeries
            ? const Duration(seconds: 2)
            : const Duration(milliseconds: 750);
        prefetched = await preload.work.then<_StreamPool?>((v) => v)
            .timeout(wait, onTimeout: () => null);
        if (prefetched == null) {
          preload.run.cancel();
          preload.adopt(() => false);
        }
      },
      allowBoundFallback: () => _rateLimitedGeneration != handle.generation,
      fetchBoundRemote: (binding, remainingBudget) async {
        final elapsed = Stopwatch()..start();
        Duration remaining() => remainingBudget - elapsed.elapsed;
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        if (!current() ||
            decision == null ||
            !decision.needsFirstScreenRemote ||
            fence == null ||
            !pipeline.matchesFence(fence)) {
          return null;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          if (!partialTriggered) {
            partialTriggered = true;
            await _fetchPartialMissingSources(
              pipeline: pipeline,
              item: item,
              fence: fence,
              decision: decision,
              bindingKey: bindingKey,
              seriesKey: seriesKey,
              fileName: fileName,
              identity: _currentIdentity ?? identity,
              fileSizeBytes: fileSize,
              mediaTitle: mediaTitle,
              episodeNumber: episodeNumber,
              context: context,
              budget: remaining(),
              sessionGeneration: generation,
            );
          }
          return null;
        }
        if (!current() || !pipeline.matchesFence(fence) || remaining() <= Duration.zero) return null;
        final cached = prefetched?.status == _PreloadStatus.success
            ? prefetched?.result
            : null;
        final execution = _startMatch(() =>
            current() && handle.generation == _danmakuAutoLoad.currentGeneration &&
            pipeline.matchesFence(fence));
        DanmuMatchFetchResult? result;
        try {
          if (identical(prefetched?.bound, binding) && cached != null) {
            result = cached;
          } else {
            pipeline.recordFirstScreenRemoteRequest();
            if (!binding.isManual) {
              DanmuMatchService.guardAutomaticLookup(execution, context, episodeNumber);
            }
            result = await _fetchBinding(pipeline, binding, execution, remaining());
          }
        } finally {
          if (execution.active && execution.rateLimited) {
            _rateLimitedGeneration = handle.generation;
          }
        }
        // Returning a miss here enters the ordinary measured auto-match
        // path. A provisional TV binding must never publish before it.
        if (!binding.isManual && result != null &&
            (result.verifiedFeature ? DanmuMatchService.featureDuration(result) != null
                : confirmedSingle(context))) {
          final seconds = await measuredFor(result, remaining, execution, fence);
          if (seconds == null || (!result.verifiedFeature && seconds >= 2700)) return null;
        }
        if (result?.promotion != null && _measuredSeconds > 0) {
          result = await DanmuMatchService.recheckPromotion(result!, _measuredSeconds,
              () => current() && execution.active && pipeline.matchesFence(fence));
        }
        final requiredFeature = context.requiredFeature(episodeNumber);
        if (!execution.active || result == null || result.comments.isEmpty ||
            (!binding.isManual && requiredFeature != null && result.verifiedFeature != requiredFeature)) {
          return null;
        }
        _scheduleExtraMissingAndStaleRefresh(
          pipeline: pipeline,
          item: item,
          sessionGeneration: generation,
          fence: fence,
          decision: decision,
          bindingKey: bindingKey,
          seriesKey: seriesKey,
          fileName: fileName,
          identity: _currentIdentity ?? identity,
          fileSizeBytes: fileSize,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: context,
          budget: remaining(),
          boundEpisode: binding,
        );
        return DanmakuRemoteFetchSnapshot(
          episodeId: result.episodeId,
          label: result.label,
          serverUrl: binding.serverUrl,
          serverLabel: binding.serverLabel,
          comments: result.comments,
          fromBindingCache: true,
        );
      },
      autoMatchRemote: (remainingBudget) async {
        final elapsed = Stopwatch()..start();
        Duration remaining() => remainingBudget - elapsed.elapsed;
        final decision = await decisionCompleter.future;
        final fence = postLocalFence;
        if (!current() ||
            decision == null ||
            !decision.needsFirstScreenRemote ||
            fence == null ||
            !pipeline.matchesFence(fence)) {
          return null;
        }
        if (!decision.missingEnabledSourceIds.contains('danmu_api')) {
          if (!partialTriggered) {
            partialTriggered = true;
            await _fetchPartialMissingSources(
              pipeline: pipeline,
              item: item,
              fence: fence,
              decision: decision,
              bindingKey: bindingKey,
              seriesKey: seriesKey,
              fileName: fileName,
              identity: _currentIdentity ?? identity,
              fileSizeBytes: fileSize,
              mediaTitle: mediaTitle,
              episodeNumber: episodeNumber,
              context: context,
              budget: remaining(),
              sessionGeneration: generation,
            );
          }
          return null;
        }
        if (!current() || !pipeline.matchesFence(fence) || remaining() <= Duration.zero) return null;
        pipeline.recordFirstScreenRemoteRequest();
        final usePreload =
            prefetched != null &&
            prefetched?.status == _PreloadStatus.success &&
            prefetched?.bound == null &&
            prefetched?.result?.comments.isNotEmpty == true;
        final activeIdentity = _currentIdentity ?? identity;
        final currentExtra = _titles(
          item,
          activeIdentity,
          _displayInfoForItem(item, activeIdentity),
        );
        final resolvedExtra = currentExtra.aliases.isNotEmpty
            ? currentExtra
            : context;
        final effectiveTitle = resolvedExtra.aliases.isNotEmpty
            ? resolvedExtra.aliases.first
            : mediaTitle;
        final matchBudget = remaining();
        if (matchBudget <= Duration.zero) return null;
        final execution = usePreload
            ? preload!.run
            : _startMatch(() => current() &&
                handle.generation == _danmakuAutoLoad.currentGeneration &&
                pipeline.matchesFence(fence));
        final unknownFeature = confirmedSingle(resolvedExtra);
        final startedWithoutDuration = usePreload || !measurement.isCompleted;
        var matched = usePreload
            ? prefetched?.result
            : await _runSeriesOrTitleDanmakuMatch(
                execution: execution,
                current: current,
                pipeline: pipeline,
                seriesKey: seriesKey,
                fileName: fileName,
                fileHash16Mb: activeIdentity?.partialFileHash16Mb,
                fileSizeBytes: fileSize,
                mediaTitle: effectiveTitle,
                episodeNumber: episodeNumber,
                context: resolvedExtra,
                budget: matchBudget,
              );
        final timedFeature = matched != null && matched.verifiedFeature &&
            DanmuMatchService.featureDuration(matched) != null;
        if (calibratedAt == null && (timedFeature ||
            (unknownFeature && matched?.verifiedFeature != true &&
                (matched != null || startedWithoutDuration)))) {
          final seconds = await measuredFor(matched, remaining, execution, fence);
          if (seconds == null) return null;
          if (matched?.verifiedFeature != true && seconds >= 2700) {
            // A confirmed TV match at zero seconds is still provisional.
            // Bypass automatic series lookup and never fall back to that TV
            // identity if the measured feature search misses.
            if (_retriedFeature || execution.rateLimited) return null;
            _retriedFeature = true;
            final retryBudget = remaining();
            matched = await pipeline.matchSidecarEpisode(
              execution: execution,
              fileName: fileName, fileHash16Mb: activeIdentity?.partialFileHash16Mb,
              fileSizeBytes: fileSize, fallbackTitle: effectiveTitle, fallbackEpisodeNumber: episodeNumber,
              context: resolvedExtra.withBudget(retryBudget), deadlineOverride: retryBudget,
            );
            if (await measuredFor(matched, remaining, execution, fence) == null) return null;
          }
        }
        if (matched?.promotion != null && _measuredSeconds > 0) {
          matched = await DanmuMatchService.recheckPromotion(matched!, _measuredSeconds,
              () => current() && execution.active && identical(measurement, _firstMeasured) &&
                  pipeline.matchesFence(fence));
        }
        if (current() && pipeline.matchesFence(fence) && execution.rateLimited) {
          _rateLimitedGeneration = handle.generation;
        }
        if (!current() ||
            !pipeline.matchesFence(fence) ||
            matched == null ||
            (unknownFeature && _measuredSeconds >= 2700 && !matched.verifiedFeature) ||
            matched.comments.isEmpty) {
          return null;
        }
        timing.milestone('matched', count: matched.comments.length,
            fetchMs: matched.quality?.latencyMs);
        autoMatchedResult = matched;
        _scheduleExtraMissingAndStaleRefresh(
          pipeline: pipeline,
          item: item,
          sessionGeneration: generation,
          fence: fence,
          decision: decision,
          bindingKey: bindingKey,
          seriesKey: seriesKey,
          fileName: fileName,
          identity: activeIdentity,
          fileSizeBytes: fileSize,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: resolvedExtra,
          budget: remaining(),
        );
        return DanmakuRemoteFetchSnapshot(
          persistBinding: false, // Session writes once with identity evidence.
          episodeId: matched.episodeId,
          label: matched.label,
          serverUrl: matched.serverUrl,
          serverLabel: matched.serverLabel,
          comments: matched.comments,
        );
      },
      onUpdate: onUpdate,
    );
    await handle.completed;
  }

  DanmuMatchRun _archiveRun(VelaDanmakuPipeline pipeline, DanmakuVersionFence fence,
      int generation, DanmakuBindingKey key, String seriesKey, DanmuSearchContext context,
      int? episode) {
    final run = DanmuMatchRun(isCurrent: () =>
        _isCurrentMediaSession(generation) && pipeline.matchesFence(fence));
    if (_danmakuBindingCache.get(key)?.isManual != true &&
        _seriesFor(seriesKey, context)?.isManual != true) {
      DanmuMatchService.guardAutomaticLookup(run, context, episode, seconds: () => _measuredSeconds);
    }
    return run;
  }

  Future<void> _fetchPartialMissingSources({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required DanmakuVersionFence fence,
    required OfflineArchiveRestoreDecision decision,
    required DanmakuBindingKey bindingKey,
    required String seriesKey,
    required String fileName,
    required MediaEpisodeIdentity? identity,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required DanmuSearchContext context,
    required Duration budget,
    required int sessionGeneration,
  }) async {
    if (budget <= Duration.zero || decision.missingEnabledSourceIds.isEmpty ||
        !_isCurrentMediaSession(sessionGeneration) ||
        !pipeline.matchesFence(fence)) {
      return;
    }
    await pipeline.refreshArchiveSources(
      execution: _archiveRun(pipeline, fence, sessionGeneration, bindingKey, seriesKey, context, episodeNumber),
      sourceIds: decision.missingEnabledSourceIds,
      isOpportunistic: false,
      fence: fence,
      episodeKey: bindingKey.episodeKey,
      mediaCanonicalId: bindingKey.mediaCanonicalId,
      boundEpisode: bindingKey.isValid ? _danmakuBindingCache.get(bindingKey) : null,
      seriesBinding: _seriesFor(seriesKey, context),
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSizeBytes,
      mediaTitle: mediaTitle,
      episodeNumber: episodeNumber,
      context: context,
      timeoutOverride: budget,
      allowSidecarWakeup: true,
    );
    if (_isCurrentMediaSession(sessionGeneration) &&
        pipeline.matchesFence(fence) &&
        decision.staleSourceIds.isNotEmpty) {
      unawaited(
        _triggerOpportunisticSwrRefresh(
          pipeline: pipeline,
          item: item,
          sessionGeneration: sessionGeneration,
          fence: fence,
          decision: decision,
          bindingKey: bindingKey,
          seriesKey: seriesKey,
          fileName: fileName,
          identity: identity,
          fileSizeBytes: fileSizeBytes,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: context,
        ),
      );
    }
  }

  void _scheduleExtraMissingAndStaleRefresh({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required int sessionGeneration,
    required DanmakuVersionFence fence,
    required OfflineArchiveRestoreDecision decision,
    required DanmakuBindingKey bindingKey,
    required String seriesKey,
    required String fileName,
    required MediaEpisodeIdentity? identity,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required DanmuSearchContext context,
    required Duration budget,
    DanmakuEpisodeBinding? boundEpisode,
  }) {
    if (budget <= Duration.zero) return;
    final extraMissing = decision.missingEnabledSourceIds
        .where((id) => id != 'danmu_api')
        .toSet();
    if (extraMissing.isNotEmpty) {
      unawaited(
        pipeline.refreshArchiveSources(
          sourceIds: extraMissing,
          isOpportunistic: false,
          fence: fence,
          episodeKey: bindingKey.episodeKey,
          mediaCanonicalId: bindingKey.mediaCanonicalId,
          boundEpisode: boundEpisode,
          seriesBinding: _seriesFor(seriesKey, context),
          fileName: fileName,
          fileHash16Mb: identity?.partialFileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: context,
          timeoutOverride: budget,
          allowSidecarWakeup: false,
        ),
      );
    }
    if (decision.staleSourceIds.isNotEmpty) {
      unawaited(
        _triggerOpportunisticSwrRefresh(
          pipeline: pipeline,
          item: item,
          sessionGeneration: sessionGeneration,
          fence: fence,
          decision: decision,
          bindingKey: bindingKey,
          seriesKey: seriesKey,
          fileName: fileName,
          identity: identity,
          fileSizeBytes: fileSizeBytes,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          context: context,
        ),
      );
    }
  }

  Future<void> _triggerOpportunisticSwrRefresh({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required int sessionGeneration,
    required DanmakuVersionFence fence,
    required OfflineArchiveRestoreDecision decision,
    required DanmakuBindingKey bindingKey,
    required String seriesKey,
    required String fileName,
    required MediaEpisodeIdentity? identity,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required DanmuSearchContext context,
  }) async {
    if (decision.staleSourceIds.isEmpty ||
        !_isCurrentMediaSession(sessionGeneration) ||
        !pipeline.matchesFence(fence)) {
      return;
    }
    final load = _danmakuAutoLoad.currentGeneration;
    final refreshed = await pipeline.refreshArchiveSources(
      execution: _archiveRun(pipeline, fence, sessionGeneration, bindingKey, seriesKey, context, episodeNumber),
      sourceIds: decision.staleSourceIds,
      isOpportunistic: true,
      fence: fence,
      episodeKey: decision.bindingKey.episodeKey,
      mediaCanonicalId: decision.bindingKey.mediaCanonicalId,
      boundEpisode: bindingKey.isValid ? _danmakuBindingCache.get(bindingKey) : null,
      seriesBinding: _seriesFor(seriesKey, context),
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSizeBytes,
      mediaTitle: mediaTitle,
      episodeNumber: episodeNumber,
      context: context,
      allowSidecarWakeup: false,
    );
    if (refreshed && pipeline.matchesFence(fence) &&
        pipeline.sidecarLifecycle?.state == SidecarLifecycleState.running) {
      await _supplementIfSparse(pipeline, item, bindingKey, sessionGeneration, load);
    }
  }

  /// Offers manual search in a non-modal toast for the current episode only when
  /// the `danmu_api` sidecar really answered.
  ///
  /// [VelaDanmakuPipeline.canQuerySidecar] is a *configuration* check: it stays
  /// true when the launcher is missing or the cold start never listened. The
  /// authoritative signal is [VelaDanmakuPipeline.sidecarLastError], which every
  /// `ensureSidecarAvailable` attempt refreshes, plus one final single-flight
  /// `ensureSidecarAvailable` probe (the same call the remote phase and the
  /// manual search already use, so it never spawns a second process). A
  /// configured-but-unreachable sidecar surfaces the launch error in a toast and
  /// deliberately keeps the dialog closed.
  Future<void> _promptManualDanmakuSearchWhenSidecarReady({
    required VelaDanmakuPipeline pipeline,
    required MediaItem item,
    required int generation,
    required int sessionGeneration,
    DanmakuEpisodeBinding? originalManual,
    bool canRecoverFromWarmupTimeout = false,
    String seriesKey = '',
    required DanmakuBindingKey bindingKey,
    String fileName = '',
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String mediaTitle = '',
    int? episodeNumber,
    String parsedTitle = '',
  }) async {
    final fence = pipeline.currentFence;
    bool current() => _isCurrentMediaSession(sessionGeneration) &&
        _currentItem?.locator == item.locator &&
        generation == _danmakuAutoLoad.currentGeneration &&
        pipeline.matchesFence(fence) &&
        pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        !_hasMatchedRemoteDanmaku(pipeline);
    if (!current()) return;
    if (_rateLimitedGeneration == generation) {
      _reportRateLimit();
      return;
    }
    if (_danmakuBindingCache.get(bindingKey)?.isManual == true) {
      if (canRecoverFromWarmupTimeout && originalManual != null) {
        bool unchanged() {
          final now = _danmakuBindingCache.get(bindingKey);
          return current() &&
              now?.isManual == true &&
              now?.serverUrl == originalManual.serverUrl &&
              now?.episodeId == originalManual.episodeId;
        }

        try {
          if (await pipeline.ensureSidecarAvailable() && unchanged()) {
            final recovered = await _fetchBinding(pipeline, originalManual,
                _startMatch(unchanged), _danmakuAutoLoad.budgets.totalRemoteBudget);
            if (!unchanged()) return;
            if (recovered != null && recovered.comments.isNotEmpty) {
              await pipeline.applyRemoteComments(
                episodeKey: bindingKey.episodeKey,
                comments: recovered.comments,
                label: originalManual.label,
                serverUrl: originalManual.serverUrl,
                serverLabel: originalManual.serverLabel,
                episodeId: recovered.episodeId,
              );
              return;
            }
          }
        } catch (_) {
          // Keep the original manual binding on every failure.
        }
        if (!unchanged()) return;
      }
      if (!_reportStartupFailure()) {
        _publishToast(
          '暂时无法获取已绑定的弹幕',
          subtitle: '已保留手动绑定，请稍后重新获取',
          kind: VelaToastKind.warning,
        );
      }
      return;
    }
    // Fast path: the launch/probe already failed earlier in this load, so the
    // dialog must stay closed and no extra network work is needed.
    final reachable = pipeline.sidecarLastError.trim().isEmpty &&
        await pipeline.ensureSidecarAvailable();

    if (!current() || _danmakuBindingCache.get(bindingKey)?.isManual == true) return;

    if (!reachable) {
      if (_reportStartupFailure()) return;
      _publishToast(
        '弹幕服务启动失败',
        subtitle: '弹幕服务未就绪，请稍后重试',
        kind: VelaToastKind.warning,
      );
      return;
    }

    if (canRecoverFromWarmupTimeout) {
      final context = _titles(
        item,
        _currentIdentity,
        _displayInfoForItem(item, _currentIdentity),
      );
      final effectiveTitle =
          context.aliases.isNotEmpty ? context.aliases.first : mediaTitle;
      final execution = _startMatch(current);
      final recovered = await _runSeriesOrTitleDanmakuMatch(
        execution: execution,
        pipeline: pipeline,
        seriesKey: seriesKey,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: effectiveTitle,
        episodeNumber: episodeNumber,
        context: context,
        budget: _danmakuAutoLoad.budgets.totalRemoteBudget,
      );
      if (!current() || _danmakuBindingCache.get(bindingKey)?.isManual == true) return;
      if (execution.rateLimited) _rateLimitedGeneration = generation;
      if (recovered != null && recovered.comments.isNotEmpty) {
        await _applyRecoveredRemoteDanmaku(
          pipeline: pipeline,
          item: item,
          sessionGeneration: sessionGeneration,
          bindingKey: bindingKey,
          fence: fence,
          fallbackTitle: parsedTitle,
          matched: recovered,
          generation: generation,
        );
        return;
      }
    }

    if (_reportStartupFailure()) return;
    if (_rateLimitedGeneration == generation) {
      _reportRateLimit();
      return;
    }
    const title = '未自动匹配到弹幕';
    const subtitle = '可改用别名搜索，或通过视频链接获取弹幕';
    final actionToast = _publishActionToast;
    if (actionToast == null) {
      _publishToast(title, subtitle: subtitle, kind: VelaToastKind.warning);
      return;
    }
    final promptVersion = _danmakuSearchPromptVersion;
    actionToast(
      title,
      subtitle: subtitle,
      kind: VelaToastKind.warning,
      actionLabel: '手动搜索',
      onAction: () {
        // An outgoing toast can remain clickable while the episode changes.
        if (!current() ||
            !_mediaVisible ||
            _danmakuSearchPromptVersion != promptVersion ||
            pipeline.totalMergedCount != 0 ||
            _danmakuBindingCache.get(bindingKey)?.isManual == true) {
          return;
        }
        openManualDanmakuSearch();
      },
    );
  }

  void _reportRateLimit() {
    _publishToast(
      '弹幕请求过于频繁',
      subtitle: '请稍后重试，无需更换片名',
      kind: VelaToastKind.warning,
    );
  }

  Future<void> retryWithDisplayInfo({
    MediaEpisodeIdentity? previous,
    required MediaDisplayInfo info,
    required String rawPath,
  }) async {
    final pipeline = danmakuPipeline;
    if (_disposed ||
        pipeline is! VelaDanmakuPipeline ||
        !pipeline.isSourceEnabled('danmu_api')) {
      return;
    }
    final item = _currentItem;
    if (item == null ||
        DisplayInfoCoordinator.normalizeLocator(item.locator) !=
            DisplayInfoCoordinator.normalizeLocator(rawPath)) {
      return;
    }
    if (!_danmakuLoadStartedForCurrentItem) {
      // `_loadDanmakuForCurrent` has not started yet and will include the
      // resolved Bangumi/manual titles directly in its initial match.
      return;
    }

    final sessionGen = _mediaSessionGeneration;
    await _pendingDanmakuLoad;
    if (!_isCurrentMediaSession(sessionGen) ||
        !_danmakuLoadStartedForCurrentItem ||
        _currentItem?.locator != item.locator) {
      return;
    }
    final gen = _danmakuAutoLoad.currentGeneration;
    if (_danmakuBangumiRetryGeneration == gen ||
        _rateLimitedGeneration == gen ||
        !pipeline.canQuerySidecar ||
        !pipeline.isSourceEnabled('danmu_api')) {
      return;
    }
    final identity = _currentIdentity;
    final bindingKey = _key(item, identity);
    final oldKey = _key(item, previous ?? identity);
    final context = _titles(item, identity, info);
    if (context.aliases.isEmpty) return;
    final seriesKey = _seriesKeyFor(item, previous ?? identity, fallbackTitle: info.primaryTitle);
    final series = _seriesFor(seriesKey, context);
    final keys = {
      bindingKey,
      oldKey,
      if (pipeline.ownsPersonalKey(oldKey)) ?pipeline.lastRestoreDecision?.bindingKey,
    };
    if (series?.isManual == true ||
        keys.any((key) => _danmakuBindingCache.get(key)?.isManual == true)) {
      return;
    }
    if (_hasMatchedRemoteDanmaku(pipeline) ||
        pipeline.lastRestoreDecision?.status == OfflineArchiveRestoreStatus.freshComplete) {
      final active = pipeline.activeRemotePool;
      if (active == null) return; // direct links and local imports
      final raw = active.bangumiTitle ?? active.label.split(' · ').first;
      final oldSubject = previous == null ? null : _subject(previous.series);
      final newSubject = info.bangumiSubjectId;
      final conflict = !DanmuSearchTerms.yearCompatible(raw, context.year) ||
          (newSubject != null && oldSubject != null && newSubject != oldSubject) ||
          (newSubject != null && active.bangumiTitle != null &&
              !_extraTitlesFromDisplayInfo(info).any((title) => DanmuSearchTerms.similarTitle(
                  DanmuSearchTerms.baseTitleOf(title), DanmuSearchTerms.baseTitleOf(raw), [])));
      if (!conflict) return;
      pipeline.advanceBindingRevision();
      final revision = pipeline.currentFence;
      bool current() => _isCurrentMediaSession(sessionGen) &&
          gen == _danmakuAutoLoad.currentGeneration && pipeline.matchesFence(revision);
      for (final key in keys) {
        if (!current()) return;
        await _danmakuBindingCache.remove(key);
      }
      if (!current()) return;
      if (series != null) await _seriesBindingStore?.removeSeries(series.storageKey);
      if (!current()) return;
      await pipeline.invalidateRemoteArchives(keys: keys, includes: (_) => false,
          protected: (key) => _danmakuBindingCache.get(key)?.isManual == true);
      if (!current()) return;
      // Re-prime the archive namespace with the corrected subject as well.
      loadForCurrent(item, sessionGen);
      return;
    }
    final fence = pipeline.currentFence;
    _danmakuBangumiRetryGeneration = gen;
    final ok = await pipeline.ensureSidecarAvailable();
    if (!ok ||
        !pipeline.matchesFence(fence) ||
        !_isCurrentMediaSession(sessionGen) ||
        _currentItem?.locator != item.locator ||
        gen != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    if (_hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      _matchName(item, identity),
    );
    final episodeNumber = identity?.episodeNumber ??
        int.tryParse(item.metadata['seasonEpisodeNumber'] ?? '') ??
        int.tryParse(item.metadata['absoluteEpisodeNumber'] ?? '') ??
        parsedName.episodeNumber;
    final fileName = _matchName(item, identity);
    final fileSize = isOnline(item) ? 0 : _safeFileLengthSync(item.locator);

    final matched = await _runSeriesOrTitleDanmakuMatch(
      current: () => _isCurrentMediaSession(sessionGen) &&
          gen == _danmakuAutoLoad.currentGeneration,
      pipeline: pipeline,
      seriesKey: _seriesKeyFor(item, identity, fallbackTitle: parsedName.title),
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSize,
      mediaTitle: info.primaryTitle,
      episodeNumber: episodeNumber,
      context: context,
      budget: _danmakuAutoLoad.budgets.totalRemoteBudget,
    );
    if (!_isCurrentMediaSession(sessionGen) ||
        _currentItem?.locator != item.locator ||
        gen != _danmakuAutoLoad.currentGeneration ||
        matched == null ||
        matched.comments.isEmpty) {
      return;
    }
    if (_hasMatchedRemoteDanmaku(pipeline)) return;
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    await _applyRecoveredRemoteDanmaku(
      pipeline: pipeline,
      item: item,
      sessionGeneration: sessionGen,
      fence: fence,
      bindingKey: bindingKey,
      fallbackTitle: parsedName.title,
      matched: matched,
      generation: gen,
    );
  }

  /// Applies a late/recovered remote match under generation fencing, persists
  /// auto bindings and shows at most one toast.
  Future<void> _applyRecoveredRemoteDanmaku({
    required VelaDanmakuPipeline pipeline,
    required DanmakuVersionFence fence,
    required MediaItem item,
    required int sessionGeneration,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    bool current() => _isCurrentMediaSession(sessionGeneration) &&
        _currentItem?.locator == item.locator &&
        generation == _danmakuAutoLoad.currentGeneration &&
        pipeline.matchesFence(fence) &&
        pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        _danmakuBindingCache.get(bindingKey)?.isManual != true;
    if (!current() || _hasMatchedRemoteDanmaku(pipeline)) return;
    if (matched.promotion != null && _measuredSeconds > 0) {
      final checked = await DanmuMatchService.recheckPromotion(matched, _measuredSeconds, current);
      if (checked == null || !current() || _hasMatchedRemoteDanmaku(pipeline)) return;
      matched = checked;
    }
    final saved = _persistAutoDanmakuBindings(
      item: item,
      identity: _currentIdentity,
      bindingKey: bindingKey,
      fallbackTitle: fallbackTitle,
      matched: matched,
      generation: generation,
    );
    await pipeline.applyRemoteArchiveComments(
      expectedFence: fence,
      persistToArchive: matched.trusted,
      episodeKey: bindingKey.episodeKey,
      comments: matched.comments,
      label: matched.label,
      serverUrl: matched.serverUrl,
      serverLabel: matched.serverLabel,
      episodeId: matched.episodeId,
      bangumiId: matched.bangumiId,
      bangumiTitle: matched.bangumiTitle,
    );
    if (!current()) return;
    unawaited(_supplementIfSparse(
      pipeline, item, bindingKey, sessionGeneration, generation, matched: matched,
    ));
    await saved;
    if (!current()) return;
    if (!_localDanmakuHintShown && pipeline.totalMergedCount > 0) {
      _localDanmakuHintShown = true;
      _publishToast(
        matched.trusted ? '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条' : '弹幕加载成功 · 仅本集预览，匹配待确认',
        subtitle: matched.label,
        kind: matched.trusted ? VelaToastKind.success : VelaToastKind.info,
      );
    }
  }

  /// Merges a phase-2 remote pool into the already-published timeline.
  Future<void> _applyRemoteDanmaku(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    DanmakuRemoteFetchSnapshot remote, {
    required int sessionGeneration,
    required int loadGeneration,
    required DanmakuBindingKey bindingKey,
    required DanmuMatchFetchResult? matched,
    DanmakuVersionFence? fence,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final episodeKey = bindingKey.episodeKey;
    if (fence != null && !pipeline.matchesFence(fence)) return;
    if (matched != null && !matched.trusted && (pipeline.hasSidecarClient || pipeline.hasOfflineArchive ||
        pipeline.runtimeSettings?.lowMemoryMode == true)) {
      await pipeline.applyRemoteArchiveComments(
        expectedFence: fence,
        persistToArchive: false,
        episodeKey: episodeKey,
        comments: remote.comments,
        label: remote.label,
        serverUrl: remote.serverUrl,
        serverLabel: remote.serverLabel,
        episodeId: remote.episodeId,
        bangumiId: bangumiId,
        bangumiTitle: bangumiTitle,
      );
    } else {
      await pipeline.applyRemoteComments(
        episodeKey: episodeKey,
        comments: remote.comments,
        label: remote.label,
        serverUrl: remote.serverUrl,
        serverLabel: remote.serverLabel,
        episodeId: remote.episodeId,
        bangumiId: bangumiId,
        bangumiTitle: bangumiTitle,
      );
    }
    if (fence != null && !pipeline.matchesFence(fence)) return;
    StartupTimingRecorder.instance.milestone('merged', count: pipeline.totalMergedCount);
    await _supplementIfSparse(
      pipeline, item, bindingKey, sessionGeneration, loadGeneration,
      matched: matched,
    );
  }

  // The timeline already reflects the user's filters and deduplication.
  // Count occupied minutes too: a burst during the opening isn't full coverage.
  @visibleForTesting
  static bool needsSupplement(
    Iterable<DanmakuComment> timeline,
    Duration duration,
  ) {
    final knownDuration = duration > Duration.zero;
    final minutes = knownDuration ? (duration.inMilliseconds / 60000).ceil() : 24;
    final covered = <int>{};
    var count = 0;
    for (final comment in timeline) {
      if (comment.sourceId != 'danmu_api' || comment.timestamp.isNegative ||
          (knownDuration && comment.timestamp >= duration)) {
        continue;
      }
      count++;
      covered.add(comment.timestamp.inMinutes);
      if (count >= minutes * 12 && (!knownDuration || covered.length * 2 >= minutes)) {
        return false;
      }
    }
    return true;
  }

  Future<void> _supplementIfSparse(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    DanmakuBindingKey key,
    int session,
    int load, {
    DanmuMatchFetchResult? matched,
    Duration? duration,
  }) async {
    final fence = pipeline.currentFence;
    final attempt = (load: load, binding: fence.bindingRevision);
    bool current() => _isCurrentMediaSession(session) &&
        load == _danmakuAutoLoad.currentGeneration &&
        _currentItem?.locator == item.locator &&
        pipeline.matchesFence(fence) && pipeline.canQuerySidecar &&
        pipeline.isSourceEnabled('danmu_api') &&
        _danmakuBindingCache.get(key)?.isManual != true;
    if (!current() || !_danmakuVisible || _supplementAttempt == attempt ||
        pipeline.currentSources.any((s) =>
            s.sourceId == VelaDanmakuPipeline.supplementalSourceId)) {
      return;
    }
    final length = duration ?? _playbackState.duration;
    if (!needsSupplement(pipeline.mergedComments, length)) {
      // Recheck only a previously eligible pool. An offline replay must never
      // start a cold sidecar merely because a duration sample arrived.
      if (length <= Duration.zero) {
        _recheckSupplement = (knownDuration) {
          if (!current()) return;
          unawaited(_supplementIfSparse(
            pipeline, item, key, session, load,
            matched: matched, duration: knownDuration,
          ));
        };
      }
      return;
    }
    final primary = matched ?? pipeline.activeRemotePool;
    if (primary == null || primary.episodeId != pipeline.lastMatchedEpisodeId ||
        primary.serverUrl != pipeline.lastMatchedServerUrl) {
      return;
    }
    final identity = _currentIdentity;
    final fileName = _matchName(item, identity);
    final parsed = LocalFileMediaSourceProvider.parseTitleAndEpisode(fileName);
    final seriesKey = _seriesKeyFor(
      item, identity, fallbackTitle: parsed.title,
    );
    if (_titles(item, identity, null).nonMain ||
        _seriesFor(seriesKey, _titles(item, identity, null))?.isManual == true) {
      return;
    }
    _recheckSupplement = null;
    _supplementAttempt = attempt;
    _supplementPending = true;
    try {
      final fetch = primary.fetchSupplement;
      final season = RegExp(r'^s(\d+)e\d+$', caseSensitive: false)
          .firstMatch(key.episodeKey)?[1];
      final extra = fetch != null
          ? await fetch()
          : await pipeline.fetchSupplementFor(
              primary,
              fileName: fileName,
              fallbackTitle: identity?.series.title ?? parsed.title,
              episodeNumber: identity?.episodeNumber ?? parsed.episodeNumber,
              seasonNumber: season == null ? null : int.tryParse(season),
              context: _titles(
                item,
                identity,
                _displayInfoForItem(item, identity),
              ),
            );
      if (extra == null || !current() ||
          primary.episodeId != pipeline.lastMatchedEpisodeId ||
          primary.serverUrl != pipeline.lastMatchedServerUrl) {
        return;
      }
      await pipeline.applySupplementalComments(
        episodeKey: key.episodeKey, result: extra, expectedFence: fence,
      );
      if (current()) {
        StartupTimingRecorder.instance.milestone('supplement', count: pipeline.totalMergedCount);
      }
    } catch (_) {
      // Optional enrichment must not fail playback or reopen the search dialog.
    } finally {
      if (_supplementAttempt == attempt) _supplementPending = false;
    }
  }

  bool get globalDanmakuVisible => _globalDanmakuVisible;
  int get globalDanmakuOffsetMs => _globalDanmakuOffsetMs;
  DanmakuFilterConfig get globalDanmakuFilterConfig => _globalDanmakuFilter;
  int? get activeSeriesDanmakuOffsetMs => _seriesDanmakuOffsetMs;

  bool get inlineInteractionEnabled =>
      _presentationExtension.inlineInteractionEnabled;
  bool get hdrAdaptiveEnabled => _presentationExtension.hdrAdaptiveEnabled;
  double get hdrAdaptiveStrength => _presentationExtension.hdrAdaptiveStrength;
  int get offlineArchiveMaxBytes => _offlineArchiveMaxBytes;

  Duration? get firstTimelinePublishedDuration {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline
        ? pipeline.firstTimelinePublishedDuration
        : null;
  }

  int get firstScreenRemoteRequestCount {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline
        ? pipeline.firstScreenRemoteRequestCount
        : 0;
  }

  int get opportunisticRefreshCount {
    final pipeline = danmakuPipeline;
    return pipeline is VelaDanmakuPipeline
        ? pipeline.opportunisticRefreshCount
        : 0;
  }

  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.getOfflineArchiveStats();
    }
    return OfflineDanmakuArchiveStats(
      uniqueBodyCount: 0,
      indexEntryCount: 0,
      uniquePhysicalBytes: 0,
      totalCommentCount: 0,
      maxBytes: _offlineArchiveMaxBytes,
    );
  }

  Future<void> clearOfflineArchive({bool protectActive = false}) async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.clearOfflineArchive(protectActive: protectActive);
    }
    if (!_disposed) {
      _danmakuSettingsChanges.value++;
      _onChanged();
    }
  }

  Future<void> setOfflineArchiveMaxBytes(int maxBytes) async {
    if (_disposed || maxBytes <= 0) return;
    final clamped = maxBytes > kMaxOfflineArchiveMaxBytes
        ? kMaxOfflineArchiveMaxBytes
        : maxBytes;
    _offlineArchiveMaxBytes = clamped;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      await pipeline.setOfflineArchiveMaxBytes(clamped);
    }
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_disposed) _onChanged();
  }

  Future<void> setInlineInteractionEnabled(bool enabled) async {
    if (_disposed ||
        _presentationExtension.inlineInteractionEnabled == enabled) {
      return;
    }
    _presentationExtension = _presentationExtension.copyWith(
      inlineInteractionEnabled: enabled,
    );
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_disposed) _onChanged();
  }

  Future<void> setHdrAdaptiveEnabled(bool enabled) async {
    if (_disposed || _presentationExtension.hdrAdaptiveEnabled == enabled) {
      return;
    }
    _presentationExtension = _presentationExtension.copyWith(
      hdrAdaptiveEnabled: enabled,
    );
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_disposed) _onChanged();
  }

  Future<void> setHdrAdaptiveStrength(double strength) async {
    if (_disposed || !strength.isFinite) return;
    final clamped = strength.clamp(0.0, 1.0);
    if (_presentationExtension.hdrAdaptiveStrength == clamped) return;
    _presentationExtension = _presentationExtension.copyWith(
      hdrAdaptiveStrength: clamped,
    );
    await _applyDanmakuPreferences(danmakuFilterConfig, persist: true);
    if (!_disposed) _onChanged();
  }

  /// Adds a keyword block rule from inline selection and returns its created
  /// `ruleId` for targeted undo.
  Future<String?> blockDanmakuKeyword(String rawText, {String note = ''}) async {
    if (_disposed) return null;
    final outcome = await _danmakuBlockRuleStore.addRuleWithId(
      pattern: stripDanmakuMergeSuffix(rawText),
      kind: DanmakuBlockRuleKind.keyword,
      note: note,
    );
    if (!outcome.result.isValid || outcome.ruleId == null) {
      if (outcome.result.errorMessage != null) {
        _publishToast(
          outcome.result.errorMessage!,
          kind: VelaToastKind.warning,
        );
      }
      return null;
    }
    final ruleId = outcome.ruleId!;
    _publishRuleUndoToast(
      '已屏蔽关键词',
      subtitle: stripDanmakuMergeSuffix(rawText),
      ruleId: ruleId,
    );
    return ruleId;
  }

  /// Adds a similar-text block rule (`DanmakuBlockRuleKind.similar`) from
  /// inline selection and returns its created `ruleId` for targeted undo.
  Future<String?> blockDanmakuSimilar(
    String rawText, {
    double similarityThreshold = DanmakuBlockRule.defaultSimilarityThreshold,
    String note = '',
  }) async {
    if (_disposed) return null;
    final outcome = await _danmakuBlockRuleStore.addRuleWithId(
      pattern: stripDanmakuMergeSuffix(rawText),
      kind: DanmakuBlockRuleKind.similar,
      similarityThreshold: similarityThreshold,
      note: note,
    );
    if (!outcome.result.isValid || outcome.ruleId == null) {
      if (outcome.result.errorMessage != null) {
        _publishToast(
          outcome.result.errorMessage!,
          kind: VelaToastKind.warning,
        );
      }
      return null;
    }
    final ruleId = outcome.ruleId!;
    _publishRuleUndoToast(
      '已屏蔽相似弹幕',
      subtitle: stripDanmakuMergeSuffix(rawText),
      ruleId: ruleId,
    );
    return ruleId;
  }

  /// Removes ONLY [ruleId], preserving any rules added between blocking and undo.
  Future<void> undoBlockRule(String ruleId) async {
    if (_disposed || ruleId.trim().isEmpty) return;
    await _danmakuBlockRuleStore.removeRule(ruleId);
  }

  void _publishRuleUndoToast(
    String title, {
    String? subtitle,
    required String ruleId,
  }) {
    final actionToast = _publishActionToast;
    if (actionToast != null) {
      actionToast(
        title,
        subtitle: subtitle,
        kind: VelaToastKind.info,
        actionLabel: '撤销',
        onAction: () => unawaited(undoBlockRule(ruleId)),
      );
      return;
    }
    _publishToast(title, subtitle: subtitle, kind: VelaToastKind.info);
  }

  void toggleDanmakuVisible() {
    _danmakuVisible = !_danmakuVisible;
    final generation = _mediaSessionGeneration;
    if (_seriesDanmakuEnabled == null) {
      _globalDanmakuVisible = _danmakuVisible;
    }
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(
        pipeline.updatePlaybackActivity(
          mediaActive: _mediaVisible,
          danmakuEnabled: _danmakuVisible,
        ),
      );
      final item = _currentItem;
      if (_danmakuVisible && item != null && _mediaVisible) {
        unawaited(() async {
          await _pendingDanmakuLoad;
          if (_isCurrentMediaSession(generation) &&
              _danmakuVisible &&
              _mediaVisible &&
              _pendingDanmakuLoad == null &&
              pipeline.canQuerySidecar &&
              pipeline.isSourceEnabled('danmu_api') &&
              !_hasMatchedRemoteDanmaku(pipeline)) {
            loadForCurrent(item, generation);
          }
        }());
      }
    }
    _danmakuSettingsChanges.value++;
    _onChanged();
  }

  Future<void> setGlobalDanmakuOffsetMs(int offsetMs) async {
    if (_disposed || _globalDanmakuOffsetMs == offsetMs) return;
    _syncOffsetGeneration();
    _globalDanmakuOffsetMs = offsetMs;
    _lastWrittenOffsetMs.clear();
    await _syncAllSourceOffsets();
  }

  String? _identityKeyForOffsets(MediaEpisodeIdentity? identity) {
    if (identity == null) return null;
    return <Object?>[
      identity.episodeKey,
      identity.series.canonicalId,
      identity.series.bangumiId,
      identity.series.seriesKey,
      identity.partialFileHash16Mb,
    ].join('|');
  }

  bool _syncOffsetGeneration() {
    final generation = _mediaSessionGeneration;
    if (_offsetSessionGeneration == null) {
      _offsetSessionGeneration = generation;
      _offsetIdentityKey = _identityKeyForOffsets(_currentIdentity);
      return false;
    }
    if (_offsetSessionGeneration == generation) return false;
    _offsetSessionGeneration = generation;
    _offsetIdentityKey = _identityKeyForOffsets(_currentIdentity);
    _sourceAdjustmentsMs.clear();
    _lastWrittenOffsetMs.clear();
    return true;
  }

  void _observeIdentityForOffsets(
    MediaEpisodeIdentity? identity,
    int generation,
  ) {
    final nextKey = _identityKeyForOffsets(identity);
    if (_offsetSessionGeneration == null || _offsetSessionGeneration != generation) {
      _offsetSessionGeneration = generation;
      _offsetIdentityKey = nextKey;
      return;
    }
    final previousKey = _offsetIdentityKey;
    if (previousKey == null) {
      _offsetIdentityKey = nextKey;
      return;
    }
    if (nextKey == previousKey) return;
    _offsetIdentityKey = nextKey;
    _sourceAdjustmentsMs.clear();
    _lastWrittenOffsetMs.clear();
    unawaited(_syncAllSourceOffsets());
  }

  /// Applies single-series danmaku overrides ephemerally without modifying
  /// global defaults ([_globalDanmakuVisible], [_globalDanmakuOffsetMs],
  /// [_globalDanmakuFilter], or `DiskDanmakuBindingStore`).
  Future<void> applySeriesDanmakuPreferences(
    SeriesPreference? pref, {
    bool clearSourceAdjustments = true,
    bool explicitSeriesSwitch = false,
    bool sameVerifiedTrack = true,
  }) async {
    if (_disposed) return;
    final generationChanged = _syncOffsetGeneration();
    final shouldClear =
        generationChanged || explicitSeriesSwitch || !sameVerifiedTrack;
    if (shouldClear) {
      _sourceAdjustmentsMs.clear();
    }
    _lastWrittenOffsetMs.clear();
    _seriesDanmakuEnabled = pref?.danmakuEnabled;
    _seriesDanmakuOffsetMs = pref?.danmakuOffsetMs;
    _seriesDanmakuFilter = pref?.danmakuFilter;

    final effectiveVisible = _seriesDanmakuEnabled ?? _globalDanmakuVisible;
    if (_danmakuVisible != effectiveVisible) {
      _danmakuVisible = effectiveVisible;
      final pipeline = danmakuPipeline;
      if (pipeline is VelaDanmakuPipeline) {
        await pipeline.updatePlaybackActivity(
          mediaActive: _mediaVisible,
          danmakuEnabled: _danmakuVisible,
        );
      }
      if (!_disposed) {
        _danmakuSettingsChanges.value++;
        _onChanged();
      }
    }

    final effectiveFilter = _seriesDanmakuFilter ?? _globalDanmakuFilter;
    if (!_sameFilterConfig(danmakuFilterConfig, effectiveFilter)) {
      await _applyDanmakuPreferences(effectiveFilter, persist: false);
    }
    await _syncAllSourceOffsets();
  }

  static bool _sameFilterConfig(DanmakuFilterConfig a, DanmakuFilterConfig b) =>
      identical(a, b) || jsonEncode(a.toJson()) == jsonEncode(b.toJson());

  void setDanmakuOpacity(double opacity) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(opacity: opacity.clamp(0.1, 1.0)),
    ));
  }

  void setDanmakuDisplayArea(double area) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(displayArea: area.clamp(0.15, 1.0)),
    ));
  }

  void setDanmakuFontScale(double scale) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(fontScale: scale.clamp(0.3, 2.0)),
    ));
  }

  void setDanmakuScrollSpeed(double speed) =>
      _setDanmakuStyle(scrollSpeed: speed.clamp(0.5, 2.0));

  void setDanmakuScaleWithScreen(bool value) =>
      _setDanmakuStyle(scaleWithScreen: value);

  void setDanmakuAvoidSubtitles(bool value) =>
      _setDanmakuStyle(avoidSubtitles: value);

  void setDanmakuFontFamily(String family) => _setDanmakuStyle(fontFamily: family);

  void setDanmakuBold(bool value) {
    unawaited(updateDanmakuFilter(
      (config) => config.copyWith(fontWeightIndex: value ? 2 : 0),
    ));
  }

  void setDanmakuStrokeStyle(DanmakuStrokeStyle style) {
    if (style != DanmakuStrokeStyle.none) {
      _setDanmakuStyle(strokeStyle: style, publish: false);
    }
    unawaited(updateDanmakuFilter((config) => config.copyWith(
      strokeEnabled: style != DanmakuStrokeStyle.none,
      strokeWidth: switch (style) {
        DanmakuStrokeStyle.heavy => 3.5,
        DanmakuStrokeStyle.outline => DanmakuFilterConfig.defaults.strokeWidth,
        _ => config.strokeWidth,
      },
    )));
  }

  void resetDanmakuStyleDefaults() {
    _danmakuStyle = defaultDanmakuPresentationStyle;
    unawaited(updateDanmakuFilter((_) => DanmakuFilterConfig.defaults));
  }

  Future<void> updateDanmakuFilter(
    DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate,
  ) async {
    if (_disposed) return;
    final next = mutate(danmakuFilterConfig);
    _globalDanmakuFilter = next;
    await _applyDanmakuPreferences(next, persist: true);
  }

  void _setDanmakuStyle({
    double? scrollSpeed,
    bool? scaleWithScreen,
    bool? avoidSubtitles,
    String? fontFamily,
    DanmakuStrokeStyle? strokeStyle,
    bool publish = true,
  }) {
    if (_disposed) return;
    _danmakuStyle = (
      scrollSpeed: scrollSpeed ?? _danmakuStyle.scrollSpeed,
      scaleWithScreen: scaleWithScreen ?? _danmakuStyle.scaleWithScreen,
      avoidSubtitles: avoidSubtitles ?? _danmakuStyle.avoidSubtitles,
      fontFamily: fontFamily ?? _danmakuStyle.fontFamily,
      strokeStyle: strokeStyle ?? _danmakuStyle.strokeStyle,
    );
    if (publish) unawaited(updateDanmakuFilter((config) => config));
  }

  Future<void> _loadDanmakuPreferences({bool replaceSourceStates = false}) async {
    final store = _danmakuBindingCache;
    if (store is! DiskDanmakuBindingStore) return;
    final initialFilter = danmakuFilterConfig;
    final initialStyle = _danmakuStyle;
    await store.load();
    if (_disposed || !identical(initialFilter, danmakuFilterConfig) ||
        initialStyle != _danmakuStyle) {
      return;
    }
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline &&
        (replaceSourceStates || store.danmakuSourceStates.isNotEmpty)) {
      pipeline.applySourceStates(
        store.danmakuSourceStates, replace: replaceSourceStates,
      );
    }
    final saved = store.danmakuPreferences;
    if (saved == null) return;
    _presentationExtension = DanmakuPresentationExtension.fromJson(saved);
    final rawMaxBytes = saved['offlineArchiveMaxBytes'];
    if (rawMaxBytes is int && rawMaxBytes > 0) {
      _offlineArchiveMaxBytes = rawMaxBytes > kMaxOfflineArchiveMaxBytes
          ? kMaxOfflineArchiveMaxBytes
          : rawMaxBytes;
      if (pipeline is VelaDanmakuPipeline) {
        await pipeline.setOfflineArchiveMaxBytes(_offlineArchiveMaxBytes);
      }
    }
    final speed = saved['scrollSpeed'];
    final family = saved['fontFamily'];
    final style = DanmakuStrokeStyle.values
        .where((value) => value.name == saved['strokeStyle'])
        .firstOrNull;
    _setDanmakuStyle(
      scrollSpeed: speed is num && speed.isFinite
          ? speed.toDouble().clamp(0.5, 2.0)
          : null,
      scaleWithScreen: saved['scaleWithScreen'] is bool
          ? saved['scaleWithScreen'] as bool
          : null,
      avoidSubtitles: saved['avoidSubtitles'] is bool
          ? saved['avoidSubtitles'] as bool
          : null,
      fontFamily: family is String && family.isNotEmpty ? family : null,
      strokeStyle: style == DanmakuStrokeStyle.none ? null : style,
      publish: false,
    );
    final config = DanmakuFilterConfig.fromJson(saved);
    final effective =
        style == DanmakuStrokeStyle.none && !saved.containsKey('strokeEnabled')
            ? config.copyWith(strokeEnabled: false)
            : config;
    _globalDanmakuFilter = effective;
    if (_seriesDanmakuFilter == null) {
      await _applyDanmakuPreferences(effective, persist: false);
    }
  }

  Future<void> _applyDanmakuPreferences(
    DanmakuFilterConfig config, {
    required bool persist,
  }) async {
    final pipeline = danmakuPipeline;
    final Future<void> applied;
    if (pipeline is VelaDanmakuPipeline) {
      applied = pipeline.updateFilter(config, presentationStyle: _danmakuStyle);
      _danmakuSources = pipeline.currentSources;
      _densityBuckets = pipeline.currentDensityBuckets;
    } else {
      _fallbackDanmakuFilter = config;
      applied = pipeline.updateFilter(config);
    }
    final store = _danmakuBindingCache;
    final saved = persist && store is DiskDanmakuBindingStore
        ? store.saveDanmakuPreferences({
            ...config.toJson(),
            'scrollSpeed': _danmakuStyle.scrollSpeed,
            'scaleWithScreen': _danmakuStyle.scaleWithScreen,
            'avoidSubtitles': _danmakuStyle.avoidSubtitles,
            'fontFamily': _danmakuStyle.fontFamily,
            'strokeStyle': _danmakuStyle.strokeStyle.name,
            ..._presentationExtension.toJson(),
            'offlineArchiveMaxBytes': _offlineArchiveMaxBytes,
          })
        : null;
    _danmakuSettingsChanges.value++;
    await applied;
    await saved;
  }

  Future<void> sendDanmaku({
    required String text,
    DanmakuMode mode = DanmakuMode.scrollRtl,
    int colorArgb = 0xFFFFFFFF,
    double fontSize = 25.0,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return;
    final generation = _mediaSessionGeneration;
    final key = _key(_currentItem, _currentIdentity);
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline && !pipeline.ownsPersonalKey(key)) {
      _publishToast('弹幕尚未加载完成，请稍后重试', kind: VelaToastKind.warning);
      return;
    }
    final episodeKey = key.episodeKey;
    final res = await danmakuPipeline.sendComment(
      DanmakuSendRequest(
        episodeKey: episodeKey,
        timestamp: _readInterpolatedPosition(),
        text: trimmed,
        mode: mode,
        colorArgb: colorArgb,
        fontSize: fontSize,
      ),
    );
    if (!_isCurrentMediaSession(generation)) return;
    _publishToast(
      res.persistedLocally ? '已保存到本地' : '弹幕保存失败，请重试',
      subtitle: trimmed,
      kind: res.persistedLocally
          ? VelaToastKind.success
          : VelaToastKind.warning,
    );
  }

  Future<void> adjustSourceOffset(String sourceId, Duration delta) async {
    _syncOffsetGeneration();
    _observeIdentityForOffsets(_currentIdentity, _mediaSessionGeneration);
    final source = _danmakuSources.where((s) => s.sourceId == sourceId).firstOrNull;
    if (source == null) return;
    final base = resolveEffectiveDanmakuOffsetMs(
      globalOffsetMs: _globalDanmakuOffsetMs,
      seriesOffsetMs: _seriesDanmakuOffsetMs,
    );
    // The primary can still be awaiting its stream echo. Only the supplement
    // has its own alignment clock when an explicit base has been written.
    final current = sourceId == VelaDanmakuPipeline.supplementalSourceId
        ? source.offset.inMilliseconds
        : _lastWrittenOffsetMs[sourceId] ?? source.offset.inMilliseconds;
    final adjustment = _sourceAdjustmentsMs[sourceId] ?? (current - base);
    final nextAdjustment = adjustment + delta.inMilliseconds;
    _sourceAdjustmentsMs[sourceId] = nextAdjustment;
    final effectiveMs = resolveEffectiveDanmakuOffsetMs(
      globalOffsetMs: _globalDanmakuOffsetMs,
      seriesOffsetMs: _seriesDanmakuOffsetMs,
      sourceAdjustmentMs: nextAdjustment,
    );
    _appliedExplicitOffsetSources.add(sourceId);
    _lastWrittenOffsetMs[sourceId] = effectiveMs;
    await danmakuPipeline.setSourceOffset(
      sourceId,
      Duration(milliseconds: effectiveMs),
    );
  }

  Future<void> _syncAllSourceOffsets() async {
    if (_disposed || _syncingSourceOffsets) return;
    _syncOffsetGeneration();
    _syncingSourceOffsets = true;
    try {
      for (final source in _danmakuSources.toList(growable: false)) {
        if (_disposed) break;
        if (source.sourceId == 'user_local') continue;
        final hasAdjustment = _sourceAdjustmentsMs.containsKey(source.sourceId);
        if (source.sourceId == VelaDanmakuPipeline.supplementalSourceId &&
            !hasAdjustment) {
          continue; // Already relative to the primary clock.
        }
        final hasExplicit = _seriesDanmakuOffsetMs != null ||
            _globalDanmakuOffsetMs != 0 ||
            hasAdjustment;
        if (hasExplicit) {
          final targetMs = resolveEffectiveDanmakuOffsetMs(
            globalOffsetMs: _globalDanmakuOffsetMs,
            seriesOffsetMs: _seriesDanmakuOffsetMs,
            sourceAdjustmentMs: _sourceAdjustmentsMs[source.sourceId] ?? 0,
          );
          _appliedExplicitOffsetSources.add(source.sourceId);
          final alreadyWritten = _lastWrittenOffsetMs[source.sourceId] == targetMs;
          if (!alreadyWritten || source.offset.inMilliseconds != targetMs) {
            _lastWrittenOffsetMs[source.sourceId] = targetMs;
            await danmakuPipeline.setSourceOffset(
              source.sourceId,
              Duration(milliseconds: targetMs),
            );
          }
        } else if (_appliedExplicitOffsetSources.remove(source.sourceId)) {
          _lastWrittenOffsetMs.remove(source.sourceId);
          if (source.offset != Duration.zero) {
            await danmakuPipeline.setSourceOffset(source.sourceId, Duration.zero);
          }
        }
      }
    } finally {
      _syncingSourceOffsets = false;
    }
  }

  Future<void> toggleSourceEnabled(String sourceId, bool enabled) async {
    await danmakuPipeline.setSourceEnabled(sourceId, enabled);
    if (sourceId == VelaDanmakuPipeline.supplementalSourceId) {
      final pipeline = danmakuPipeline;
      if (!_disposed && pipeline is VelaDanmakuPipeline) {
        _danmakuSources = pipeline.currentSources;
        _danmakuSettingsChanges.value++;
        _onChanged();
      }
      return;
    }
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore) {
      await store.setDanmakuSourceEnabled(sourceId, enabled);
    }
  }


  void dispose() {
    _cancelManualQueries();
    _clearPreview();
    if (_disposed) return;
    _disposed = true;
    _retireRemoteWork();
    discardStreamPreload();
    _loadCancelled?.complete();
    _loadCancelled = null;
    _pendingDanmakuLoad = null;
    unawaited(_sourcesSubscription?.cancel());
    _danmakuAutoLoad.dispose();
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.timelineChanges.removeListener(_refreshBurstPeaks);
    }
    _burstPeaks.dispose();
    _danmakuBlockRuleStore.dispose();
    _danmakuSettingsChanges.dispose();
  }
}
