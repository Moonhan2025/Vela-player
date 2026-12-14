import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/local_file_media_source_provider.dart';
import '../ui/vela_toast.dart';
import 'display_info_coordinator.dart';

/// Owns danmaku loading, presentation settings and bindings for the active media.
class DanmakuSessionCoordinator {
  DanmakuSessionCoordinator({
    required this.danmakuPipeline,
    required this.mediaProvider,
    required this._readSession,
    required MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) readDisplayInfo,
    required this._readInterpolatedPosition,
    required this._seekTo,
    void Function(int, int)? submitBangumi,
    void Function(int)? onConfirmedBangumi,
    required this._publishToast,
    required this._onChanged,
    required bool persistToDisk,
    DanmakuBindingCacheStore? bindingCache,
    DanmakuAutoLoadCoordinator? autoLoad,
    DanmakuBlockRuleStore? blockRuleStore,
  }) : _submitBangumi = submitBangumi ??
           ((_, id) => onConfirmedBangumi?.call(id)),
       _displayInfoForItem = readDisplayInfo,
       _danmakuBindingCache = bindingCache ?? InMemoryDanmakuBindingCacheStore() {
    final pipeline = danmakuPipeline;
    _danmakuBlockRuleStore = blockRuleStore ??
        (pipeline is VelaDanmakuPipeline ? pipeline.blockRuleStore : null) ??
        DanmakuBlockRuleStore(persistToDisk: persistToDisk);
    _danmakuAutoLoad = autoLoad ??
        DanmakuAutoLoadCoordinator(bindingCache: _danmakuBindingCache);
    if (pipeline is VelaDanmakuPipeline) {
      _refreshBurstPeaks();
      pipeline.timelineChanges.addListener(_refreshBurstPeaks);
    }
  }

  final DanmakuPipeline danmakuPipeline;
  final MediaSourceProvider mediaProvider;
  final ({
    int generation, MediaItem? item, MediaEpisodeIdentity? identity,
    PlaybackState playback, bool visible,
  }) Function() _readSession;
  final MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) _displayInfoForItem;
  final Duration Function() _readInterpolatedPosition;
  final Future<void> Function(Duration) _seekTo;
  final void Function(int, int) _submitBangumi;
  final void Function(String, {String? subtitle, VelaToastKind kind}) _publishToast;
  final VoidCallback _onChanged;

  int get _mediaSessionGeneration => _readSession().generation;
  MediaItem? get _currentItem => _readSession().item;
  MediaEpisodeIdentity? get _currentIdentity => _readSession().identity;
  PlaybackState get _playbackState => _readSession().playback;
  bool get _mediaVisible => _readSession().visible;

  bool _isCurrentMediaSession(int generation) =>
      !_disposed && generation == _mediaSessionGeneration;

  /// Two-phase (local 2.5 s / remote 5.5 s) progressive danmaku loader with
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
  DanmakuPresentationStyle _danmakuStyle = defaultDanmakuPresentationStyle;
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

  void onMediaOpening() {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(
        mediaActive: true,
        danmakuEnabled: _danmakuVisible,
      ));
    }
  }

  bool onPlaybackSample(PlaybackState state) {
    final previousBuckets = _densityBuckets;
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      pipeline.setPlaybackRate(state.rate);
      pipeline.updateMediaDuration(state.duration);
      _densityBuckets = pipeline.currentDensityBuckets;
    }
    return !identical(previousBuckets, _densityBuckets);
  }

  void cancelLoad() {
    _danmakuAutoLoad.cancelActive();
    _loadCancelled?.complete();
    _loadCancelled = null;
    _pendingDanmakuLoad = null;
    _localDanmakuHintShown = false;
    _danmakuLoadStartedForCurrentItem = false;
    _lastWrittenOffsetMs.clear();
  }

  void onMediaClosing(int generation) {
    _closingBurstGeneration = generation;
    _burstPeaks.value = const [];
    cancelLoad();
  }

  void clearSources() {
    _danmakuSources = const [];
    _densityBuckets = const [];
    _lastWrittenOffsetMs.clear();
  }

  void loadForCurrent(MediaItem item, int generation) {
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
    final bindingStore = _danmakuBindingCache;
    if (bindingStore is! DiskDanmakuBindingStore) return;
    final key = DanmakuBindingKey(
      mediaCanonicalId: identity.series.canonicalId,
      episodeKey: identity.episodeKey,
    );
    unawaited(() async {
      await bindingStore.load();
      if (!_isCurrentMediaSession(generation) || !identical(_currentIdentity, identity)) return;
      final direct = bindingStore.get(key);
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
    final store = _danmakuBindingCache;
    if (store is DiskDanmakuBindingStore) {
      return store.invalidateAutoBindingsForSeries(
        episodeKeys: episodeKeys,
        seriesKeys: seriesKeys,
        oldBangumiId: oldBangumiId,
      );
    }
    if (store is InMemoryDanmakuBindingCacheStore) {
      final epKeySet = <String>{
        for (final raw in episodeKeys)
          if (raw.trim().isNotEmpty) raw.trim(),
      };
      final seriesKeySet = <String>{
        for (final raw in seriesKeys)
          if (raw.trim().isNotEmpty) raw.trim().toLowerCase(),
      };
      var removed = 0;
      for (final binding in store.exportAll()) {
        if (!binding.isManual && epKeySet.contains(binding.episodeKey.trim())) {
          await store.remove(binding.key);
          removed++;
        }
      }
      for (final seriesBinding in store.exportAllSeries()) {
        if (!seriesBinding.isManual &&
            (seriesKeySet.contains(seriesBinding.seriesKey.trim().toLowerCase()) ||
                (oldBangumiId != null &&
                    oldBangumiId > 0 &&
                    seriesBinding.bangumiId == oldBangumiId))) {
          await store.removeSeries(seriesBinding.seriesKey);
          removed++;
        }
      }
      return removed;
    }
    return 0;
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
  String get danmakuSidecarError => sidecarLifecycle?.lastError ?? '';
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
    if (info != null &&
        (info.source == DisplayTitleSource.bangumiMatched ||
            info.source == DisplayTitleSource.manualOverride) &&
        info.primaryTitle.trim().isNotEmpty) {
      keyword = info.primaryTitle.trim();
    } else {
      final rawTitle = (identity?.series.title ?? '').trim().isNotEmpty
          ? identity!.series.title.trim()
          : (item != null
                ? LocalFileMediaSourceProvider.parseTitleAndEpisode(
                    p.basenameWithoutExtension(item.locator),
                  ).title
                : '');
      if (rawTitle.isNotEmpty) {
        final candidates = MediaTitleSanitizer.buildSearchCandidates(rawTitle);
        keyword = candidates.isNotEmpty ? candidates.first : rawTitle;
      }
    }
    _suggestedSearchKeyword = keyword.trim();
    _lastSearchPromptAuto = automatic;
    _danmakuSearchPromptVersion++;
    _onChanged();
  }

  /// Streams anime search candidates from the sidecar.
  ///
  /// [onPartialResults] receives one batch per endpoint as soon as that
  /// endpoint settles. It is forwarded untouched and deliberately never calls
  /// [`_onChanged`]: streaming state belongs to the search dialog's own
  /// `setState`, and notifying here would rebuild the whole stage (including
  /// the Plan B host sync) once per endpoint.
  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.searchSidecarAnime(
        keyword,
        onPartialResults: onPartialResults,
      );
    }
    return const <DanmuAnimeSearchResult>[];
  }

  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(
    String bangumiId, {
    String? serverUrl,
  }) async {
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      return pipeline.fetchSidecarEpisodes(bangumiId, serverUrl: serverUrl);
    }
    return const <DanmuEpisodeInfo>[];
  }

  Future<bool> bindDanmakuEpisode({
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final pipeline = danmakuPipeline;
    if (_disposed || pipeline is! VelaDanmakuPipeline) return false;
    final generation = _mediaSessionGeneration;
    final item = _currentItem;
    if (item == null) return false;
    final episodeKey = _currentIdentity?.episodeKey ?? item.id;
    final res = await pipeline.bindSidecarEpisode(
      episodeKey: episodeKey,
      episodeId: episodeId,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      mediaDuration: _playbackState.duration,
    );
    if (!_isCurrentMediaSession(generation)) return false;
    if (bangumiId != null && bangumiId > 0) {
      _submitBangumi(generation, bangumiId);
      if (!_isCurrentMediaSession(generation)) return false;
    }
    _danmakuSources = res.sources;
    _densityBuckets = res.densityBuckets;
    if (res.totalMergedCount > 0) {
      // A manual pick must survive the next auto-load even when the automatic
      // hash/filename match would resolve to a different episode. Persistence is
      // fire-and-forget: a slow disk must never delay closing the dialog or the
      // success toast.
      unawaited(
        _rememberManualDanmakuBinding(
          episodeId: episodeId,
          label: label,
          serverUrl: serverUrl ?? pipeline.lastMatchedServerUrl,
          serverLabel: serverLabel ?? pipeline.lastMatchedServerLabel,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
        ),
      );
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

  /// Persists an explicit user binding as `isManual: true` so it outranks (and
  /// is never overwritten by) an automatically matched binding for the same
  /// episode.
  Future<void> _rememberManualDanmakuBinding({
    required int episodeId,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? bangumiId,
    String? bangumiTitle,
  }) async {
    final item = _currentItem;
    final identity = _currentIdentity;
    if (item == null) return;
    final key = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: identity?.episodeKey ?? item.id,
    );
    if (!key.isValid) return;
    final now = DateTime.now();
    try {
      await _persistDanmakuBinding(
        DanmakuEpisodeBinding(
          mediaCanonicalId: key.mediaCanonicalId,
          episodeKey: key.episodeKey,
          episodeId: episodeId,
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          updatedAt: now,
          isManual: true,
        ),
        identity,
      );
      final seriesStore = _seriesBindingStore;
      if (bangumiId != null && bangumiId > 0 && seriesStore != null) {
        final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
          p.basenameWithoutExtension(item.locator),
        );
        final seriesKey = DisplayInfoCoordinator.seriesKeyFor(
          item,
          identity,
          fallbackTitle: parsedName.title,
        );
        if (seriesKey.isNotEmpty) {
          final resolvedBangumiTitle = (bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: bangumiId,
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
    } catch (_) {
      // Losing the cache write must never fail an otherwise successful bind.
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
    final now = DateTime.now();
    try {
      if (bindingKey.isValid &&
          _danmakuBindingCache.get(bindingKey)?.isManual != true) {
        await _persistDanmakuBinding(
          DanmakuEpisodeBinding(
            mediaCanonicalId: bindingKey.mediaCanonicalId,
            episodeKey: bindingKey.episodeKey,
            episodeId: matched.episodeId,
            label: matched.label,
            serverUrl: matched.serverUrl,
            serverLabel: matched.serverLabel,
            updatedAt: now,
            isManual: false,
          ),
          identity,
        );
      }
      final seriesStore = _seriesBindingStore;
      final bangumiId = matched.bangumiId;
      if (bangumiId != null && bangumiId > 0 && seriesStore != null) {
        final seriesKey = DisplayInfoCoordinator.seriesKeyFor(
          item,
          identity,
          fallbackTitle: fallbackTitle,
        );
        if (seriesKey.isNotEmpty &&
            seriesStore.getSeries(seriesKey)?.isManual != true) {
          final resolvedTitle = (matched.bangumiTitle ?? '').trim();
          await seriesStore.putSeries(
            DanmakuSeriesBinding(
              seriesKey: seriesKey,
              bangumiId: bangumiId,
              bangumiTitle:
                  resolvedTitle.isNotEmpty ? resolvedTitle : matched.label,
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
    }
  }

  Future<DanmuMatchFetchResult?> _runSeriesOrTitleDanmakuMatch({
    required VelaDanmakuPipeline pipeline,
    required String seriesKey,
    required String fileName,
    required String? fileHash16Mb,
    required int fileSizeBytes,
    required String mediaTitle,
    required int? episodeNumber,
    required List<String> extraTitles,
    required Duration budget,
  }) async {
    final startedAt = DateTime.now();
    DanmuMatchFetchResult? matched;
    final bindingStore = _seriesBindingStore;
    if (episodeNumber != null &&
        episodeNumber > 0 &&
        bindingStore != null &&
        seriesKey.isNotEmpty) {
      final seriesBinding = bindingStore.getSeries(seriesKey);
      if (seriesBinding != null && !seriesBinding.isExpired(DateTime.now())) {
        matched = await pipeline.fetchSeriesBoundSidecarEpisode(
          bangumiId: seriesBinding.bangumiId,
          episodeNumber: episodeNumber,
          bangumiTitle: seriesBinding.bangumiTitle,
          serverUrl: seriesBinding.serverUrl,
          serverLabel: seriesBinding.serverLabel,
          deadlineOverride: budget,
        );
      }
    }
    if (matched == null || matched.comments.isEmpty) {
      final elapsed = DateTime.now().difference(startedAt);
      final remaining = budget - elapsed;
      if (remaining > Duration.zero) {
        matched = await pipeline.matchSidecarEpisode(
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          fallbackTitle: mediaTitle,
          fallbackEpisodeNumber: episodeNumber,
          extraTitles: extraTitles,
          deadlineOverride: remaining,
        );
      }
    }
    return matched;
  }

  Future<void> _loadDanmakuForCurrent(MediaItem item, int generation) async {
    _danmakuLoadStartedForCurrentItem = true;
    final identity = _currentIdentity;
    final episodeKey = identity?.episodeKey ?? item.id;
    String? sidecarPath;
    final fileSize = _safeFileLengthSync(item.locator);

    final provider = mediaProvider;
    if (provider is LocalFileMediaSourceProvider) {
      sidecarPath = await provider.findSiblingDanmakuSidecar(item.locator);
    }
    if (!_isCurrentMediaSession(generation)) return;

    // Identity resolution can still be in flight when the first media opens;
    // fall back to filename parsing so the danmaku match always receives the
    // absolute episode number (season mapping depends on it).
    final parsedName = LocalFileMediaSourceProvider.parseTitleAndEpisode(
      p.basenameWithoutExtension(item.locator),
    );

    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline) {
      final res = await danmakuPipeline.loadForEpisode(
        episodeKey: episodeKey,
        localSidecarPath: sidecarPath,
        mediaTitle: identity?.series.title ?? item.displayTitle,
        episodeNumber: identity?.episodeIndex,
      );
      if (!_isCurrentMediaSession(generation)) return;
      _danmakuSources = res.sources;
      _densityBuckets = res.densityBuckets;
      if (!_disposed) _onChanged();
      return;
    }

    final mediaTitle = identity?.series.title ?? parsedName.title;
    final episodeNumber =
        identity?.episodeNumber ?? parsedName.episodeNumber ?? identity?.episodeIndex;
    final fileName = p.basenameWithoutExtension(item.locator);
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: episodeKey,
    );
    final seriesKey = DisplayInfoCoordinator.seriesKeyFor(
      item,
      identity,
      fallbackTitle: parsedName.title,
    );
    final extraTitles =
        _extraTitlesFromDisplayInfo(_displayInfoForItem(item, identity));

    final bindingStore = _danmakuBindingCache;
    if (bindingStore is DiskDanmakuBindingStore && identity != null) {
      await bindingStore.resolveInherited(key: bindingKey, identity: identity);
      if (!_isCurrentMediaSession(generation)) return;
    }

    // Warm the sidecar process while phase 1 reads local files so a cold start
    // overlaps with disk I/O instead of eating the remote budget.
    unawaited(pipeline.ensureSidecarAvailable());

    var localReportedEmpty = false;
    var remoteReportedEmpty = false;
    var warmupSettled = false;
    var warmupElapsed = Duration.zero;
    DanmuMatchFetchResult? autoMatchedResult;

    void onUpdate(DanmakuAutoLoadUpdate update) {
      if (!_isCurrentMediaSession(generation)) return;
      if (update.generation != _danmakuAutoLoad.currentGeneration) return;

      switch (update.phase) {
        case DanmakuAutoLoadPhase.localReady:
          // The pipeline publishes the local sources before the remote phase.
          if (!update.hasAnyExternalSource) localReportedEmpty = true;

        case DanmakuAutoLoadPhase.remoteSupplemented:
          final remote = update.remoteSnapshot;
          if (remote == null) return;
          final matchedMeta = remote.fromBindingCache ? null : autoMatchedResult;
          final matchedBangumiId = matchedMeta?.bangumiId;
          if (matchedBangumiId != null && matchedBangumiId > 0) {
            _submitBangumi(generation, matchedBangumiId);
            if (!_isCurrentMediaSession(generation)) return;
          }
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
              bangumiId: matchedMeta?.bangumiId,
              bangumiTitle: matchedMeta?.bangumiTitle,
            ),
          );

        case DanmakuAutoLoadPhase.completed:
          // The remote pool is merged exactly once, in `remoteSupplemented`;
          // re-applying it here would rebuild the timeline a second time.
          if (!update.hasAnyExternalSource) remoteReportedEmpty = true;
          if (pipeline.totalMergedCount > 0) {
            if (!_localDanmakuHintShown) {
              _localDanmakuHintShown = true;
              final sources = pipeline.currentSources
                  .where((s) => s.sourceId != 'user_local' && s.commentCount > 0)
                  .toList(growable: false);
              _publishToast(
                '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
                subtitle: sources.isEmpty ? null : sources.first.label,
                kind: VelaToastKind.success,
              );
            }
          } else if (localReportedEmpty &&
              remoteReportedEmpty &&
              pipeline.canQuerySidecar) {
            // Both phases came back with nothing. `canQuerySidecar` only proves
            // an endpoint is *configured*, so reachability still has to be
            // confirmed asynchronously before the prompt may open; a missing
            // launcher (or a cold start that never listened) must never pop the
            // manual-search dialog.
            final starvedByWarmup = update.remoteTimedOut &&
                (!warmupSettled || warmupElapsed >= const Duration(seconds: 6));
            unawaited(
              _promptManualDanmakuSearchWhenSidecarReady(
                pipeline: pipeline,
                item: item,
                generation: update.generation,
                sessionGeneration: generation,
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

    final handle = _danmakuAutoLoad.startLoad(
      bindingKey: bindingKey,
      loadLocal: () async {
        final res = await pipeline.loadLocalOnly(
          episodeKey: episodeKey,
          localSidecarPath: sidecarPath,
          mediaDuration: _playbackState.duration,
        );
        return DanmakuLocalLoadSnapshot(
          hasExternalSidecar: pipeline.hasLocalFileSidecar,
          totalMergedCount: res.totalMergedCount,
        );
      },
      queryRemote: pipeline.canQuerySidecar,
      fetchBoundRemote: (binding, remainingBudget) async {
        final warmupStart = DateTime.now();
        final ok = await pipeline.ensureSidecarAvailable();
        warmupElapsed = DateTime.now().difference(warmupStart);
        warmupSettled = true;
        if (!ok) return null;
        final comments = await pipeline.fetchSidecarComments(
          binding.episodeId,
          serverUrl: binding.serverUrl,
          timeoutOverride: remainingBudget,
        );
        if (comments.isEmpty) return null;
        return DanmakuRemoteFetchSnapshot(
          episodeId: binding.episodeId,
          label: binding.label,
          serverUrl: binding.serverUrl,
          serverLabel: binding.serverLabel,
          comments: comments,
          fromBindingCache: true,
        );
      },
      autoMatchRemote: (remainingBudget) async {
        final warmupStart = DateTime.now();
        final ok = await pipeline.ensureSidecarAvailable();
        warmupElapsed = DateTime.now().difference(warmupStart);
        warmupSettled = true;
        if (!ok) return null;
        final activeIdentity = _currentIdentity ?? identity;
        final currentExtra = _extraTitlesFromDisplayInfo(
          _displayInfoForItem(item, activeIdentity),
        );
        final resolvedExtra =
            currentExtra.isNotEmpty ? currentExtra : extraTitles;
        final effectiveTitle =
            resolvedExtra.isNotEmpty ? resolvedExtra.first : mediaTitle;
        final matched = await _runSeriesOrTitleDanmakuMatch(
          pipeline: pipeline,
          seriesKey: seriesKey,
          fileName: fileName,
          fileHash16Mb: activeIdentity?.partialFileHash16Mb,
          fileSizeBytes: fileSize,
          mediaTitle: effectiveTitle,
          episodeNumber: episodeNumber,
          extraTitles: resolvedExtra,
          budget: remainingBudget,
        );
        if (matched == null || matched.comments.isEmpty) return null;
        autoMatchedResult = matched;
        return DanmakuRemoteFetchSnapshot(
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

  /// Opens the automatic manual-search prompt for the current episode only when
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
    bool canRecoverFromWarmupTimeout = false,
    String seriesKey = '',
    DanmakuBindingKey? bindingKey,
    String fileName = '',
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String mediaTitle = '',
    int? episodeNumber,
    String parsedTitle = '',
  }) async {
    // Fast path: the launch/probe already failed earlier in this load, so the
    // dialog must stay closed and no extra network work is needed.
    var sidecarError = pipeline.sidecarLastError.trim();
    var reachable = sidecarError.isEmpty;
    if (reachable) {
      reachable = await pipeline.ensureSidecarAvailable();
      sidecarError = pipeline.sidecarLastError.trim();
    }

    if (_disposed || _currentItem?.locator != item.locator) return;
    if (generation != _danmakuAutoLoad.currentGeneration) return;

    if (!reachable) {
      _publishToast(
        '未自动匹配到弹幕',
        subtitle: sidecarError.isEmpty ? null : sidecarError,
        kind: VelaToastKind.warning,
      );
      return;
    }

    if (canRecoverFromWarmupTimeout && !_hasMatchedRemoteDanmaku(pipeline)) {
      final extraTitles = _extraTitlesFromDisplayInfo(
        _displayInfoForItem(item, _currentIdentity),
      );
      final effectiveTitle =
          extraTitles.isNotEmpty ? extraTitles.first : mediaTitle;
      final recovered = await _runSeriesOrTitleDanmakuMatch(
        pipeline: pipeline,
        seriesKey: seriesKey,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: effectiveTitle,
        episodeNumber: episodeNumber,
        extraTitles: extraTitles,
        budget: _danmakuAutoLoad.budgets.totalRemoteBudget,
      );
      if (_disposed ||
          _currentItem?.locator != item.locator ||
          generation != _danmakuAutoLoad.currentGeneration) {
        return;
      }
      if (recovered != null && recovered.comments.isNotEmpty) {
        final effectiveKey = bindingKey ??
            DanmakuBindingKey(
              mediaCanonicalId: _currentIdentity?.series.canonicalId ?? item.id,
              episodeKey: _currentIdentity?.episodeKey ?? item.id,
            );
        await _applyRecoveredRemoteDanmaku(
          pipeline: pipeline,
          item: item,
          sessionGeneration: sessionGeneration,
          bindingKey: effectiveKey,
          fallbackTitle: parsedTitle,
          matched: recovered,
          generation: generation,
        );
        return;
      }
    }

    _publishToast(
      '未自动匹配到弹幕',
      subtitle: '请通过本地 danmu_api 手动搜索绑定',
      kind: VelaToastKind.warning,
    );
    openManualDanmakuSearch(automatic: true);
  }

  Future<void> retryWithDisplayInfo({
    required MediaDisplayInfo info,
    required String rawPath,
  }) async {
    if (_disposed) return;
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
    if (_danmakuBangumiRetryGeneration == gen) return;

    final pipeline = danmakuPipeline;
    if (pipeline is! VelaDanmakuPipeline || !pipeline.canQuerySidecar) return;
    if (_hasMatchedRemoteDanmaku(pipeline)) return;

    final identity = _currentIdentity;
    final episodeKey = identity?.episodeKey ?? item.id;
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: identity?.series.canonicalId ?? item.id,
      episodeKey: episodeKey,
    );
    if (bindingKey.isValid &&
        _danmakuBindingCache.get(bindingKey)?.isManual == true) {
      return;
    }

    final extraTitles = _extraTitlesFromDisplayInfo(info);
    if (extraTitles.isEmpty) return;

    _danmakuBangumiRetryGeneration = gen;
    final ok = await pipeline.ensureSidecarAvailable();
    if (!ok ||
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
      p.basenameWithoutExtension(item.locator),
    );
    final episodeNumber =
        identity?.episodeNumber ?? parsedName.episodeNumber ?? identity?.episodeIndex;
    final fileName = p.basenameWithoutExtension(item.locator);
    final fileSize = _safeFileLengthSync(item.locator);

    final matched = await pipeline.matchSidecarEpisode(
      fileName: fileName,
      fileHash16Mb: identity?.partialFileHash16Mb,
      fileSizeBytes: fileSize,
      fallbackTitle: info.primaryTitle,
      fallbackEpisodeNumber: episodeNumber,
      extraTitles: extraTitles,
      deadlineOverride: _danmakuAutoLoad.budgets.totalRemoteBudget,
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
    required MediaItem item,
    required int sessionGeneration,
    required DanmakuBindingKey bindingKey,
    required String fallbackTitle,
    required DanmuMatchFetchResult matched,
    required int generation,
  }) async {
    await pipeline.applyRemoteComments(
      episodeKey: bindingKey.episodeKey,
      comments: matched.comments,
      label: matched.label,
      serverUrl: matched.serverUrl,
      serverLabel: matched.serverLabel,
      episodeId: matched.episodeId,
      bangumiId: matched.bangumiId,
      bangumiTitle: matched.bangumiTitle,
    );
    if (_disposed ||
        _currentItem?.locator != item.locator ||
        generation != _danmakuAutoLoad.currentGeneration) {
      return;
    }
    if (!_isCurrentMediaSession(sessionGeneration)) return;
    final id = matched.bangumiId;
    if (id != null && id > 0) _submitBangumi(sessionGeneration, id);
    if (!_isCurrentMediaSession(sessionGeneration)) return;
    await _persistAutoDanmakuBindings(
      item: item,
      identity: _currentIdentity,
      bindingKey: bindingKey,
      fallbackTitle: fallbackTitle,
      matched: matched,
      generation: generation,
    );
    if (!_isCurrentMediaSession(sessionGeneration)) return;
    if (!_localDanmakuHintShown && pipeline.totalMergedCount > 0) {
      _localDanmakuHintShown = true;
      _publishToast(
        '弹幕加载成功 · 共 ${pipeline.totalMergedCount} 条',
        subtitle: matched.label,
        kind: VelaToastKind.success,
      );
    }
  }

  /// Merges a phase-2 remote pool into the already-published timeline.
  Future<DanmakuLoadResult> _applyRemoteDanmaku(
    VelaDanmakuPipeline pipeline,
    MediaItem item,
    DanmakuRemoteFetchSnapshot remote, {
    int? bangumiId,
    String? bangumiTitle,
  }) =>
    pipeline.applyRemoteComments(
      episodeKey: _currentIdentity?.episodeKey ?? item.id,
      comments: remote.comments,
      label: remote.label,
      serverUrl: remote.serverUrl,
      serverLabel: remote.serverLabel,
      episodeId: remote.episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
    );

  bool get globalDanmakuVisible => _globalDanmakuVisible;
  int get globalDanmakuOffsetMs => _globalDanmakuOffsetMs;
  DanmakuFilterConfig get globalDanmakuFilterConfig => _globalDanmakuFilter;
  int? get activeSeriesDanmakuOffsetMs => _seriesDanmakuOffsetMs;

  void toggleDanmakuVisible() {
    _danmakuVisible = !_danmakuVisible;
    if (_seriesDanmakuEnabled == null) {
      _globalDanmakuVisible = _danmakuVisible;
    }
    final pipeline = danmakuPipeline;
    if (pipeline is VelaDanmakuPipeline) {
      unawaited(pipeline.updatePlaybackActivity(
        mediaActive: _mediaVisible,
        danmakuEnabled: _danmakuVisible,
      ));
    }
    _danmakuSettingsChanges.value++;
    _onChanged();
  }

  Future<void> setGlobalDanmakuOffsetMs(int offsetMs) async {
    if (_disposed || _globalDanmakuOffsetMs == offsetMs) return;
    _globalDanmakuOffsetMs = offsetMs;
    _lastWrittenOffsetMs.clear();
    await _syncAllSourceOffsets();
  }

  /// Applies single-series danmaku overrides ephemerally without modifying
  /// global defaults ([_globalDanmakuVisible], [_globalDanmakuOffsetMs],
  /// [_globalDanmakuFilter], or `DiskDanmakuBindingStore`).
  Future<void> applySeriesDanmakuPreferences(
    SeriesPreference? pref, {
    bool clearSourceAdjustments = true,
  }) async {
    if (_disposed) return;
    if (clearSourceAdjustments) {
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

  Future<void> _loadDanmakuPreferences() async {
    final store = _danmakuBindingCache;
    if (store is! DiskDanmakuBindingStore) return;
    final initialFilter = danmakuFilterConfig;
    final initialStyle = _danmakuStyle;
    await store.load();
    if (_disposed || !identical(initialFilter, danmakuFilterConfig) ||
        initialStyle != _danmakuStyle) {
      return;
    }
    final saved = store.danmakuPreferences;
    if (saved == null) return;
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
    final episodeKey =
        _currentIdentity?.episodeKey ?? _currentItem?.id ?? 'default-session';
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
    _publishToast(
      res.persistedLocally ? '弹幕已发送（本地已保存）' : '弹幕已发送',
      subtitle: trimmed,
      kind: VelaToastKind.success,
    );
  }

  Future<void> adjustSourceOffset(String sourceId, Duration delta) async {
    final source = _danmakuSources.where((s) => s.sourceId == sourceId).firstOrNull;
    if (source == null) return;
    final nextAdjustment =
        (_sourceAdjustmentsMs[sourceId] ?? 0) + delta.inMilliseconds;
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
    _syncingSourceOffsets = true;
    try {
      for (final source in _danmakuSources.toList(growable: false)) {
        if (_disposed) break;
        if (source.sourceId == 'user_local') continue;
        final hasAdjustment = _sourceAdjustmentsMs.containsKey(source.sourceId);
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

  Future<void> toggleSourceEnabled(String sourceId, bool enabled) =>
      danmakuPipeline.setSourceEnabled(sourceId, enabled);


  void dispose() {
    if (_disposed) return;
    _disposed = true;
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
