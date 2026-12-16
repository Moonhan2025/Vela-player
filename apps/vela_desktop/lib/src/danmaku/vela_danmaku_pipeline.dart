import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_settings_store.dart';
import '../config/vela_data_dir.dart';
import '../storage/file_offline_danmaku_archive.dart';
import 'danmaku_block_rule_store.dart';
import 'danmaku_parser.dart';
import 'danmaku_style.dart';
import 'danmu_api_sidecar_client.dart';

/// Four-dimensional version fence guarding every async danmaku writeback.
@immutable
final class DanmakuVersionFence {
  const DanmakuVersionFence({
    required this.sessionGeneration,
    required this.bindingRevision,
    required this.sourceRevision,
    required this.archiveEpoch,
  });

  final int sessionGeneration;
  final int bindingRevision;
  final int sourceRevision;
  final int archiveEpoch;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DanmakuVersionFence &&
          sessionGeneration == other.sessionGeneration &&
          bindingRevision == other.bindingRevision &&
          sourceRevision == other.sourceRevision &&
          archiveEpoch == other.archiveEpoch;

  @override
  int get hashCode => Object.hash(
    sessionGeneration,
    bindingRevision,
    sourceRevision,
    archiveEpoch,
  );
}

/// 5-state SWR decision produced after inspecting offline archives.
enum OfflineArchiveRestoreStatus {
  freshComplete,
  staleComplete,
  partial,
  missOrCorrupted,
  allSourcesDisabled,
}

/// Summary of Phase 1 offline archive restoration for an episode.
@immutable
final class OfflineArchiveRestoreDecision {
  const OfflineArchiveRestoreDecision({
    required this.status,
    required this.bindingKey,
    required this.restoredSourceIds,
    required this.freshSourceIds,
    required this.staleSourceIds,
    required this.missingEnabledSourceIds,
    required this.corruptedSourceIds,
    required this.disabledSourceIds,
    required this.needsFirstScreenRemote,
    required this.shouldOpportunisticallyRefresh,
  });

  final OfflineArchiveRestoreStatus status;
  final DanmakuBindingKey bindingKey;
  final Set<String> restoredSourceIds;
  final Set<String> freshSourceIds;
  final Set<String> staleSourceIds;
  final Set<String> missingEnabledSourceIds;
  final Set<String> corruptedSourceIds;
  final Set<String> disabledSourceIds;
  final bool needsFirstScreenRemote;
  final bool shouldOpportunisticallyRefresh;
}

/// Optional fetcher hook for multi-source partial/SWR remote refresh.
typedef ExternalDanmakuSourceFetcher = Future<DanmuMatchFetchResult?> Function(
  String sourceId, {
  required String episodeKey,
  required String mediaCanonicalId,
  Duration? timeoutOverride,
});

class _DanmakuSourceBucket {
  _DanmakuSourceBucket({
    required this.info,
    required this.rawComments,
    this.platformId,
    this.canonicalTargetKey,
  });

  DanmakuSourceInfo info;
  final List<DanmakuComment> rawComments;
  int? manualOffsetMs;
  bool? manualEnabled;
  String? platformId;
  String? canonicalTargetKey;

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
  static const supplementalSourceId = 'danmu_api_supplement';

  VelaDanmakuPipeline({
    this._sidecarClient,
    this.runtimeSettings,
    String? userDanmakuDir,
    this._blockRuleStore,
    this._offlineArchive,
    DateTime Function()? clock,
    this._offlineArchiveTtl = kDefaultOfflineArchiveTtl,
    int offlineArchiveMaxBytes = kDefaultOfflineArchiveMaxBytes,
    this._expectedExternalSourceIdsProvider,
    this._externalSourceFetcher,
  }) : _userDanmakuDir = userDanmakuDir ?? defaultUserDanmakuDir(),
       _clock = clock ?? DateTime.now,
       _offlineArchiveMaxBytes =
           offlineArchiveMaxBytes > 0
               ? offlineArchiveMaxBytes
               : kDefaultOfflineArchiveMaxBytes {
    _blockRuleStore?.configListenable.addListener(_handleBlockRulesChanged);
  }

  final DanmuApiSidecarClient? _sidecarClient;

  /// The same store instance used by the playback owner and control center.
  final AppSettingsStore? runtimeSettings;
  final DanmakuBlockRuleStore? _blockRuleStore;
  final String _userDanmakuDir;
  final OfflineDanmakuArchive? _offlineArchive;
  final DateTime Function() _clock;
  final Duration _offlineArchiveTtl;
  int _offlineArchiveMaxBytes;
  final List<String> Function()? _expectedExternalSourceIdsProvider;
  final ExternalDanmakuSourceFetcher? _externalSourceFetcher;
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
  int _sessionGeneration = 0;
  int _bindingRevision = 0;
  int _sourceRevision = 0;
  int _archiveEpoch = 0;
  String? _activeEpisodeKey;
  String? _activeMediaCanonicalId;
  final Set<String> _activeArchiveHashes = <String>{};
  final Map<String, OfflineDanmakuIndexEntry> _restoredArchiveEntries =
      <String, OfflineDanmakuIndexEntry>{};
  final Map<String, bool> _sourceEnabledStates = <String, bool>{};
  final Map<String, Future<void>> _inFlightSourceFetches =
      <String, Future<void>>{};
  OfflineArchiveRestoreDecision? _lastRestoreDecision;
  Duration? _firstTimelinePublishedDuration;
  int _firstScreenRemoteRequestCount = 0;
  int _opportunisticRefreshCount = 0;
  int _debugTimelineRebuildCount = 0;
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

  OfflineDanmakuArchive? get offlineArchive => _offlineArchive;

  bool get hasOfflineArchive => _offlineArchive != null;

  DanmakuVersionFence get currentFence => DanmakuVersionFence(
    sessionGeneration: _sessionGeneration,
    bindingRevision: _bindingRevision,
    sourceRevision: _sourceRevision,
    archiveEpoch: _archiveEpoch,
  );

  bool matchesFence(DanmakuVersionFence fence) =>
      !_disposed &&
      fence.sessionGeneration == _sessionGeneration &&
      fence.bindingRevision == _bindingRevision &&
      fence.sourceRevision == _sourceRevision &&
      fence.archiveEpoch == _archiveEpoch;

  int advanceSessionGeneration() {
    _activeEpisodeKey = null;
    _activeMediaCanonicalId = null;
    _activeArchiveHashes.clear();
    _restoredArchiveEntries.clear();
    _lastRestoreDecision = null;
    _firstTimelinePublishedDuration = null;
    _episodeRevision++;
    final generation = ++_sessionGeneration;
    // A new video can present before its identity lookup finishes. Invalidate
    // both the render list and the painter's layout in this same call, while
    // keeping the warm sidecar and keyed offline cache available.
    _mediaDuration = Duration.zero;
    if (_sources.isNotEmpty || _mergedComments.isNotEmpty ||
        _densityBuckets.isNotEmpty || _lastMatchedEpisodeId != null) {
      _clearTimeline();
    }
    return generation;
  }

  int advanceBindingRevision() => ++_bindingRevision;

  int advanceSourceRevision() => ++_sourceRevision;

  int advanceArchiveEpoch() => ++_archiveEpoch;

  OfflineArchiveRestoreDecision? get lastRestoreDecision =>
      _lastRestoreDecision;

  Duration? get firstTimelinePublishedDuration =>
      _firstTimelinePublishedDuration;

  int get firstScreenRemoteRequestCount => _firstScreenRemoteRequestCount;

  int get opportunisticRefreshCount => _opportunisticRefreshCount;

  int get offlineArchiveMaxBytes => _offlineArchiveMaxBytes;

  @visibleForTesting
  int get debugTimelineRebuildCount => _debugTimelineRebuildCount;

  bool isSourceEnabled(String sourceId) => _sourceEnabledStates[sourceId] ?? true;

  /// Applies persisted `danmakuSourceStates` toggles into memory without
  /// touching offline archive bodies.
  void applySourceStates(
    List<DanmakuSourceStateEntry> entries, {
    bool replace = false,
  }) {
    var changed = false;
    if (replace) {
      final retained = entries.map((e) => e.sourceKey.trim()).toSet();
      for (final key in _sourceEnabledStates.keys.toList()) {
        if (key == supplementalSourceId || retained.contains(key)) continue;
        _sourceEnabledStates.remove(key);
        _sources[key]?.setInfo(enabled: true);
        changed = true;
      }
    }
    for (final entry in entries) {
      final key = entry.sourceKey.trim();
      if (key.isEmpty || key == supplementalSourceId) continue;
      if (_sourceEnabledStates[key] != entry.enabled) {
        _sourceEnabledStates[key] = entry.enabled;
        changed = true;
      }
      final bucket = _sources[key];
      if (bucket != null && bucket.info.enabled != entry.enabled) {
        bucket.setInfo(enabled: entry.enabled);
        changed = true;
      }
    }
    if (changed) {
      _sourceRevision++;
      if (_sources.isNotEmpty) {
        _rebuildMergedTimeline();
        _emitSources();
      }
    }
  }

  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() async {
    final archive = _offlineArchive;
    if (archive is OfflineDanmakuArchiveManagement) {
      return archive.stats(maxBytes: _offlineArchiveMaxBytes);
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
    _archiveEpoch++;
    final protected = protectActive
        ? Set<String>.of(_activeArchiveHashes)
        : const <String>{};
    if (!protectActive) {
      _activeArchiveHashes.clear();
      _restoredArchiveEntries.clear();
    }
    final archive = _offlineArchive;
    if (archive is OfflineDanmakuArchiveManagement) {
      await archive.clearAll(protectedSha256: protected);
    }
  }

  Future<void> setOfflineArchiveMaxBytes(int maxBytes) async {
    if (maxBytes <= 0) return;
    final clamped = maxBytes > kMaxOfflineArchiveMaxBytes
        ? kMaxOfflineArchiveMaxBytes
        : maxBytes;
    _offlineArchiveMaxBytes = clamped;
    await _maybeEvictToLimit();
  }

  void updateMediaDuration(Duration duration) {
    if (duration <= Duration.zero || duration == _mediaDuration) return;
    _mediaDuration = duration;
    _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  String? _pendingMediaCanonicalId;
  Iterable<String>? _pendingExpectedSourceIds;

  /// Primes the logical media identity and expected external source IDs for the
  /// upcoming [loadLocalOnly] / [loadForEpisode] call without changing their
  /// backward-compatible method signatures.
  void prepareEpisodeContext({
    String? mediaCanonicalId,
    Iterable<String>? expectedSourceIds,
  }) {
    _pendingMediaCanonicalId = mediaCanonicalId;
    _pendingExpectedSourceIds = expectedSourceIds;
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
  }) =>
      loadEpisodeWithArchive(
        episodeKey: episodeKey,
        localSidecarPath: localSidecarPath,
        mediaTitle: mediaTitle,
        episodeNumber: episodeNumber,
        heatmapSegments: heatmapSegments,
        fileNameForMatch: fileNameForMatch,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaDuration: mediaDuration,
        querySidecarApi: querySidecarApi,
        extraTitles: extraTitles,
      );

  /// Archive-aware variant of [loadForEpisode] that accepts explicit
  /// [mediaCanonicalId] and [expectedSourceIds].
  Future<DanmakuLoadResult> loadEpisodeWithArchive({
    required String episodeKey,
    String? mediaCanonicalId,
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
    Iterable<String>? expectedSourceIds,
  }) async {
    final stopwatch = Stopwatch()..start();
    final revision = ++_episodeRevision;
    final sessionGen = ++_sessionGeneration;
    final primedCanonicalId = _pendingMediaCanonicalId;
    final primedExpected = _pendingExpectedSourceIds;
    _pendingMediaCanonicalId = null;
    _pendingExpectedSourceIds = null;
    final effectiveCanonicalId = _normalizeCanonicalId(
      mediaCanonicalId ?? primedCanonicalId,
      episodeKey,
    );
    final fence = DanmakuVersionFence(
      sessionGeneration: sessionGen,
      bindingRevision: _bindingRevision,
      sourceRevision: _sourceRevision,
      archiveEpoch: _archiveEpoch,
    );
    final restore = await _loadEpisodeFiles(
      revision,
      fence,
      episodeKey,
      effectiveCanonicalId,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
      expectedSourceIds: expectedSourceIds ?? primedExpected,
    );
    if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);

    _rebuildMergedTimeline();
    _emitSources();
    _firstTimelinePublishedDuration = stopwatch.elapsed;
    _scheduleTouchRestored(restore.touchTargets);

    final decision = restore.decision;
    if (querySidecarApi && decision.needsFirstScreenRemote && canQuerySidecar) {
      await refreshArchiveSources(
        sourceIds: decision.missingEnabledSourceIds,
        isOpportunistic: false,
        fence: fence,
        episodeKey: episodeKey,
        mediaCanonicalId: effectiveCanonicalId,
        fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: mediaTitle,
        episodeNumber: episodeNumber,
        extraTitles: extraTitles,
        allowSidecarWakeup: true,
      );
      if (_isCurrentLoad(revision, fence) &&
          decision.staleSourceIds.isNotEmpty &&
          canQuerySidecar &&
          _sidecarClient?.isRunningOrExternal == true) {
        unawaited(
          refreshArchiveSources(
            sourceIds: decision.staleSourceIds,
            isOpportunistic: true,
            fence: fence,
            episodeKey: episodeKey,
            mediaCanonicalId: effectiveCanonicalId,
            fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
            fileHash16Mb: fileHash16Mb,
            fileSizeBytes: fileSizeBytes,
            mediaTitle: mediaTitle,
            episodeNumber: episodeNumber,
            extraTitles: extraTitles,
            allowSidecarWakeup: false,
          ),
        );
      }
    } else if (querySidecarApi &&
        decision.shouldOpportunisticallyRefresh &&
        canQuerySidecar) {
      unawaited(
        refreshArchiveSources(
          sourceIds: decision.staleSourceIds,
          isOpportunistic: true,
          fence: fence,
          episodeKey: episodeKey,
          mediaCanonicalId: effectiveCanonicalId,
          fileName: fileNameForMatch ?? mediaTitle ?? episodeKey,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          mediaTitle: mediaTitle,
          episodeNumber: episodeNumber,
          extraTitles: extraTitles,
          allowSidecarWakeup: false,
        ),
      );
    }

    if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  /// Phase 1 of progressive loading: restores local user comments, adjacent
  /// `.xml` / `.json` sidecar, and healthy offline archives in one batch with
  /// zero network I/O and a single timeline rebuild.
  Future<DanmakuLoadResult> loadLocalOnly({
    required String episodeKey,
    String? localSidecarPath,
    int heatmapSegments = 120,
    Duration? mediaDuration,
  }) =>
      loadLocalWithArchive(
        episodeKey: episodeKey,
        localSidecarPath: localSidecarPath,
        heatmapSegments: heatmapSegments,
        mediaDuration: mediaDuration,
      );

  /// Archive-aware Phase 1 loader accepting explicit [mediaCanonicalId] and
  /// [expectedSourceIds].
  Future<DanmakuLoadResult> loadLocalWithArchive({
    required String episodeKey,
    String? mediaCanonicalId,
    String? localSidecarPath,
    int heatmapSegments = 120,
    Duration? mediaDuration,
    Iterable<String>? expectedSourceIds,
  }) async {
    final stopwatch = Stopwatch()..start();
    final revision = ++_episodeRevision;
    final sessionGen = ++_sessionGeneration;
    final primedCanonicalId = _pendingMediaCanonicalId;
    final primedExpected = _pendingExpectedSourceIds;
    _pendingMediaCanonicalId = null;
    _pendingExpectedSourceIds = null;
    final effectiveCanonicalId = _normalizeCanonicalId(
      mediaCanonicalId ?? primedCanonicalId,
      episodeKey,
    );
    final fence = DanmakuVersionFence(
      sessionGeneration: sessionGen,
      bindingRevision: _bindingRevision,
      sourceRevision: _sourceRevision,
      archiveEpoch: _archiveEpoch,
    );
    final restore = await _loadEpisodeFiles(
      revision,
      fence,
      episodeKey,
      effectiveCanonicalId,
      localSidecarPath,
      heatmapSegments,
      mediaDuration,
      expectedSourceIds: expectedSourceIds ?? primedExpected,
    );
    if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);
    _rebuildMergedTimeline();
    _emitSources();
    _firstTimelinePublishedDuration = stopwatch.elapsed;
    _scheduleTouchRestored(restore.touchTargets);

    return DanmakuLoadResult(
      episodeKey: episodeKey,
      sources: currentSources,
      totalMergedCount: _mergedComments.length,
      densityBuckets: _densityBuckets,
    );
  }

  bool _isCurrentEpisode(int revision) =>
      !_disposed && revision == _episodeRevision;

  bool _isCurrentLoad(int revision, DanmakuVersionFence fence) =>
      _isCurrentEpisode(revision) && matchesFence(fence);

  static String _normalizeCanonicalId(
    String? mediaCanonicalId,
    String episodeKey,
  ) {
    final trimmed = mediaCanonicalId?.trim() ?? '';
    if (trimmed.isNotEmpty) return trimmed;
    final ep = episodeKey.trim();
    return ep.isNotEmpty ? ep : 'default-media';
  }

  DanmakuLoadResult _discardedLoad(String episodeKey) => DanmakuLoadResult(
    episodeKey: episodeKey,
    sources: const [],
    totalMergedCount: 0,
    densityBuckets: const [],
  );

  Future<
    ({
      OfflineArchiveRestoreDecision decision,
      List<({DanmakuBindingKey episode, String sourceId})> touchTargets,
    })
  > _loadEpisodeFiles(
    int revision,
    DanmakuVersionFence fence,
    String episodeKey,
    String mediaCanonicalId,
    String? localSidecarPath,
    int heatmapSegments,
    Duration? mediaDuration, {
    Iterable<String>? expectedSourceIds,
  }) async {
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    OfflineArchiveRestoreDecision emptyDecision() => OfflineArchiveRestoreDecision(
      status: OfflineArchiveRestoreStatus.missOrCorrupted,
      bindingKey: bindingKey,
      restoredSourceIds: const <String>{},
      freshSourceIds: const <String>{},
      staleSourceIds: const <String>{},
      missingEnabledSourceIds: const <String>{},
      corruptedSourceIds: const <String>{},
      disabledSourceIds: const <String>{},
      needsFirstScreenRemote: false,
      shouldOpportunisticallyRefresh: false,
    );

    if (_disposed) {
      return (decision: emptyDecision(), touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[]);
    }
    _sources.clear();
    _activeEpisodeKey = episodeKey;
    _activeMediaCanonicalId = mediaCanonicalId;
    _activeArchiveHashes.clear();
    _restoredArchiveEntries.clear();
    _lastRestoreDecision = null;
    _firstTimelinePublishedDuration = null;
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
    if (!_isCurrentLoad(revision, fence)) {
      return (decision: emptyDecision(), touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[]);
    }

    // 2. Load adjacent `.xml` / `.json` sidecar if present.
    if (localSidecarPath != null && localSidecarPath.isNotEmpty) {
      await _loadLocalFileSource(
        localSidecarPath,
        revision: revision,
        sourceId: 'local_sidecar',
        providerName: '本地弹幕文件',
      );
      if (!_isCurrentLoad(revision, fence)) {
        return (decision: emptyDecision(), touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[]);
      }
    }

    // 3. Batch-restore offline archive entries before any network decision.
    final archive = _offlineArchive;
    final restoredIds = <String>{};
    final freshIds = <String>{};
    final staleIds = <String>{};
    final corruptedIds = <String>{};
    final disabledIds = <String>{};
    final touchTargets = <({DanmakuBindingKey episode, String sourceId})>[];

    if (archive != null && bindingKey.isValid && mediaCanonicalId.isNotEmpty) {
      final entries = await _safeListArchive(archive, bindingKey);
      if (!_isCurrentLoad(revision, fence)) {
        return (decision: emptyDecision(), touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[]);
      }
      final now = _clock();
      // Validate a supplement against the restored primary, regardless of
      // the order returned by the index (including LRU order).
      for (final entry in [
        ...entries.where((e) => e.sourceId != supplementalSourceId),
        ...entries.where((e) => e.sourceId == supplementalSourceId),
      ]) {
        if (entry.sourceId == supplementalSourceId &&
            (_primaryFingerprint == null ||
                entry.bindingFingerprint != _primaryFingerprint)) {
          continue;
        }
        if (!isSourceEnabled(entry.sourceId)) {
          disabledIds.add(entry.sourceId);
          continue;
        }
        final decoded = await _readAndDecodeArchiveEntry(archive, entry);
        if (!_isCurrentLoad(revision, fence)) {
          return (decision: emptyDecision(), touchTargets: const <({DanmakuBindingKey episode, String sourceId})>[]);
        }
        if (decoded == null || decoded.comments.isEmpty) {
          corruptedIds.add(entry.sourceId);
          continue;
        }
        _applyRestoredArchiveBucket(entry, decoded);
        restoredIds.add(entry.sourceId);
        _activeArchiveHashes.add(entry.sha256);
        _restoredArchiveEntries[entry.sourceId] = entry;
        touchTargets.add((episode: bindingKey, sourceId: entry.sourceId));
        if (entry.isStaleAt(now, ttl: _offlineArchiveTtl)) {
          staleIds.add(entry.sourceId);
        } else {
          freshIds.add(entry.sourceId);
        }
      }
    } else {
      final cached = _cachedRemote;
      if (_isCurrentLoad(revision, fence) &&
          runtimeSettings?.lowMemoryMode == true &&
          cached != null &&
          cached.episodeKey == episodeKey &&
          isSourceEnabled('danmu_api')) {
        _cacheAndSetRemote(episodeKey, cached.result);
      }
    }

    final expectedAll = _resolveExpectedExternalSourceIds(expectedSourceIds);
    final expectedEnabled = <String>{};
    for (final id in expectedAll) {
      if (isSourceEnabled(id)) {
        expectedEnabled.add(id);
      } else {
        disabledIds.add(id);
      }
    }
    final missingEnabled = expectedEnabled.difference(restoredIds);
    final canRemote = canQuerySidecar;
    final managedRunning = _sidecarClient?.isManagedRunning == true;

    final OfflineArchiveRestoreStatus status;
    final bool needsFirstScreenRemote;
    final bool shouldOpportunisticallyRefresh;
    if (expectedEnabled.isEmpty && restoredIds.isEmpty) {
      status = disabledIds.isNotEmpty
          ? OfflineArchiveRestoreStatus.allSourcesDisabled
          : OfflineArchiveRestoreStatus.missOrCorrupted;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = false;
    } else if (missingEnabled.isEmpty &&
        staleIds.isEmpty &&
        restoredIds.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.freshComplete;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = false;
    } else if (missingEnabled.isEmpty && staleIds.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.staleComplete;
      needsFirstScreenRemote = false;
      shouldOpportunisticallyRefresh = canRemote && managedRunning;
    } else if (restoredIds.isNotEmpty && missingEnabled.isNotEmpty) {
      status = OfflineArchiveRestoreStatus.partial;
      needsFirstScreenRemote = canRemote;
      shouldOpportunisticallyRefresh =
          canRemote && staleIds.isNotEmpty && managedRunning;
    } else {
      status = OfflineArchiveRestoreStatus.missOrCorrupted;
      needsFirstScreenRemote = canRemote && missingEnabled.isNotEmpty;
      shouldOpportunisticallyRefresh = false;
    }

    final decision = OfflineArchiveRestoreDecision(
      status: status,
      bindingKey: bindingKey,
      restoredSourceIds: Set<String>.unmodifiable(restoredIds),
      freshSourceIds: Set<String>.unmodifiable(freshIds),
      staleSourceIds: Set<String>.unmodifiable(staleIds),
      missingEnabledSourceIds: Set<String>.unmodifiable(missingEnabled),
      corruptedSourceIds: Set<String>.unmodifiable(corruptedIds),
      disabledSourceIds: Set<String>.unmodifiable(disabledIds),
      needsFirstScreenRemote: needsFirstScreenRemote,
      shouldOpportunisticallyRefresh: shouldOpportunisticallyRefresh,
    );
    _lastRestoreDecision = decision;
    return (decision: decision, touchTargets: touchTargets);
  }

  Set<String> _resolveExpectedExternalSourceIds(
    Iterable<String>? expectedSourceIds,
  ) {
    if (expectedSourceIds != null) {
      return <String>{
        for (final id in expectedSourceIds)
          if (id.trim().isNotEmpty) id.trim(),
      };
    }
    final provider = _expectedExternalSourceIdsProvider;
    if (provider != null) {
      return <String>{
        for (final id in provider())
          if (id.trim().isNotEmpty) id.trim(),
      };
    }
    if (canQuerySidecar ||
        hasSidecarClient ||
        _sourceEnabledStates.containsKey('danmu_api')) {
      return const <String>{'danmu_api'};
    }
    return const <String>{};
  }

  void _applyRestoredArchiveBucket(
    OfflineDanmakuIndexEntry entry,
    _DecodedArchiveBucket decoded,
  ) {
    final sourceId = entry.sourceId;
    if (sourceId == 'danmu_api') {
      _lastMatchedEpisodeId = decoded.episodeId;
      _lastMatchedLabel = decoded.label;
      _lastMatchedServerUrl = decoded.serverUrl;
      _lastMatchedServerLabel = decoded.serverLabel;
      _lastMatchedBangumiId = decoded.bangumiId;
      _lastMatchedBangumiTitle = decoded.bangumiTitle;
    }
    final previous = _sources[sourceId];
    _sources[sourceId] = _DanmakuSourceBucket(
      info: DanmakuSourceInfo(
        sourceId: sourceId,
        providerName: decoded.providerName.isNotEmpty
            ? decoded.providerName
            : (decoded.platformId?.isNotEmpty == true
                ? decoded.platformId!
                : 'danmu_api'),
        label: decoded.label.isNotEmpty ? decoded.label : sourceId,
        commentCount: decoded.comments.length,
        enabled: isSourceEnabled(sourceId),
      ),
      rawComments: List<DanmakuComment>.of(decoded.comments),
      platformId: decoded.platformId ??
          (entry.providerKey.isNotEmpty ? entry.providerKey : null),
      canonicalTargetKey: decoded.canonicalTargetKey ??
          (entry.bindingFingerprint.isNotEmpty ? entry.bindingFingerprint : null),
    )..manualOffsetMs = previous?.manualOffsetMs;
  }

  void _scheduleTouchRestored(
    List<({DanmakuBindingKey episode, String sourceId})> targets,
  ) {
    if (targets.isEmpty) return;
    final archive = _offlineArchive;
    if (archive is! OfflineDanmakuArchiveManagement) return;
    final now = _clock();
    unawaited(
      archive.touch(targets, now).then<void>((_) {}, onError: (Object _) {}),
    );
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

  String? get _primaryFingerprint =>
      _fingerprint(_lastMatchedServerUrl, _lastMatchedEpisodeId);

  static String? _fingerprint(String serverUrl, int? id) {
    if (id == null || id <= 0 || serverUrl.trim().isEmpty) {
      return null;
    }
    return sha256.convert(utf8.encode('$serverUrl#$id')).toString();
  }

  DanmuMatchFetchResult? get activeRemotePool {
    final primary = _sources['danmu_api'];
    if (primary == null || !primary.info.enabled || _primaryFingerprint == null) {
      return null;
    }
    return DanmuMatchFetchResult(
      label: _lastMatchedLabel,
      episodeId: _lastMatchedEpisodeId!,
      comments: List.unmodifiable(primary.rawComments),
      serverUrl: _lastMatchedServerUrl,
      serverLabel: _lastMatchedServerLabel,
      bangumiId: _lastMatchedBangumiId,
      bangumiTitle: _lastMatchedBangumiTitle,
    );
  }

  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
  }) async {
    if (!canQuerySidecar || _disposed) return null;
    return _sidecarClient?.fetchSupplementFor(
      primary,
      fileName: fileName,
      fallbackTitle: fallbackTitle,
      episodeNumber: episodeNumber,
      seasonNumber: seasonNumber,
      extraTitles: extraTitles,
      sourceId: 'danmu_api',
    );
  }

  /// Attach a second verified episode match without changing the binding.
  /// True includes candidates that require explicit user opt-in.
  Future<bool> applySupplementalComments({
    required String episodeKey,
    required DanmuMatchFetchResult result,
    required DanmakuVersionFence expectedFence,
  }) async {
    final fingerprint = _primaryFingerprint;
    final previous = _sources[supplementalSourceId];
    if (!matchesFence(expectedFence) ||
        _activeEpisodeKey != episodeKey ||
        fingerprint == null ||
        _sources['danmu_api']?.info.enabled != true ||
        result.episodeId <= 0 ||
        result.serverUrl.trim().isEmpty ||
        (result.serverUrl == _lastMatchedServerUrl &&
            result.episodeId == _lastMatchedEpisodeId) ||
        result.comments.isEmpty ||
        (previous != null &&
            (previous.info.enabled ||
                previous.manualEnabled != null ||
                previous.manualOffsetMs != null ||
                previous.rawComments.length >= result.comments.length))) {
      return false;
    }
    // Different endpoints may emit identical local IDs.
    final comments = [
      for (final c in result.comments)
        DanmakuComment(
          id: '$supplementalSourceId:${c.id}',
          sourceId: supplementalSourceId,
          timestamp: c.timestamp,
          text: c.text,
          mode: c.mode,
          colorArgb: c.colorArgb,
          fontSize: c.fontSize,
          isSelf: c.isSelf,
        ),
    ];
    await applyRemoteArchiveComments(
      episodeKey: episodeKey,
      expectedFence: expectedFence,
      sourceId: supplementalSourceId,
      canonicalTargetKey: fingerprint,
      comments: comments,
      label: result.label,
      serverUrl: result.serverUrl,
      serverLabel: result.serverLabel,
      episodeId: result.episodeId,
      bangumiId: result.bangumiId,
      bangumiTitle: result.bangumiTitle,
    );
    return matchesFence(expectedFence) && fingerprint == _primaryFingerprint;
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
  }) =>
      applyRemoteArchiveComments(
        episodeKey: episodeKey,
        comments: comments,
        label: label,
        serverUrl: serverUrl,
        serverLabel: serverLabel,
        episodeId: episodeId,
        bangumiId: bangumiId,
        bangumiTitle: bangumiTitle,
        sourceId: sourceId,
      );

  /// Fenced and archive-persisting variant of [applyRemoteComments].
  Future<DanmakuLoadResult> applyRemoteArchiveComments({
    required String episodeKey,
    required List<DanmakuComment> comments,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String sourceId = 'danmu_api',
    String? mediaCanonicalId,
    DanmakuVersionFence? expectedFence,
    String? platformId,
    String? canonicalTargetKey,
    bool persistToArchive = true,
    bool manualBinding = false,
  }) async {
    if (_disposed) return _discardedLoad(episodeKey);
    if (expectedFence != null && !matchesFence(expectedFence)) {
      return _discardedLoad(episodeKey);
    }
    if (comments.isNotEmpty) {
      final effectiveCanonicalId = _normalizeCanonicalId(
        mediaCanonicalId ?? _activeMediaCanonicalId,
        episodeKey,
      );
      if (!isSourceEnabled(sourceId)) {
        return _discardedLoad(episodeKey);
      }
      final primaryChanged = sourceId == 'danmu_api' &&
          _sources.containsKey('danmu_api') &&
          (episodeId != _lastMatchedEpisodeId ||
              serverUrl != _lastMatchedServerUrl);
      if (primaryChanged || (manualBinding && expectedFence == null)) {
        // Reject supplementary work started for the previous primary.
        _bindingRevision++;
      }
      final fence = currentFence;
      final resetSupplement = sourceId == 'danmu_api' &&
          (manualBinding ||
              (primaryChanged && _sources.containsKey(supplementalSourceId)));
      if (resetSupplement) {
        _sources.remove(supplementalSourceId);
        _restoredArchiveEntries.remove(supplementalSourceId);
      }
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
          platformId: platformId,
          canonicalTargetKey: canonicalTargetKey,
        );
      }
      _rebuildMergedTimeline();
      _emitSources();
      if (persistToArchive) {
        if (resetSupplement && matchesFence(fence)) {
          try {
            await _offlineArchive?.remove(
              DanmakuBindingKey(
                mediaCanonicalId: effectiveCanonicalId,
                episodeKey: episodeKey,
              ),
              supplementalSourceId,
            );
          } catch (_) {
            // A different primary fingerprint also blocks stale restoration.
          }
        }
        await _archiveCommentsIfCurrent(
          fence: fence,
          mediaCanonicalId: effectiveCanonicalId,
          episodeKey: episodeKey,
          sourceId: sourceId,
          rawComments: comments,
          providerName: 'danmu_api',
          label: label,
          serverUrl: serverUrl,
          serverLabel: serverLabel,
          episodeId: episodeId,
          bangumiId: bangumiId,
          bangumiTitle: bangumiTitle,
          platformId: platformId,
          canonicalTargetKey: canonicalTargetKey,
        );
      }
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
    String? platformId,
    String? canonicalTargetKey,
  }) {
    if (sourceId == 'danmu_api') {
      _lastMatchedEpisodeId = episodeId;
      _lastMatchedLabel = label;
      _lastMatchedServerUrl = serverUrl;
      _lastMatchedServerLabel = serverLabel;
      _lastMatchedBangumiId = bangumiId;
      _lastMatchedBangumiTitle = bangumiTitle;
    }
    final previous = _sources[sourceId];
    _sources[sourceId] = _DanmakuSourceBucket(
      info: DanmakuSourceInfo(
        sourceId: sourceId,
        providerName: 'danmu_api',
        label: label,
        commentCount: comments.length,
        enabled: previous?.info.enabled ?? isSourceEnabled(sourceId),
      ),
      rawComments: List<DanmakuComment>.of(comments),
      platformId: platformId ?? previous?.platformId,
      canonicalTargetKey: canonicalTargetKey ?? previous?.canonicalTargetKey,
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
  ///
  /// Under Ruling 1A, becoming active never unconditionally starts the sidecar;
  /// offline archives are consulted first and Node starts only when a network
  /// request is actually required.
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
    }
  }

  /// Applies preferences from the same store that owns playback settings.
  ///
  /// Under Ruling 1A, exiting low-memory mode never unconditionally warms up
  /// the sidecar.
  Future<void> refreshRuntimePreferences() async {
    if (_disposed) return;
    final lowMemory = runtimeSettings?.lowMemoryMode ?? false;
    if (_lowMemoryMode == lowMemory) return;
    _lowMemoryMode = lowMemory;
    _sidecarClient?.setLowMemoryMode(lowMemory);
    if (lowMemory) {
      await _sidecarClient?.stop();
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

  // A library series can store several seasons under the newest display
  // title. Only use structured keys, never digits from opaque file IDs.
  static int? _seasonForEpisode(String? key) {
    final match = RegExp(r'^s(\d+)e\d+$', caseSensitive: false).firstMatch(key ?? '');
    return match == null ? null : int.tryParse(match[1]!);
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
      fallbackSeasonNumber: _seasonForEpisode(_activeEpisodeKey),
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
    _bindingRevision++;
    final fence = currentFence;
    final effectiveCanonicalId = _normalizeCanonicalId(
      _activeMediaCanonicalId,
      episodeKey,
    );
    if (mediaDuration != null && mediaDuration > Duration.zero) {
      _mediaDuration = mediaDuration;
    }
    final client = _sidecarClient;
    if (client != null &&
        await _ensureManualSidecar(client) &&
        _isCurrentLoad(revision, fence)) {
      final comments = await client.fetchCommentsByEpisodeId(
        episodeId,
        sourceId: 'danmu_api',
        server: serverUrl,
      );
      if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);
      if (comments.isNotEmpty) {
        return applyRemoteArchiveComments(
          manualBinding: true,
          episodeKey: episodeKey,
          mediaCanonicalId: effectiveCanonicalId,
          expectedFence: fence,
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
    // An existing pool cannot stand in for the requested manual episode.
    return _discardedLoad(episodeKey);
  }

  /// Fetches danmaku for a validated public direct URL, inserts it into
  /// [sourceId] (preserving per-source offsets), rebuilds the timeline, and
  /// archives the raw stream with safe platform metadata only.
  Future<DanmuDirectUrlFetchResult> loadCommentsByDirectUrl(
    String rawUrl, {
    required String episodeKey,
    String? mediaCanonicalId,
    String sourceId = 'danmu_api',
    Duration? timeoutOverride,
    bool bumpBindingRevision = true,
  }) async {
    final validation = DanmakuDirectUrlPolicy.validate(rawUrl);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: validation.errorCode ?? 'invalid_direct_url',
      );
    }
    final client = _sidecarClient;
    if (client == null || !client.isConfigured) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'sidecar_unconfigured',
      );
    }

    final revision = _episodeRevision;
    if (bumpBindingRevision) {
      _bindingRevision++;
    }
    final fence = currentFence;
    final effectiveCanonicalId = _normalizeCanonicalId(
      mediaCanonicalId ?? _activeMediaCanonicalId,
      episodeKey,
    );

    if (!await _ensureManualSidecar(client)) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'sidecar_unavailable',
      );
    }
    if (!_isCurrentLoad(revision, fence)) {
      return DanmuDirectUrlFetchResult(
        platformId: validation.platformId,
        canonicalTargetKey: validation.canonicalTargetKey,
        isRebuildable: validation.isRebuildable,
        errorCode: 'superseded',
      );
    }

    final result = await client.fetchCommentsByDirectUrl(
      rawUrl,
      sourceId: sourceId,
      timeoutOverride: timeoutOverride,
    );
    if (!_isCurrentLoad(revision, fence)) {
      return DanmuDirectUrlFetchResult(
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
        isRebuildable: result.isRebuildable,
        serverUrl: result.serverUrl,
        serverLabel: result.serverLabel,
        errorCode: 'superseded',
      );
    }

    if (result.isSuccess && result.comments.isNotEmpty) {
      final safeLabel = (result.canonicalTargetKey ?? '').isNotEmpty
          ? '${result.platformId ?? 'direct'} · ${result.canonicalTargetKey}'
          : '${result.platformId ?? '直链'} 弹幕';
      await applyRemoteArchiveComments(
        episodeKey: episodeKey,
        mediaCanonicalId: effectiveCanonicalId,
        expectedFence: fence,
        comments: result.comments,
        label: safeLabel,
        serverUrl: result.serverUrl,
        serverLabel: result.serverLabel,
        sourceId: sourceId,
        platformId: result.platformId,
        canonicalTargetKey: result.canonicalTargetKey,
      );
    }
    return result;
  }

  void recordFirstScreenRemoteRequest() {
    _firstScreenRemoteRequestCount++;
  }

  void recordOpportunisticRefresh() {
    _opportunisticRefreshCount++;
  }

  /// Single-flight background/partial fetch across [sourceIds], guarded by
  /// [fence]. Never overwrites healthy archives on network/parse/empty errors.
  Future<void> refreshArchiveSources({
    required Set<String> sourceIds,
    required bool isOpportunistic,
    required DanmakuVersionFence fence,
    required String episodeKey,
    required String mediaCanonicalId,
    DanmakuEpisodeBinding? boundEpisode,
    DanmakuSeriesBinding? seriesBinding,
    String? fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? mediaTitle,
    int? episodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    if (sourceIds.isEmpty || !matchesFence(fence)) return;
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    final tasks = <Future<void>>[];
    for (final sourceId in sourceIds) {
      if (!isSourceEnabled(sourceId)) continue;
      final flightKey = '${bindingKey.storageKey}::$sourceId';
      final existing = _inFlightSourceFetches[flightKey];
      if (existing != null) {
        tasks.add(existing);
        continue;
      }
      late final Future<void> flight;
      flight = _refreshSingleArchiveSource(
        sourceId: sourceId,
        isOpportunistic: isOpportunistic,
        fence: fence,
        episodeKey: episodeKey,
        mediaCanonicalId: mediaCanonicalId,
        boundEpisode: boundEpisode,
        seriesBinding: seriesBinding,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        mediaTitle: mediaTitle,
        episodeNumber: episodeNumber,
        extraTitles: extraTitles,
        timeoutOverride: timeoutOverride,
        allowSidecarWakeup: allowSidecarWakeup,
      ).whenComplete(() {
        if (identical(_inFlightSourceFetches[flightKey], flight)) {
          _inFlightSourceFetches.remove(flightKey);
        }
      });
      _inFlightSourceFetches[flightKey] = flight;
      tasks.add(flight);
    }
    if (tasks.isNotEmpty) {
      await Future.wait(tasks);
    }
  }

  Future<void> _refreshSingleArchiveSource({
    required String sourceId,
    required bool isOpportunistic,
    required DanmakuVersionFence fence,
    required String episodeKey,
    required String mediaCanonicalId,
    DanmakuEpisodeBinding? boundEpisode,
    DanmakuSeriesBinding? seriesBinding,
    String? fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? mediaTitle,
    int? episodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    // Supplemental matches are scheduled by the session after the primary.
    if (sourceId == supplementalSourceId) return;
    if (!matchesFence(fence) || !isSourceEnabled(sourceId) || !canQuerySidecar) {
      return;
    }
    final client = _sidecarClient;
    if (client == null && _externalSourceFetcher == null) return;

    if (isOpportunistic) {
      // Opportunistic SWR only runs when the managed sidecar is already alive
      // or an enabled missing source already woke the instance.
      if (client != null &&
          !client.isManagedRunning &&
          !client.isRunningOrExternal) {
        return;
      }
      _opportunisticRefreshCount++;
    } else {
      _firstScreenRemoteRequestCount++;
      if (allowSidecarWakeup && client != null && _externalSourceFetcher == null) {
        final ok = await ensureSidecarAvailable();
        if (!ok || !matchesFence(fence) || !isSourceEnabled(sourceId)) return;
      }
    }

    DanmuMatchFetchResult? fetched;
    String? directPlatformId;
    String? directTargetKey;
    try {
      final fetcher = _externalSourceFetcher;
      if (fetcher != null &&
          (sourceId != 'danmu_api' || client == null)) {
        fetched = await fetcher(
          sourceId,
          episodeKey: episodeKey,
          mediaCanonicalId: mediaCanonicalId,
          timeoutOverride: timeoutOverride,
        );
      } else if (client != null) {
        final restoredEntry = _restoredArchiveEntries[sourceId];
        final canonicalTargetKey =
            _sources[sourceId]?.canonicalTargetKey ??
            restoredEntry?.bindingFingerprint ??
            '';
        final rebuildUrl = rebuildDirectUrlFromCanonicalTargetKey(
          canonicalTargetKey,
        );
        if (rebuildUrl != null) {
          final direct = await client.fetchCommentsByDirectUrl(
            rebuildUrl,
            sourceId: sourceId,
            timeoutOverride: timeoutOverride,
          );
          if (direct.isSuccess && direct.comments.isNotEmpty) {
            directPlatformId = direct.platformId;
            directTargetKey = direct.canonicalTargetKey;
            fetched = DanmuMatchFetchResult(
              label: (direct.canonicalTargetKey ?? '').isNotEmpty
                  ? '${direct.platformId ?? 'direct'} · ${direct.canonicalTargetKey}'
                  : '${direct.platformId ?? '直链'} 弹幕',
              episodeId: 0,
              comments: direct.comments,
              serverUrl: direct.serverUrl,
              serverLabel: direct.serverLabel,
            );
          }
        } else if (sourceId == 'danmu_api') {
          if (boundEpisode != null) {
            final comments = await client.fetchCommentsByEpisodeId(
              boundEpisode.episodeId,
              sourceId: 'danmu_api',
              server: boundEpisode.serverUrl,
              timeoutOverride: timeoutOverride,
            );
            if (comments.isNotEmpty) {
              fetched = DanmuMatchFetchResult(
                label: boundEpisode.label,
                episodeId: boundEpisode.episodeId,
                comments: comments,
                serverUrl: boundEpisode.serverUrl,
                serverLabel: boundEpisode.serverLabel,
              );
            }
          }
          if (fetched == null &&
              boundEpisode != null &&
              (boundEpisode.isManual || client.lastCommentRateLimited)) {
            return;
          }
          if (fetched == null &&
              seriesBinding != null &&
              episodeNumber != null &&
              episodeNumber > 0) {
            fetched = await client.fetchEpisodeByBangumiId(
              sourceId: 'danmu_api',
              bangumiId: seriesBinding.bangumiId,
              episodeNumber: episodeNumber,
              bangumiTitle: seriesBinding.bangumiTitle,
              serverUrl: seriesBinding.serverUrl,
              serverLabel: seriesBinding.serverLabel,
              deadlineOverride: timeoutOverride,
            );
          }
          if (fetched == null &&
              seriesBinding != null &&
              (seriesBinding.isManual || client.lastCommentRateLimited)) {
            return;
          }
          fetched ??= await client.matchAndFetch(
            sourceId: 'danmu_api',
            fileName: fileName ?? mediaTitle ?? episodeKey,
            fileHash16Mb: fileHash16Mb,
            fileSizeBytes: fileSizeBytes,
            videoDurationSeconds: _mediaDuration.inSeconds,
            fallbackTitle: mediaTitle,
            fallbackEpisodeNumber: episodeNumber,
            fallbackSeasonNumber: _seasonForEpisode(episodeKey),
            extraTitles: extraTitles,
            deadlineOverride: timeoutOverride,
          );
        }
      }
    } catch (_) {
      // Network, timeout, and parse errors never overwrite healthy archives.
      return;
    }

    if (fetched == null || fetched.comments.isEmpty) {
      // Empty response must never clobber an existing healthy archive.
      return;
    }
    final existingCount = _sources[sourceId]?.rawComments.length ?? 0;
    // A user-requested refresh must not replace an existing pool with
    // a partial response. Explicit binding changes use a separate path.
    if (allowSidecarWakeup && sourceId == 'danmu_api' &&
        fetched.comments.length < existingCount) {
      return;
    }
    if (isOpportunistic &&
        existingCount >= const DanmakuAlignmentConfig().minSourceCount &&
        fetched.comments.length < existingCount) {
      return;
    }
    if (!matchesFence(fence) || !isSourceEnabled(sourceId) || !canQuerySidecar) {
      return;
    }

    await applyRemoteArchiveComments(
      episodeKey: episodeKey,
      mediaCanonicalId: mediaCanonicalId,
      expectedFence: fence,
      comments: fetched.comments,
      label: fetched.label,
      serverUrl: fetched.serverUrl,
      serverLabel: fetched.serverLabel,
      episodeId: fetched.episodeId > 0 ? fetched.episodeId : null,
      bangumiId: fetched.bangumiId,
      bangumiTitle: fetched.bangumiTitle,
      sourceId: sourceId,
      platformId: directPlatformId,
      canonicalTargetKey: directTargetKey,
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
    _sourceRevision++;
    final bucket = _sources[sourceId];
    if (sourceId == supplementalSourceId) {
      if (bucket == null) return;
      bucket.manualEnabled = enabled;
    } else {
      _sourceEnabledStates[sourceId] = enabled;
    }
    if (bucket != null) {
      bucket.setInfo(enabled: enabled);
      _rebuildMergedTimeline();
      _emitSources();
      return;
    }
    // Re-enabling a source that was previously disabled at episode open:
    // check offline archive locally with zero network before doing anything.
    if (enabled && _offlineArchive != null && _activeEpisodeKey != null) {
      final canonicalId = _normalizeCanonicalId(
        _activeMediaCanonicalId,
        _activeEpisodeKey!,
      );
      final bindingKey = DanmakuBindingKey(
        mediaCanonicalId: canonicalId,
        episodeKey: _activeEpisodeKey!,
      );
      final fence = currentFence;
      final entries = await _safeListArchive(_offlineArchive, bindingKey);
      if (!matchesFence(fence)) return;
      for (final entry in entries) {
        if (entry.sourceId != sourceId) continue;
        final decoded = await _readAndDecodeArchiveEntry(_offlineArchive, entry);
        if (!matchesFence(fence) || decoded == null || decoded.comments.isEmpty) {
          return;
        }
        final fingerprint = sourceId == 'danmu_api'
            ? _fingerprint(decoded.serverUrl, decoded.episodeId)
            : null;
        final extra = fingerprint == null ? null : entries.where((e) =>
            e.sourceId == supplementalSourceId &&
            e.bindingFingerprint == fingerprint).firstOrNull;
        final secondary = extra == null
            ? null
            : await _readAndDecodeArchiveEntry(_offlineArchive, extra);
        if (!matchesFence(fence)) return;
        // Publish both buckets together after the last asynchronous read.
        final restored = [
          (entry, decoded),
          if (extra != null && secondary != null && secondary.comments.isNotEmpty)
            (extra, secondary),
        ];
        for (final (index, data) in restored) {
          _applyRestoredArchiveBucket(index, data);
          _activeArchiveHashes.add(index.sha256);
          _restoredArchiveEntries[index.sourceId] = index;
        }
        _rebuildMergedTimeline();
        _emitSources();
        _scheduleTouchRestored([
          for (final (index, _) in restored)
            (episode: bindingKey, sourceId: index.sourceId),
        ]);
        return;
      }
    }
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
      if (previous.autoAlignEnabled != config.autoAlignEnabled &&
          _sources.containsKey(supplementalSourceId)) {
        _emitSources();
      }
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
        if (!bucket.info.enabled ||
            bucket.info.sourceId == 'user_local' ||
            bucket.info.sourceId == supplementalSourceId) {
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
      if (sourceId == supplementalSourceId) continue;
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
    final supplement = _sources[supplementalSourceId];
    final primary = _sources['danmu_api'];
    if (supplement != null && primary != null) {
      // Keep the primary on its existing clock even if the supplement is
      // larger. Evaluate compatibility independently of manual overrides.
      final alignment = DanmakuCrossSourceAligner.align(
        sourceId: supplementalSourceId,
        referenceTimestampsMs: [
          for (final c in primary.rawComments) c.timestamp.inMilliseconds,
        ],
        targetTimestampsMs: [
          for (final c in supplement.rawComments) c.timestamp.inMilliseconds,
        ],
      );
      final compatible = alignment.autoApplied &&
          (_filterConfig.autoAlignEnabled || alignment.suggestedOffsetMs == 0);
      final enabled = supplement.manualEnabled ??
          (primary.info.enabled && compatible);
      final manual = supplement.manualOffsetMs;
      final auto = enabled && compatible && manual == null;
      final offset = manual ??
          (auto ? primary.info.offset.inMilliseconds + alignment.appliedOffsetMs : 0);
      supplement.setInfo(
        enabled: enabled,
        offset: Duration(milliseconds: offset),
      );
      results[supplementalSourceId] = alignment.copyWith(
        appliedOffsetMs: offset,
        autoApplied: auto,
        manualOverride: manual != null,
      );
    }
    _alignmentResults = Map.unmodifiable(results);
  }

  void _handleBlockRulesChanged() {
    _rebuildMergedTimeline(alignSources: false);
  }

  void _rebuildMergedTimeline({bool alignSources = true}) {
    _debugTimelineRebuildCount++;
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
    if (_playbackAllowsRemote != null) _playbackAllowsRemote = false;
    advanceSessionGeneration();
    await _sidecarClient?.stop();
  }

  void _clearTimeline() {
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

  Future<List<OfflineDanmakuIndexEntry>> _safeListArchive(
    OfflineDanmakuArchive archive,
    DanmakuBindingKey bindingKey,
  ) async {
    try {
      return await archive.list(bindingKey);
    } catch (_) {
      return const <OfflineDanmakuIndexEntry>[];
    }
  }

  Future<_DecodedArchiveBucket?> _readAndDecodeArchiveEntry(
    OfflineDanmakuArchive archive,
    OfflineDanmakuIndexEntry entry,
  ) async {
    try {
      final Uint8List? rawBytes;
      if (archive is FileOfflineDanmakuArchive) {
        rawBytes = await archive.readDecompressed(entry);
      } else {
        final diskBytes = await archive.read(entry);
        if (diskBytes == null) return null;
        rawBytes = switch (entry.encoding) {
          OfflineDanmakuBodyEncoding.raw => diskBytes,
          OfflineDanmakuBodyEncoding.gzip => _safeGunzipBytes(diskBytes),
        };
      }
      if (rawBytes == null || rawBytes.isEmpty) return null;
      final input = (bytes: rawBytes, fallbackSourceId: entry.sourceId);
      if (rawBytes.length > 32 * 1024) {
        return await Isolate.run(() => _decodeArchiveBody(input));
      }
      return _decodeArchiveBody(input);
    } catch (_) {
      return null;
    }
  }

  Future<void> _archiveCommentsIfCurrent({
    required DanmakuVersionFence fence,
    required String mediaCanonicalId,
    required String episodeKey,
    required String sourceId,
    required List<DanmakuComment> rawComments,
    required String providerName,
    required String label,
    required String serverUrl,
    required String serverLabel,
    int? episodeId,
    int? bangumiId,
    String? bangumiTitle,
    String? platformId,
    String? canonicalTargetKey,
  }) async {
    final archive = _offlineArchive;
    if (archive == null ||
        rawComments.isEmpty ||
        sourceId == 'user_local' ||
        sourceId == 'local_sidecar' ||
        mediaCanonicalId.trim().isEmpty ||
        episodeKey.trim().isEmpty) {
      return;
    }
    if (!matchesFence(fence) || !isSourceEnabled(sourceId)) return;
    if (archive is FileOfflineDanmakuArchive &&
        !archive.isWithinCommentBatchLimits(rawComments.map((c) => c.text))) {
      return;
    }

    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    if (!bindingKey.isValid) return;

    final encodeInput = (
      sourceId: sourceId,
      providerName: providerName,
      label: label,
      serverUrl: serverUrl,
      serverLabel: serverLabel,
      episodeId: episodeId,
      bangumiId: bangumiId,
      bangumiTitle: bangumiTitle,
      platformId: platformId,
      canonicalTargetKey: canonicalTargetKey,
      comments: List<DanmakuComment>.unmodifiable(rawComments),
    );
    final rawBody = rawComments.length > 500
        ? await Isolate.run(() => _encodeArchiveBody(encodeInput))
        : _encodeArchiveBody(encodeInput);

    if (!matchesFence(fence) || !isSourceEnabled(sourceId)) return;

    try {
      final now = _clock();
      final OfflineDanmakuIndexEntry written;
      if (archive is FileOfflineDanmakuArchive) {
        written = await archive.writeCompressed(
          episode: bindingKey,
          sourceId: sourceId,
          rawBody: rawBody,
          archivedAt: now,
          encoding: OfflineDanmakuBodyEncoding.gzip,
          lastAccessedAt: now,
          validatedAt: now,
          commentCount: rawComments.length,
          providerKey: platformId ?? '',
          bindingFingerprint: canonicalTargetKey ?? '',
        );
      } else {
        final compressed = Uint8List.fromList(gzip.encode(rawBody));
        written = OfflineDanmakuIndexEntry(
          episode: bindingKey,
          sourceId: sourceId,
          sha256: sha256.convert(compressed).toString(),
          byteCount: compressed.length,
          archivedAt: now,
          encoding: OfflineDanmakuBodyEncoding.gzip,
          lastAccessedAt: now,
          validatedAt: now,
          commentCount: rawComments.length,
          providerKey: platformId ?? '',
          bindingFingerprint: canonicalTargetKey ?? '',
        );
        await archive.write(written, compressed);
      }
      if (matchesFence(fence)) {
        _activeArchiveHashes.add(written.sha256);
        _restoredArchiveEntries[sourceId] = written;
      }
      unawaited(_maybeEvictToLimit());
    } catch (_) {
      // Archive persistence failure must never crash active playback.
    }
  }

  Future<void> _maybeEvictToLimit() async {
    final archive = _offlineArchive;
    if (_disposed || archive is! OfflineDanmakuArchiveManagement) return;
    try {
      final stats = await archive.stats(maxBytes: _offlineArchiveMaxBytes);
      if (stats.uniquePhysicalBytes > _offlineArchiveMaxBytes) {
        await archive.evictToLimit(
          maxBytes: _offlineArchiveMaxBytes,
          protectedSha256: Set<String>.of(_activeArchiveHashes),
          targetFillRatio: 0.90,
        );
      }
    } catch (_) {
      // Best-effort background LRU eviction.
    }
  }

  /// Reconstructs a canonical public HTTPS URL from a safe persisted
  /// `canonicalTargetKey` when possible, returning `null` for opaque keys.
  static String? rebuildDirectUrlFromCanonicalTargetKey(String key) {
    final trimmed = key.trim();
    if (trimmed.isEmpty) return null;
    final parts = trimmed.split(':');
    if (parts.length < 2) return null;
    final String? candidate = switch (parts[0]) {
      'bilibili' when parts.length == 3 && parts[1] == 'video' =>
        'https://www.bilibili.com/video/${parts[2]}',
      'bilibili'
          when parts.length == 4 &&
              parts[1] == 'video' &&
              parts[3].startsWith('p') =>
        'https://www.bilibili.com/video/${parts[2]}?p=${parts[3].substring(1)}',
      'bilibili' when parts.length == 3 && parts[1] == 'bangumi' =>
        'https://www.bilibili.com/bangumi/play/${parts[2]}',
      'qq' when parts.length == 4 && parts[1] == 'cover' =>
        'https://v.qq.com/x/cover/${parts[2]}/${parts[3]}.html',
      'qq' when parts.length == 3 && parts[1] == 'cover' =>
        'https://v.qq.com/x/cover/${parts[2]}.html',
      'qq' when parts.length == 3 && parts[1] == 'page' =>
        'https://v.qq.com/x/page/${parts[2]}.html',
      'iqiyi' when parts.length == 3 =>
        'https://www.iqiyi.com/${parts[1]}_${parts[2]}.html',
      'youku' when parts.length == 2 =>
        'https://v.youku.com/v_show/id_${parts[1]}.html',
      'mgtv' when parts.length == 3 =>
        'https://www.mgtv.com/b/${parts[1]}/${parts[2]}.html',
      'bahamut' when parts.length == 3 && parts[1] == 'sn' =>
        'https://ani.gamer.com.tw/animeVideo.php?sn=${parts[2]}',
      'acfun' when parts.length == 2 =>
        parts[1].startsWith('aa')
            ? 'https://www.acfun.cn/bangumi/${parts[1]}'
            : 'https://www.acfun.cn/v/${parts[1]}',
      'youtube' when parts.length == 2 =>
        'https://www.youtube.com/watch?v=${parts[1]}',
      _ => null,
    };
    if (candidate == null) return null;
    final validated = DanmakuDirectUrlPolicy.validate(candidate);
    return validated.isAllowed ? validated.normalizedUrl : null;
  }
}

typedef _ArchiveEncodeInput = ({
  String sourceId,
  String providerName,
  String label,
  String serverUrl,
  String serverLabel,
  int? episodeId,
  int? bangumiId,
  String? bangumiTitle,
  String? platformId,
  String? canonicalTargetKey,
  List<DanmakuComment> comments,
});

typedef _DecodedArchiveBucket = ({
  String sourceId,
  String providerName,
  String label,
  String serverUrl,
  String serverLabel,
  int? episodeId,
  int? bangumiId,
  String? bangumiTitle,
  String? platformId,
  String? canonicalTargetKey,
  List<DanmakuComment> comments,
});

Uint8List _encodeArchiveBody(_ArchiveEncodeInput input) {
  final payload = <String, Object?>{
    'v': 1,
    'sourceId': input.sourceId,
    'providerName': input.providerName,
    'label': input.label,
    'serverUrl': input.serverUrl,
    'serverLabel': input.serverLabel,
    if (input.episodeId != null) 'episodeId': input.episodeId,
    if (input.bangumiId != null) 'bangumiId': input.bangumiId,
    if (input.bangumiTitle != null) 'bangumiTitle': input.bangumiTitle,
    if (input.platformId != null) 'platformId': input.platformId,
    if (input.canonicalTargetKey != null)
      'canonicalTargetKey': input.canonicalTargetKey,
    'comments': <Map<String, Object?>>[
      for (final c in input.comments)
        <String, Object?>{
          'id': c.id,
          't': c.timestamp.inMilliseconds,
          'm': c.mode.index,
          'c': c.colorArgb,
          's': c.fontSize,
          'x': c.text,
          if (c.isSelf) 'u': true,
        },
    ],
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(payload)));
}

_DecodedArchiveBucket? _decodeArchiveBody(
  ({Uint8List bytes, String fallbackSourceId}) input,
) {
  try {
    final text = utf8.decode(input.bytes, allowMalformed: false);
    if (text.trim().isEmpty) return null;
    final decoded = jsonDecode(text);
    if (decoded is Map<String, Object?> &&
        (decoded['v'] == 1 || decoded['version'] == 1)) {
      final rawComments = decoded['comments'];
      if (rawComments is! List<Object?>) return null;
      final sourceId =
          (decoded['sourceId'] as String?)?.trim().isNotEmpty == true
              ? (decoded['sourceId'] as String).trim()
              : input.fallbackSourceId;
      final comments = <DanmakuComment>[];
      for (var i = 0; i < rawComments.length; i++) {
        final item = rawComments[i];
        if (item is! Map<Object?, Object?>) continue;
        final commentText =
            (item['x'] as String?) ?? (item['text'] as String?) ?? '';
        if (commentText.trim().isEmpty) continue;
        final tsRaw = item['t'] ?? item['timestampMs'];
        if (tsRaw is! num || tsRaw.isNaN || tsRaw < 0) continue;
        final modeRaw = item['m'] ?? item['mode'];
        final mode = switch (modeRaw) {
          final int idx when idx >= 0 && idx < DanmakuMode.values.length =>
            DanmakuMode.values[idx],
          final String name => DanmakuMode.values.firstWhere(
            (m) => m.name == name,
            orElse: () => DanmakuMode.scrollRtl,
          ),
          _ => DanmakuMode.scrollRtl,
        };
        final colorRaw = item['c'] ?? item['colorArgb'];
        final sizeRaw = item['s'] ?? item['fontSize'];
        comments.add(
          DanmakuComment(
            id: (item['id'] as String?) ?? '$sourceId#$i',
            sourceId: sourceId,
            timestamp: Duration(milliseconds: tsRaw.toInt()),
            text: commentText,
            mode: mode,
            colorArgb: colorRaw is num ? colorRaw.toInt() : 0xFFFFFFFF,
            fontSize: sizeRaw is num ? sizeRaw.toDouble() : 25.0,
            isSelf: item['u'] == true || item['isSelf'] == true,
          ),
        );
      }
      if (comments.isEmpty) return null;
      comments.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      return (
        sourceId: sourceId,
        providerName: (decoded['providerName'] as String?) ?? 'danmu_api',
        label: (decoded['label'] as String?) ?? sourceId,
        serverUrl: (decoded['serverUrl'] as String?) ?? '',
        serverLabel: (decoded['serverLabel'] as String?) ?? '',
        episodeId: (decoded['episodeId'] as num?)?.toInt(),
        bangumiId: (decoded['bangumiId'] as num?)?.toInt(),
        bangumiTitle: decoded['bangumiTitle'] as String?,
        platformId: decoded['platformId'] as String?,
        canonicalTargetKey: decoded['canonicalTargetKey'] as String?,
        comments: List<DanmakuComment>.unmodifiable(comments),
      );
    }

    final fallbackComments = DanmakuParser.parseJson(
      text,
      sourceId: input.fallbackSourceId,
    );
    if (fallbackComments.isEmpty) return null;
    return (
      sourceId: input.fallbackSourceId,
      providerName: 'danmu_api',
      label: input.fallbackSourceId,
      serverUrl: '',
      serverLabel: '',
      episodeId: null,
      bangumiId: null,
      bangumiTitle: null,
      platformId: null,
      canonicalTargetKey: null,
      comments: List<DanmakuComment>.unmodifiable(fallbackComments),
    );
  } catch (_) {
    return null;
  }
}

Uint8List? _safeGunzipBytes(Uint8List compressed) {
  if (compressed.length < 18 ||
      compressed.length > FileOfflineDanmakuArchive.defaultMaxCompressedBodyBytes ||
      compressed[0] != 0x1f ||
      compressed[1] != 0x8b ||
      compressed[2] != 0x08) {
    return null;
  }
  try {
    final decoded = Uint8List.fromList(gzip.decode(compressed));
    if (decoded.length > FileOfflineDanmakuArchive.defaultMaxDecompressedBodyBytes) {
      return null;
    }
    return decoded;
  } catch (_) {
    return null;
  }
}
