import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_settings_store.dart';
import '../config/vela_data_dir.dart';
import 'danmaku_block_rule_store.dart';
import 'danmaku_parser.dart';
import 'danmaku_style.dart';
import 'danmu_api_sidecar_client.dart';

class _DanmakuSourceBucket {
  _DanmakuSourceBucket({
    required this.info,
    required this.rawComments,
  });

  DanmakuSourceInfo info;
  final List<DanmakuComment> rawComments;
  int? manualOffsetMs;

  void setInfo({Duration? offset, bool? enabled, int? commentCount, String? label}) {
    info = DanmakuSourceInfo(
      sourceId: info.sourceId,
      providerName: info.providerName,
      label: label ?? info.label,
      commentCount: commentCount ?? info.commentCount,
      offset: offset ?? info.offset,
      enabled: enabled ?? info.enabled,
    );
  }
}

/// Contract 3 implementation: multi-source danmaku aggregator, deduplicator,
/// per-source offset manager, 120Hz binary-search `queryWindow` provider, and
/// `user-danmaku` persistence store.
class VelaDanmakuPipeline implements DanmakuPipeline {
  VelaDanmakuPipeline({
    this._sidecarClient,
    this.runtimeSettings,
    String? userDanmakuDir,
    this._blockRuleStore,
  }) : _userDanmakuDir = userDanmakuDir ?? defaultUserDanmakuDir() {
    _blockRuleStore?.configListenable.addListener(_handleBlockRulesChanged);
  }

  final DanmuApiSidecarClient? _sidecarClient;

  /// The same store instance used by the playback owner and control center.
  final AppSettingsStore? runtimeSettings;
  final DanmakuBlockRuleStore? _blockRuleStore;
  final String _userDanmakuDir;
  final StreamController<List<DanmakuSourceInfo>> _sourcesController =
      StreamController<List<DanmakuSourceInfo>>.broadcast();

  final Map<String, _DanmakuSourceBucket> _sources =
      <String, _DanmakuSourceBucket>{};

  DanmakuFilterConfig _filterConfig = const DanmakuFilterConfig();
  bool _hasPresentationPreferences = false;
  List<DanmakuComment> _mergedComments = const <DanmakuComment>[];
  Map<String, int> _mergeCountsById = const <String, int>{};
  Set<String> _formattedBurstIds = const <String>{};
  Map<String, DanmakuAlignmentResult> _alignmentResults = const {};
  List<DanmakuDensityBucket> _densityBuckets = const <DanmakuDensityBucket>[];
  List<DanmakuBurstItem> _burstItems = const [];
  List<DanmakuBurstPeak> _burstPeaks = const [];
  int? _lastMatchedEpisodeId;
  String _lastMatchedLabel = '';
  String _lastMatchedServerUrl = '';
  String _lastMatchedServerLabel = '';
  int? _lastMatchedBangumiId;
  String? _lastMatchedBangumiTitle;
  Duration _mediaDuration = Duration.zero;
  int _heatmapSegments = 120;
  int _timelineRevision = 0;
  final _timelineChanges = ValueNotifier<int>(0);
  int _seekRevision = 0;
  double _playbackRate = 1;
  DanmakuPresentationStyle? _presentationStyle;
  bool _disposed = false;
  bool? _playbackAllowsRemote;
  bool _lowMemoryMode = false;
  int _episodeRevision = 0;
  ({String episodeKey, DanmuMatchFetchResult result})? _cachedRemote;

  static String defaultUserDanmakuDir() {
    return VelaDataDir.current().child('user-danmaku');
  }

  @override
  Stream<List<DanmakuSourceInfo>> get sourcesStream => _sourcesController.stream;

  List<DanmakuSourceInfo> get currentSources => _sources.values
      .map((b) => b.info)
      .toList(growable: false);

  List<DanmakuDensityBucket> get currentDensityBuckets => _densityBuckets;

  List<DanmakuBurstPeak> get currentBurstPeaks => _burstPeaks;

  DanmakuBlockRuleStore? get blockRuleStore => _blockRuleStore;

  DanmakuFilterConfig get filterConfig => _filterConfig;

  int get timelineRevision => _timelineRevision;
  Listenable get timelineChanges => _timelineChanges;
  bool get hasPresentationPreferences => _hasPresentationPreferences;
  Map<String, DanmakuAlignmentResult> get alignmentResults => _alignmentResults;
  int get seekRevision => _seekRevision;
  double get playbackRate => _playbackRate;
  DanmakuPresentationStyle? get presentationStyle => _presentationStyle;

  List<DanmakuComment> get mergedComments => _mergedComments;

  int mergeCountFor(String commentId) => _mergeCountsById[commentId] ?? 1;
  bool hasFormattedBurst(String commentId) => _formattedBurstIds.contains(commentId);

  void markPlaybackSeek() => _seekRevision++;

  void setPlaybackRate(double rate) {
    if (rate.isFinite && rate > 0) _playbackRate = rate;
  }

  bool get hasSidecarClient =>
      _sidecarClient != null && _sidecarClient.isConfigured;

  bool get hasMatchedExternalSource => _sources.entries.any(
        (entry) =>
            entry.key != 'user_local' &&
            entry.value.info.enabled &&
            entry.value.rawComments.isNotEmpty,
      );

  /// Whether phase 1 local loading attached a non-user danmaku file (the
  /// adjacent `.xml` / `.json` sidecar). Drives the C2 coordinator's
  /// `hasExternalSidecar` flag so a local hit suppresses the manual-search
  /// prompt even if the remote phase times out.
  bool get hasLocalFileSidecar => _sources.entries.any(
        (entry) =>
            entry.key == 'local_sidecar' &&
            entry.value.info.enabled &&
            entry.value.rawComments.isNotEmpty,
      );

  int get totalMergedCount => _mergedComments.length;

  /// Episode id resolved by the last automatic sidecar match, if any. Used to
  /// drive the classic mpv-OSD renderer with an already-verified identity.
  int? get lastMatchedEpisodeId => _lastMatchedEpisodeId;

  String get lastMatchedLabel => _lastMatchedLabel;

  /// Endpoint that owns [lastMatchedEpisodeId]; required to re-fetch or to
  /// drive the classic mpv renderer.
  String get lastMatchedServerUrl => _lastMatchedServerUrl;

  String get lastMatchedServerLabel => _lastMatchedServerLabel;

  int? get lastMatchedBangumiId => _lastMatchedBangumiId;

  String? get lastMatchedBangumiTitle => _lastMatchedBangumiTitle;

  void updateMediaDuration(Duration duration) {
    if (duration <= Duration.zero || duration == _mediaDuration) return;
    _mediaDuration = duration;
    _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  @override
  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
    String? fileNameForMatch,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    Duration? mediaDuration,
    bool querySidecarApi = true,
    List<String> extraTitles = const <String>[],
  }) async {
    final revision = ++_episodeRevision;
    await _loadEpisodeFiles(
      revision,
      episodeKey,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
    );
    if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);

    // 3. Query out-of-process `danmu_api` HTTP sidecar (if running / configured).
    final client = _sidecarClient;
    if (querySidecarApi && client != null && canQuerySidecar) {
      final ok = await ensureSidecarAvailable();
      if (ok && _isCurrentEpisode(revision)) {
        final matched = await client.matchAndFetch(
          sourceId: 'danmu_api',
          fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          videoDurationSeconds: _mediaDuration.inSeconds,
          fallbackTitle: mediaTitle,
          fallbackEpisodeNumber: episodeNumber,
          extraTitles: extraTitles,
        );
        if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);
        if (matched != null && matched.comments.isNotEmpty && canQuerySidecar) {
          _cacheAndSetRemote(episodeKey, matched);
        }
      }
    }

    if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);
    _rebuildMergedTimeline();
    _emitSources();

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  /// Phase 1 of progressive loading: restores local user comments plus the
  /// adjacent `.xml` / `.json` sidecar only, with no network I/O.
  ///
  /// Split out of [loadForEpisode] so [DanmakuAutoLoadCoordinator] can show
  /// local danmaku within its 2.5 s budget while the remote phase keeps
  /// running in the background.
  Future<DanmakuLoadResult> loadLocalOnly({
    required String episodeKey,
    String? localSidecarPath,
    int heatmapSegments = 120,
    Duration? mediaDuration,
  }) async {
    final revision = ++_episodeRevision;
    await _loadEpisodeFiles(
      revision,
      episodeKey,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
    );
    if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);
    _rebuildMergedTimeline();
    _emitSources();

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  bool _isCurrentEpisode(int revision) =>
      !_disposed && revision == _episodeRevision;

  DanmakuLoadResult _discardedLoad(String episodeKey) => DanmakuLoadResult(
    episodeKey: episodeKey,
    sources: const [],
    totalMergedCount: 0,
    densityBuckets: const [],
  );

  Future<void> _loadEpisodeFiles(
    int revision,
    String episodeKey,
    String? localSidecarPath,
    int heatmapSegments,
    Duration? mediaDuration,
  ) async {
    if (_disposed) return;
    _sources.clear();
    _heatmapSegments = heatmapSegments;
    _lastMatchedEpisodeId = null;
    _lastMatchedLabel = '';
    _lastMatchedServerUrl = '';
    _lastMatchedServerLabel = '';
    _lastMatchedBangumiId = null;
    _lastMatchedBangumiTitle = null;
    if (mediaDuration != null && mediaDuration > Duration.zero) {
      _mediaDuration = mediaDuration;
    }

    // 1. Always restore local user-sent comments for this episodeKey first.
    await _loadUserDanmakuFile(episodeKey, revision);
    if (!_isCurrentEpisode(revision)) return;

    // 2. Load adjacent `.xml` / `.json` sidecar if present.
    if (localSidecarPath != null && localSidecarPath.isNotEmpty) {
      await _loadLocalFileSource(
        localSidecarPath,
        revision: revision,
        sourceId: 'local_sidecar',
        providerName: '本地弹幕文件',
      );
    }

    final cached = _cachedRemote;
    if (_isCurrentEpisode(revision) &&
        runtimeSettings?.lowMemoryMode == true &&
        cached != null &&
        cached.episodeKey == episodeKey) {
      _cacheAndSetRemote(episodeKey, cached.result);
    }
  }

  void _cacheAndSetRemote(String episodeKey, DanmuMatchFetchResult result) {
    // Keep one already parsed pool in memory for exact-key offline replay.
    _cachedRemote = (episodeKey: episodeKey, result: result);
    _setRemoteComments(
      comments: result.comments,
      label: result.label,
      serverUrl: result.serverUrl,
      serverLabel: result.serverLabel,
      episodeId: result.episodeId,
      bangumiId: result.bangumiId,
      bangumiTitle: result.bangumiTitle,
      sourceId: 'danmu_api',
    );
  }

  /// Phase 2 of progressive loading: merges a remote comment pool into the
  /// timeline that phase 1 already published.
  ///
  /// Only the `danmu_api` source bucket is replaced; local sources stay
  /// untouched. `timelineRevision` still increments exactly once through
  /// [_rebuildMergedTimeline], which is what `DanmakuCanvasOverlay` relies on
  /// to sync incrementally instead of rebuilding its painter.
  Future<DanmakuLoadResult> applyRemoteComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
  }) async {
    if (_disposed) return _discardedLoad(episodeKey);
    if (comments.isNotEmpty) {
      if (sourceId == 'danmu_api' && episodeId != null) {
        _cacheAndSetRemote(
          episodeKey,
          DanmuMatchFetchResult(
            label: label,
            episodeId: episodeId,
            comments: List<DanmakuComment>.unmodifiable(comments),
            serverUrl: serverUrl,
            serverLabel: serverLabel,
            bangumiId: bangumiId,
            bangumiTitle: bangumiTitle,
          ),
        );
      } else {
        _setRemoteComments(
          comments: comments,
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
          sourceId: sourceId,
        );
      }
      _rebuildMergedTimeline();
      _emitSources();
    }
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  void _setRemoteComments({
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    required int? episodeId,
    required int? bangumiId,
    required String? bangumiTitle,
    required String sourceId,
  }) {
    _lastMatchedEpisodeId = episodeId;
    _lastMatchedLabel = label;
    _lastMatchedServerUrl = serverUrl;
    _lastMatchedServerLabel = serverLabel;
    _lastMatchedBangumiId = bangumiId;
    _lastMatchedBangumiTitle = bangumiTitle;
    final previous = _sources[sourceId];
    _sources[sourceId] = _DanmakuSourceBucket(
      info: DanmakuSourceInfo(
        sourceId: sourceId,
        providerName: 'danmu_api',
        label: label,
        commentCount: comments.length,
        enabled: previous?.info.enabled ?? true,
      ),
      rawComments: List<DanmakuComment>.of(comments),
    )..manualOffsetMs = previous?.manualOffsetMs;
  }

  SidecarLifecycle? get sidecarLifecycle => _sidecarClient;

  Stream<SidecarLifecycleState> get sidecarStateChanges =>
      _sidecarClient?.stateChanges ?? const Stream.empty();

  /// Last sidecar launch/probe error (empty when healthy).
  String get sidecarLastError => sidecarLifecycle?.lastError ?? '';

  /// Path of the sidecar stdout/stderr mirror, when the client spawned it.
  String get sidecarLogPath => sidecarLifecycle?.sidecarLogPath ?? '';

  /// Whether automatic HTTP matching is allowed for this playback session.
  bool get canQuerySidecar =>
      !_disposed &&
      hasSidecarClient &&
      (_playbackAllowsRemote ?? (runtimeSettings == null)) &&
      runtimeSettings?.lowMemoryMode != true;

  /// Called by the playback owner when media or danmaku visibility changes.
  /// An active-to-active episode switch keeps the existing startup in flight.
  Future<void> updatePlaybackActivity({
    required bool mediaActive,
    required bool danmakuEnabled,
  }) async {
    if (_disposed) return;
    final allowsRemote = mediaActive && danmakuEnabled;
    if (_playbackAllowsRemote == allowsRemote) return;
    _playbackAllowsRemote = allowsRemote;
    if (!allowsRemote) {
      await _sidecarClient?.stop();
    } else {
      unawaited(ensureSidecarAvailable());
    }
  }

  /// Applies preferences from the same store that owns playback settings.
  Future<void> refreshRuntimePreferences() async {
    if (_disposed) return;
    final lowMemory = runtimeSettings?.lowMemoryMode ?? false;
    if (_lowMemoryMode == lowMemory) return;
    _lowMemoryMode = lowMemory;
    _sidecarClient?.setLowMemoryMode(lowMemory);
    if (lowMemory) {
      await _sidecarClient?.stop();
    } else if (_playbackAllowsRemote == true) {
      unawaited(ensureSidecarAvailable());
    }
  }

  /// Starts (or reuses) the local sidecar process. Returns false when it never
  /// became reachable, so the C2 coordinator can skip its remote phase.
  Future<bool> ensureSidecarAvailable() async {
    final lifecycle = sidecarLifecycle;
    if (lifecycle == null || !canQuerySidecar) return false;
    return await lifecycle.ensureSidecarAvailable() && canQuerySidecar;
  }

  /// Fetches one already-bound episode id, capped by [timeoutOverride] (the
  /// caller's remaining C2 budget).
  Future<List<DanmakuComment>> fetchSidecarComments(
    int episodeId, {
    String? serverUrl,
    Duration? timeoutOverride,
  }) async {
    final client = _sidecarClient;
    if (client == null || !canQuerySidecar) {
      return const <DanmakuComment>[];
    }
    return client.fetchCommentsByEpisodeId(
      episodeId,
      sourceId: 'danmu_api',
      server: serverUrl,
      timeoutOverride: timeoutOverride,
    );
  }

  /// Runs the automatic hash/filename match, capped by [deadlineOverride].
  Future<DanmuMatchFetchResult?> matchSidecarEpisode({
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? deadlineOverride,
  }) async {
    final client = _sidecarClient;
    if (client == null || !canQuerySidecar) return null;
    return client.matchAndFetch(
      sourceId: 'danmu_api',
      fileName: fileName,
      fileHash16Mb: fileHash16Mb,
      fileSizeBytes: fileSizeBytes,
      videoDurationSeconds: _mediaDuration.inSeconds,
      fallbackTitle: fallbackTitle,
      fallbackEpisodeNumber: fallbackEpisodeNumber,
      extraTitles: extraTitles,
      deadlineOverride: deadlineOverride,
    );
  }

  /// Fetches episode danmaku directly for a series-bound bangumi without
  /// running anime search.
  Future<DanmuMatchFetchResult?> fetchSeriesBoundSidecarEpisode({
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    final client = _sidecarClient;
    if (client == null || !canQuerySidecar) return null;
    return client.fetchEpisodeByBangumiId(
      sourceId: 'danmu_api',
      bangumiId: bangumiId,
      episodeNumber: episodeNumber,
      bangumiTitle: bangumiTitle,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      deadlineOverride: deadlineOverride,
    );
  }

  /// Searches anime candidates from the configured `danmu_api` sidecar.
  ///
  /// [onPartialResults] is forwarded verbatim to
  /// [DanmuApiSidecarClient.searchAnime], which emits one batch per endpoint as
  /// soon as that endpoint settles.
  Future<List<DanmuAnimeSearchResult>> searchSidecarAnime(
    String keyword, {
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final client = _sidecarClient;
    if (client == null || !await _ensureManualSidecar(client)) {
      return const <DanmuAnimeSearchResult>[];
    }
    return client.searchAnime(keyword, onPartialResults: onPartialResults);
  }

  Future<bool> _ensureManualSidecar(DanmuApiSidecarClient client) async {
    if (_disposed || !client.isConfigured) return false;
    client.setLowMemoryMode(runtimeSettings?.lowMemoryMode ?? false);
    return await client.ensureSidecarAvailable() && !_disposed;
  }

  /// Fetches episodes for [bangumiId] from the endpoint that produced the
  /// search result (falls back to the primary sidecar).
  Future<List<DanmuEpisodeInfo>> fetchSidecarEpisodes(
    String bangumiId, {
    String? serverUrl,
  }) async {
    final client = _sidecarClient;
    if (client == null || !await _ensureManualSidecar(client)) {
      return const <DanmuEpisodeInfo>[];
    }
    return client.fetchBangumiEpisodes(bangumiId, server: serverUrl);
  }

  /// Fetches and binds a manually selected episode from `danmu_api`.
  Future<DanmakuLoadResult> bindSidecarEpisode({
    required String episodeKey,
    required int episodeId,
    required String label,
    String? serverUrl,
    String? serverLabel,
    int? bangumiId,
    String? bangumiTitle,
    Duration? mediaDuration,
  }) async {
    final revision = _episodeRevision;
    if (mediaDuration != null && mediaDuration > Duration.zero) {
      _mediaDuration = mediaDuration;
    }
    final client = _sidecarClient;
    if (client != null &&
        await _ensureManualSidecar(client) &&
        _isCurrentEpisode(revision)) {
      final comments = await client.fetchCommentsByEpisodeId(
        episodeId,
        sourceId: 'danmu_api',
        server: serverUrl,
      );
      if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);
      if (comments.isNotEmpty) {
        return applyRemoteComments(
          episodeKey: episodeKey,
          comments: comments,
          label: label,
          serverUrl: serverUrl ?? '',
          serverLabel: serverLabel ?? '',
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
        );
      }
    }
    if (!_isCurrentEpisode(revision)) return _discardedLoad(episodeKey);
    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  /// Attaches an arbitrary local `.xml` or `.json` danmaku file on top of
  /// currently loaded sources (e.g. via drag-and-drop or manual import).
  Future<DanmakuSourceInfo?> attachLocalDanmakuFile(String filePath) async {
    final revision = _episodeRevision;
    final sourceId = 'file_${p.basename(filePath)}_${filePath.hashCode.abs()}';
    await _loadLocalFileSource(
      filePath,
      revision: revision,
      sourceId: sourceId,
      providerName: '导入弹幕',
    );
    if (!_isCurrentEpisode(revision)) return null;
    _rebuildMergedTimeline();
    _emitSources();
    return _sources[sourceId]?.info;
  }

  Future<void> _loadLocalFileSource(
    String filePath, {
    required int revision,
    required String sourceId,
    required String providerName,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) return;
    try {
      final raw = await file.readAsString();
      final ext = p.extension(filePath).toLowerCase();
      final parsed = ext == '.json'
          ? DanmakuParser.parseJson(raw, sourceId: sourceId)
          : DanmakuParser.parseXml(raw, sourceId: sourceId);
      if (parsed.isEmpty || !_isCurrentEpisode(revision)) return;

      _sources[sourceId] = _DanmakuSourceBucket(
        info: DanmakuSourceInfo(
          sourceId: sourceId,
          providerName: providerName,
          label: p.basename(filePath),
          commentCount: parsed.length,
        ),
        rawComments: parsed,
      );
    } catch (_) {
      // Ignore malformed external danmaku file without crashing playback.
    }
  }

  Future<void> _loadUserDanmakuFile(String episodeKey, int revision) async {
    final file = _userDanmakuFileFor(episodeKey);
    if (!await file.exists()) return;
    try {
      final raw = await file.readAsString();
      final parsed = DanmakuParser.parseJson(
        raw,
        sourceId: 'user_local',
        isSelfDefault: true,
      );
      if (parsed.isEmpty || !_isCurrentEpisode(revision)) return;
      _sources['user_local'] = _DanmakuSourceBucket(
        info: DanmakuSourceInfo(
          sourceId: 'user_local',
          providerName: '本地发送记录',
          label: '我的弹幕 (${parsed.length})',
          commentCount: parsed.length,
        ),
        rawComments: parsed,
      );
    } catch (_) {}
  }

  @override
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  }) {
    if (_mergedComments.isEmpty) return const <DanmakuComment>[];

    final minTime = position - lookbehind;
    final maxTime = position + lookahead;

    final startIdx = _lowerBound(_mergedComments, minTime);
    final endIdx = _upperBound(_mergedComments, maxTime);
    if (startIdx >= endIdx) return const <DanmakuComment>[];
    return _mergedComments.sublist(startIdx, endIdx);
  }

  @override
  Future<void> setSourceOffset(String sourceId, Duration offset) async {
    final bucket = _sources[sourceId];
    if (bucket == null) return;
    bucket.manualOffsetMs = offset.inMilliseconds;
    _rebuildMergedTimeline();
    _emitSources();
  }

  @override
  Future<void> setSourceEnabled(String sourceId, bool enabled) async {
    final bucket = _sources[sourceId];
    if (bucket == null) return;
    bucket.setInfo(enabled: enabled);
    _rebuildMergedTimeline();
    _emitSources();
  }

  @override
  Future<void> updateFilter(
    DanmakuFilterConfig config, {
    DanmakuPresentationStyle? presentationStyle,
  }) async {
    final previous = _filterConfig;
    _filterConfig = config;
    _presentationStyle = presentationStyle ?? _presentationStyle;
    _hasPresentationPreferences = true;
    if (previous.scriptMode != config.scriptMode ||
        previous.burstClusterEnabled != config.burstClusterEnabled ||
        previous.autoAlignEnabled != config.autoAlignEnabled ||
        previous.effectiveDedupStrength != config.effectiveDedupStrength ||
        previous.showScroll != config.showScroll ||
        previous.showTop != config.showTop ||
        previous.showBottom != config.showBottom ||
        previous.showAdvanced != config.showAdvanced ||
        previous.showColored != config.showColored ||
        !listEquals(previous.blockedKeywords, config.blockedKeywords)) {
      _rebuildMergedTimeline(
        alignSources: previous.autoAlignEnabled != config.autoAlignEnabled,
      );
    } else {
      _bumpTimelineRevision();
    }
  }

  @override
  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request) async {
    final comment = DanmakuComment(
      id: 'self-${DateTime.now().microsecondsSinceEpoch}',
      sourceId: 'user_local',
      timestamp: request.timestamp < Duration.zero
          ? Duration.zero
          : request.timestamp,
      text: request.text.trim(),
      mode: request.mode,
      colorArgb: request.colorArgb,
      fontSize: request.fontSize,
      isSelf: true,
    );

    final existingBucket = _sources['user_local'];
    if (existingBucket != null) {
      existingBucket.rawComments.add(comment);
      existingBucket.setInfo(
        label: '我的弹幕 (${existingBucket.rawComments.length})',
        commentCount: existingBucket.rawComments.length,
      );
    } else {
      _sources['user_local'] = _DanmakuSourceBucket(
        info: const DanmakuSourceInfo(
          sourceId: 'user_local',
          providerName: '本地发送记录',
          label: '我的弹幕 (1)',
          commentCount: 1,
        ),
        rawComments: <DanmakuComment>[comment],
      );
    }

    final persisted = await _persistUserDanmaku(request.episodeKey);
    _rebuildMergedTimeline(alignSources: false);
    _emitSources();

    return DanmakuSendResult(
      comment: comment,
      persistedLocally: persisted,
      syncedUpstream: false,
      upstreamError: request.syncUpstream
          ? 'Stage 1 仅支持本地持久化回显，上游写回将在后续账号阶段接入'
          : null,
    );
  }

  Future<bool> _persistUserDanmaku(String episodeKey) async {
    final bucket = _sources['user_local'];
    if (bucket == null) return false;
    try {
      final file = _userDanmakuFileFor(episodeKey);
      await file.parent.create(recursive: true);
      final encoded = bucket.rawComments
          .map(
            (c) => <String, Object?>{
              'id': c.id,
              'timestampMs': c.timestamp.inMilliseconds,
              'mode': c.mode.name,
              'colorArgb': c.colorArgb,
              'fontSize': c.fontSize,
              'text': c.text,
              'isSelf': true,
            },
          )
          .toList(growable: false);
      await file.writeAsString(jsonEncode(encoded));
      return true;
    } catch (_) {
      return false;
    }
  }

  File _userDanmakuFileFor(String episodeKey) {
    final safeName = episodeKey.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
    return File(p.join(_userDanmakuDir, '$safeName.json'));
  }

  void _updateSourceAlignment() {
    // Self-sent comments are already on the media clock.
    _DanmakuSourceBucket? reference;
    if (_filterConfig.autoAlignEnabled) {
      for (final bucket in _sources.values) {
        if (!bucket.info.enabled || bucket.info.sourceId == 'user_local') {
          continue;
        }
        if (reference == null ||
            bucket.rawComments.length > reference.rawComments.length) {
          reference = bucket;
        }
      }
    }
    List<int>? referenceTimes;
    final results = <String, DanmakuAlignmentResult>{};
    for (final bucket in _sources.values) {
      final sourceId = bucket.info.sourceId;
      final manual = bucket.manualOffsetMs;
      final canAlign = reference != null && !identical(reference, bucket) &&
          bucket.info.enabled && sourceId != 'user_local';
      final result = canAlign
          ? DanmakuCrossSourceAligner.align(
              sourceId: sourceId,
              referenceTimestampsMs: referenceTimes ??= [
                for (final comment in reference.rawComments)
                  comment.timestamp.inMilliseconds,
              ],
              targetTimestampsMs: [
                for (final comment in bucket.rawComments)
                  comment.timestamp.inMilliseconds,
              ],
              manualOffsetMs: manual,
            )
          : DanmakuAlignmentResult(
              sourceId: sourceId,
              suggestedOffsetMs: 0,
              appliedOffsetMs: manual ?? 0,
              confidence: 0,
              autoApplied: false,
              manualOverride: manual != null,
              reason: identical(reference, bucket) ? 'reference' : null,
            );
      results[sourceId] = result;
      bucket.setInfo(offset: Duration(milliseconds: result.appliedOffsetMs));
    }
    _alignmentResults = Map.unmodifiable(results);
  }

  void _handleBlockRulesChanged() {
    _rebuildMergedTimeline(alignSources: false);
  }

  void _rebuildMergedTimeline({bool alignSources = true}) {
    if (alignSources) _updateSourceAlignment();
    final combined = <DanmakuComment>[];
    final convertedText = <String, String>{};
    final matcher = DanmakuBlockMatcher.compile(
      config: _blockRuleStore?.current ?? DanmakuBlockListConfig.defaults,
      legacyBlockedKeywords: _filterConfig.blockedKeywords,
    );

    for (final bucket in _sources.values) {
      if (!bucket.info.enabled) continue;
      final offset = bucket.info.offset;
      for (final c in bucket.rawComments) {
        if (!_isModeAllowed(c.mode)) continue;
        if (!_filterConfig.showColored && c.colorArgb != 0xFFFFFFFF) continue;
        final text = _filterConfig.scriptMode == DanmakuScriptMode.original
            ? c.text
            : convertedText.putIfAbsent(
                c.text,
                () => DanmakuTextConverter.convert(c.text, _filterConfig.scriptMode),
              );
        if (matcher.isBlocked(c.text, convertedText: text)) continue;
        final shifted = c.timestamp + offset;
        if (shifted < Duration.zero) continue;
        combined.add(
          offset == Duration.zero && text == c.text
              ? c
              : DanmakuComment(
                  id: c.id,
                  sourceId: c.sourceId,
                  timestamp: shifted,
                  text: text,
                  mode: c.mode,
                  colorArgb: c.colorArgb,
                  fontSize: c.fontSize,
                  isSelf: c.isSelf,
                ),
        );
      }
    }

    final burstCounts = <String, int>{};
    final burstItems = <DanmakuBurstItem>[];
    final display = _filterConfig.burstClusterEnabled
        ? _clusterBursts(combined, burstCounts, burstItems)
        : combined;
    _burstItems = burstItems;
    display.sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final deduped = DanmakuDeduplicator.deduplicate(
      display,
      strength: _filterConfig.effectiveDedupStrength,
    );
    _mergedComments = List.unmodifiable(deduped.comments);
    _mergeCountsById = {...deduped.mergeCountsById, ...burstCounts};
    _formattedBurstIds = burstCounts.keys.toSet();
    _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  List<DanmakuComment> _clusterBursts(
    List<DanmakuComment> comments,
    Map<String, int> counts,
    List<DanmakuBurstItem> burstItems,
  ) {
    final out = <DanmakuComment>[];
    final byMode = <DanmakuMode, List<DanmakuBurstSourceEntry>>{};
    for (var i = 0; i < comments.length; i++) {
      final comment = comments[i];
      if (comment.isSelf) {
        out.add(comment);
      } else {
        (byMode[comment.mode] ??= []).add(DanmakuBurstSourceEntry(
          id: '$i',
          text: comment.text,
          timestampMs: comment.timestamp.inMilliseconds,
        ));
      }
    }
    for (final items in byMode.values) {
      for (final burst in DanmakuBurstClusterer.cluster(items: items)) {
        final representative = comments[int.parse(burst.sourceItemIds.first)];
        if (burst.repeatCount == 1) {
          out.add(representative);
          continue;
        }
        burstItems.add(burst);
        counts[representative.id] = burst.repeatCount;
        out.add(DanmakuComment(
          id: representative.id,
          sourceId: representative.sourceId,
          timestamp: representative.timestamp,
          text: burst.displayText,
          mode: representative.mode,
          colorArgb: representative.colorArgb,
          fontSize: representative.fontSize,
        ));
      }
    }
    return out;
  }

  void _bumpTimelineRevision() {
    _timelineRevision++;
    if (!_disposed) _timelineChanges.value = _timelineRevision;
  }

  void _recomputeHeatmap() {
    _densityBuckets = DanmakuParser.computeHeatmapBuckets(
      _mergedComments,
      duration: _mediaDuration,
      segments: _heatmapSegments,
    );
    _burstPeaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: _densityBuckets,
      bursts: _burstItems,
    );
  }

  bool _isModeAllowed(DanmakuMode mode) {
    return switch (mode) {
      DanmakuMode.topFixed => _filterConfig.showTop,
      DanmakuMode.bottomFixed => _filterConfig.showBottom,
      DanmakuMode.advanced => _filterConfig.showAdvanced,
      DanmakuMode.scrollRtl || DanmakuMode.reverseScrollLtr =>
        _filterConfig.showScroll,
    };
  }

  static int _lowerBound(List<DanmakuComment> list, Duration target) {
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].timestamp < target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  static int _upperBound(List<DanmakuComment> list, Duration target) {
    var lo = 0;
    var hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (list[mid].timestamp <= target) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  void _emitSources() {
    if (!_sourcesController.isClosed) {
      _sourcesController.add(currentSources);
    }
  }

  @override
  Future<void> clear() async {
    _episodeRevision++;
    if (_playbackAllowsRemote != null) _playbackAllowsRemote = false;
    final stopping = _sidecarClient?.stop();
    _sources.clear();
    _mergedComments = const <DanmakuComment>[];
    _mergeCountsById = const <String, int>{};
    _formattedBurstIds = const {};
    _alignmentResults = const {};
    _densityBuckets = const <DanmakuDensityBucket>[];
    _burstItems = const [];
    _burstPeaks = const [];
    _lastMatchedEpisodeId = null;
    _lastMatchedLabel = '';
    _lastMatchedServerUrl = '';
    _lastMatchedServerLabel = '';
    _lastMatchedBangumiId = null;
    _lastMatchedBangumiTitle = null;
    _bumpTimelineRevision();
    _emitSources();
    await stopping;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _cachedRemote = null;
    _blockRuleStore?.configListenable.removeListener(_handleBlockRulesChanged);
    _timelineChanges.dispose();
    await _sidecarClient?.dispose();
    await _sourcesController.close();
  }
}
