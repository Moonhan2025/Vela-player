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
import 'danmu_match_service.dart';
import 'danmu_search_service.dart';
import 'danmu_search_terms.dart';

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
  int _measuredDurationSeconds = 0;
  void recordSessionDuration(Duration value) => _measuredDurationSeconds = value.inSeconds;

  int _matchSeconds(DanmuSearchContext? context) =>
      context?.online == true || _measuredDurationSeconds > 0
          ? _measuredDurationSeconds : _mediaDuration.inSeconds;

  // All automatic publication paths share the same decision. A confirmed
  // single episode may need a fresh film search after a zero-duration probe.
  Future<DanmuMatchFetchResult?> reviewAutomaticMatch(
    DanmuMatchFetchResult? result, DanmuSearchContext context, int? episode, {
    required bool Function() current,
    Future<int>? measurement,
    Duration Function()? remaining,
    Future<DanmuMatchFetchResult?> Function()? retryFeature,
  }) async {
    if (!current()) return null;
    final single = context.online && context.complete && context.singleFeature &&
        !context.vetoesFeature(episode);
    final timed = result != null && result.verifiedFeature &&
        DanmuMatchService.featureDuration(result) != null;
    var seconds = _matchSeconds(context);
    if (timed || (single && result?.verifiedFeature != true)) {
      if (seconds <= 0 && measurement != null && remaining != null) {
        final budget = remaining();
        if (budget <= Duration.zero) return null;
        seconds = await measurement.timeout(budget, onTimeout: () => 0);
      }
      if (!current() || seconds <= 0) return null;
    }
    final needsFilm = single && seconds >= 2700;
    if (needsFilm && result?.verifiedFeature != true && retryFeature != null) {
      result = await retryFeature();
    }
    if (!current() || result == null) return null;
    if (result.promotion != null && seconds > 0) {
      result = await DanmuMatchService.recheckPromotion(result, seconds, current);
      if (!current() || result == null) return null;
    }
    final required = needsFilm ? true : context.requiredFeature(episode);
    if (required != null && required != result.verifiedFeature) return null;
    if (result.verifiedFeature && !DanmuSearchService.featureDurationAgrees(
        DanmuMatchService.featureDuration(result), seconds)) {
      return null;
    }
    return result;
  }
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
  final Map<(DanmakuVersionFence, String), Future<bool>>
  _inFlightSourceFetches = {};
  DateTime? _lastRefresh;
  DateTime? get lastRefresh =>
      _lastRefresh ??
      _restoredArchiveEntries.values
          .map((entry) => entry.validatedAt ?? entry.archivedAt)
          .fold<DateTime?>(
            null,
            (prev, next) => prev == null || next.isAfter(prev) ? next : prev,
          );
  OfflineArchiveRestoreDecision? _lastRestoreDecision;
  Duration? _firstTimelinePublishedDuration;
  int _firstScreenRemoteRequestCount = 0;
  int _opportunisticRefreshCount = 0;
  int _debugTimelineRebuildCount = 0;
  ({DanmakuBindingKey key, DanmuMatchFetchResult result})? _cachedRemote;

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
    _personalKey = null;
    _pendingPersonalKey = null;
    _activeEpisodeKey = null;
    _activeMediaCanonicalId = null;
    _lastRefresh = null;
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

  int advanceArchiveEpoch() {
    _preparedBody = null;
    return ++_archiveEpoch;
  }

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
        unawaited(_rebuildMergedTimeline().then((_) => _emitSources()));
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
    advanceArchiveEpoch();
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

  DanmakuBindingKey? _pendingPersonalKey;
  DanmakuBindingKey? _personalKey;
  bool ownsPersonalKey(DanmakuBindingKey key) => _personalKey == key;
  Future<void>? _personalWrites;

  String? _pendingMediaCanonicalId;
  DanmakuEpisodeBinding? Function()? _bindingForRestore;
  int? _subjectId;
  int? _releaseYear;
  DateTime? _calibratedAt;
  bool _trustedPrimary = true;
  final _archiveWrites = <Future<void>>{};

  bool _validPrimary(OfflineDanmakuIndexEntry entry, _DecodedArchiveBucket body) {
    if (entry.sourceId != 'danmu_api' || entry.providerKey.isNotEmpty) return true;
    final bound = _bindingForRestore?.call();
    // New handles may differ after restart. Only accept a replacement with
    // the same endpoint and complete episode label, never a numeric collision.
    if (bound != null && (bound.serverUrl != body.serverUrl ||
        (bound.episodeId != body.episodeId &&
            (bound.bangumiTitle == null || bound.label != body.label)) ||
        (bound.bangumiTitle != null && body.bangumiTitle != null &&
            !DanmuSearchTerms.sameCatalogue(bound.bangumiTitle!, body.bangumiTitle!)))) {
      return false;
    }
    if (bound?.isManual == true) return true;
    final calibration = _calibratedAt;
    if (calibration != null && entry.archivedAt.isBefore(calibration)) return false;
    if (_bindingForRestore != null && entry.bindingFingerprint == 'manual') return false;
    final fingerprint = entry.bindingFingerprint.split(':');
    if (fingerprint.length == 3 && fingerprint.first == 'auto') {
      final subject = int.tryParse(fingerprint[1]);
      final year = int.tryParse(fingerprint[2]);
      if (_subjectId != null && subject != null && subject != _subjectId) return false;
      if (_releaseYear != null && year != null && year != _releaseYear) return false;
    }
    return DanmuSearchTerms.yearCompatible(
        body.bangumiTitle ?? body.label.split(' · ').first, _releaseYear);
  }

  Future<void> invalidateRemoteArchives({
    required Set<DanmakuBindingKey> keys,
    required bool Function(DanmakuBindingKey) includes,
    required bool Function(DanmakuBindingKey) protected,
    bool includeManual = false,
  }) async {
    final archive = _offlineArchive;
    final active = DanmakuBindingKey(mediaCanonicalId: _activeMediaCanonicalId ?? '',
        episodeKey: _activeEpisodeKey ?? '');
    bool selected(DanmakuBindingKey key) =>
        (keys.contains(key) || includes(key)) && !protected(key);
    final cached = _cachedRemote;
    final cachedSelected = cached != null && selected(cached.key);
    if (cachedSelected) _cachedRemote = null;
    if ((selected(active) || (!active.isValid && cachedSelected)) &&
        _sources['danmu_api']?.platformId == null) {
      _sources.remove('danmu_api');
      _sources.remove(supplementalSourceId);
      _restoredArchiveEntries.remove('danmu_api');
      _restoredArchiveEntries.remove(supplementalSourceId);
      _lastMatchedEpisodeId = null;
      _lastMatchedBangumiId = null;
      _lastMatchedBangumiTitle = null;
      _lastRestoreDecision = null;
      await _rebuildMergedTimeline();
      _emitSources();
    }
    if (archive == null) return;
    // An install already inside the archive's write lock must finish first.
    await Future.wait(_archiveWrites.toList());
    final entries = archive is OfflineDanmakuArchiveManagement
        ? await archive.listAllEntries()
        : [for (final key in {...keys, if (active.isValid) active})
            if (selected(key)) ...await archive.list(key)];
    final keep = {for (final entry in entries)
        if (entry.sourceId == 'danmu_api' &&
            (entry.providerKey.isNotEmpty ||
             (!includeManual && entry.bindingFingerprint == 'manual'))) entry.episode};
    for (final entry in entries) {
      if ((entry.sourceId == 'danmu_api' || entry.sourceId == supplementalSourceId) &&
          !keep.contains(entry.episode) && selected(entry.episode)) {
        await archive.remove(entry.episode, entry.sourceId);
      }
    }
  }

  Iterable<String>? _pendingExpectedSourceIds;

  /// Primes the logical media identity and expected external source IDs for the
  /// upcoming [loadLocalOnly] / [loadForEpisode] call without changing their
  /// backward-compatible method signatures.
  void prepareEpisodeContext({
    DanmakuEpisodeBinding? Function()? bindingForRestore,
    int? subjectId,
    int? releaseYear,
    DateTime? calibratedAt,
    DanmakuBindingKey? personalKey,
    String? mediaCanonicalId,
    Iterable<String>? expectedSourceIds,
  }) {
    _bindingForRestore = bindingForRestore;
    _subjectId = subjectId;
    _releaseYear = releaseYear;
    _calibratedAt = calibratedAt;
    _pendingPersonalKey = personalKey;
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
    DanmuSearchContext? context,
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
        context: context,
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
    DanmuSearchContext? context,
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

    await _rebuildMergedTimeline();
    if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);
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
        context: context,
        allowSidecarWakeup: true,
      );
      if (_isCurrentLoad(revision, fence) &&
          decision.staleSourceIds.isNotEmpty &&
          canQuerySidecar &&
          _sidecarClient?.isManagedRunning == true) {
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
            context: context,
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
          context: context,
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
    await _rebuildMergedTimeline();
    if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);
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
    if (_personalKey != null &&
        _personalKey != (_pendingPersonalKey ?? bindingKey)) {
      _clearTimeline();
    }
    _sources.clear();
    _activeEpisodeKey = episodeKey;
    _activeMediaCanonicalId = mediaCanonicalId;
    _lastRefresh = null;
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

    // Legacy archive aliases must never select the personal namespace.
    final personal = _pendingPersonalKey ?? bindingKey;
    _pendingPersonalKey = null;
    _personalKey = null;
    final writes = _personalWrites;
    if (writes != null) await writes;
    final anonymousOrdinal =
        personal.mediaCanonicalId == personal.episodeKey &&
        RegExp(
          r'^s[0-9]+e[0-9]+$',
          caseSensitive: false,
        ).hasMatch(personal.episodeKey);
    if (!anonymousOrdinal && _isCurrentEpisode(revision)) {
      await _loadUserDanmakuFile(personal, revision);
      if (_isCurrentEpisode(revision)) _personalKey = personal;
    }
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
        if (!_validPrimary(entry, decoded)) continue;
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
          cached.key == bindingKey &&
          isSourceEnabled('danmu_api')) {
        _cacheAndSetRemote(bindingKey, cached.result);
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
      _trustedPrimary = true;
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

  void _cacheAndSetRemote(DanmakuBindingKey key, DanmuMatchFetchResult result) {
    // Keep one already parsed pool in memory for exact-key offline replay.
    _cachedRemote = (key: key, result: result);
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
      trusted: _trustedPrimary,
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
    required DanmuSearchContext context,
  }) async {
    if (!canQuerySidecar || _disposed) return null;
    return _sidecarClient?.fetchSupplementFor(
      primary,
      fileName: fileName,
      fallbackTitle: fallbackTitle,
      episodeNumber: episodeNumber,
      seasonNumber: seasonNumber,
      extraTitles: context.aliases,
      context: context,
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
      persistToArchive: _trustedPrimary,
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
      if (sourceId == 'danmu_api') {
        if (episodeId != null) _restoredArchiveEntries.remove(sourceId);
        _trustedPrimary = persistToArchive;
        if (!persistToArchive) _cachedRemote = null;
      }
      if (sourceId == 'danmu_api' && episodeId != null && persistToArchive) {
        _cacheAndSetRemote(
          DanmakuBindingKey(
            mediaCanonicalId: effectiveCanonicalId,
            episodeKey: episodeKey,
          ),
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
      await _rebuildMergedTimeline();
      if (!matchesFence(fence)) return _discardedLoad(episodeKey);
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
        final manual = manualBinding || _bindingForRestore?.call()?.isManual == true;
        final write = _archiveCommentsIfCurrent(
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
          canonicalTargetKey: canonicalTargetKey ??
              (sourceId != 'danmu_api' ? null : manual ? 'manual'
                  : 'auto:${_subjectId ?? ""}:${_releaseYear ?? ""}'),
        );
        _archiveWrites.add(write);
        try {
          await write;
        } finally {
          _archiveWrites.remove(write);
        }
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
      platformId: platformId,
      canonicalTargetKey: canonicalTargetKey,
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
    DanmuMatchRun? execution,
    String? serverUrl,
    Duration? timeoutOverride,
  }) async {
    final client = _sidecarClient;
    if (client == null || !canQuerySidecar) {
      return const <DanmakuComment>[];
    }
    return client.fetchCommentsByEpisodeId(
      episodeId,
      execution: execution,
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
    DanmuMatchRun? execution,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    DanmuSearchContext? context,
    Duration? deadlineOverride,
  }) async {
    final client = _sidecarClient;
    if (client == null || !canQuerySidecar) return null;
    return client.matchAndFetch(
      execution: execution,
      sourceId: 'danmu_api',
      fileName: fileName,
      fileHash16Mb: fileHash16Mb,
      fileSizeBytes: fileSizeBytes,
      videoDurationSeconds: _matchSeconds(context),
      fallbackTitle: fallbackTitle,
      fallbackEpisodeNumber: fallbackEpisodeNumber,
      fallbackSeasonNumber: _seasonForEpisode(_activeEpisodeKey),
      context: context,
      deadlineOverride: deadlineOverride,
    );
  }

  /// Fetches episode danmaku directly for a series-bound bangumi without
  /// running anime search.
  Future<DanmuMatchFetchResult?> fetchSeriesBoundSidecarEpisode({
    DanmuMatchRun? execution,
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
      execution: execution,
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
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final client = _sidecarClient;
    final run = query ?? DanmuManualQuery();
    if (!await _prepareQuery(client, run) || client == null || !run.active) return const [];
    final results = await client.searchAnime(keyword, query: run, onPartialResults: onPartialResults);
    if (run.active && !run.failed && !run.timedOut && !run.rateLimited && run.cooldownMs == 0) {
      await client.readSearchHealth(run);
    }
    return results;
  }

  Future<bool> _prepareQuery(DanmuApiSidecarClient? client, DanmuManualQuery run) async {
    if (client == null || !await _ensureManualSidecar(client)) {
      run.startupFailure = client?.lastFailureKind ?? SidecarFailureKind.launch;
      return false;
    }
    run.preparing = false;
    run.sidecarSessionId = client.sidecarSessionId;
    run.missingCapabilities = client.missingCapabilities;
    run.unprotected = client.unhardenedSidecarDetected;
    run.unknownProtection = client.state == SidecarLifecycleState.external &&
        const {'127.0.0.1', '::1', 'localhost'}.contains(Uri.tryParse(client.baseEndpoint)?.host);
    return true;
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
    DanmuManualQuery? query,
  }) async {
    final client = _sidecarClient;
    final run = query ?? DanmuManualQuery();
    if (!await _prepareQuery(client, run) || client == null || !run.active) return const [];
    return client.fetchBangumiEpisodes(bangumiId, server: serverUrl, query: run);
  }

  /// Fetches and binds a manually selected episode from `danmu_api`.
  Future<DanmakuLoadResult> bindSidecarEpisode({
    DanmuMatchRun? execution,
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
      _pendingMediaCanonicalId ?? _activeMediaCanonicalId,
      episodeKey,
    );
    if (mediaDuration != null && mediaDuration > Duration.zero) {
      _mediaDuration = mediaDuration;
    }
    final client = _sidecarClient;
    if (client != null &&
        await _ensureManualSidecar(client) &&
        _isCurrentLoad(revision, fence)) {
      final session = client.sidecarSessionId;
      if (execution?.sidecarSessionId != null &&
          !identical(execution!.sidecarSessionId, session)) {
        return _discardedLoad(episodeKey);
      }
      execution?.sidecarSessionId = session;
      final comments = await client.fetchCommentsByEpisodeId(
        episodeId,
        execution: execution,
        sourceId: 'danmu_api',
        server: serverUrl,
      );
      if (!_isCurrentLoad(revision, fence)) return _discardedLoad(episodeKey);
      if (comments.isNotEmpty && identical(client.sidecarSessionId, session)) {
        execution?.onBindingReady?.call();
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
  Future<bool> refreshArchiveSources({
    DanmuMatchRun? execution,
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
    DanmuSearchContext? context,
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    if (sourceIds.isEmpty || !matchesFence(fence)) return false;
    final bindingKey = DanmakuBindingKey(
      mediaCanonicalId: mediaCanonicalId,
      episodeKey: episodeKey,
    );
    final tasks = <Future<bool>>[];
    for (final sourceId in sourceIds) {
      if (!isSourceEnabled(sourceId)) continue;
      if (sourceId == supplementalSourceId) continue;
      final flightKey = (fence, '${bindingKey.storageKey}::$sourceId');
      final existing = _inFlightSourceFetches[flightKey];
      if (existing != null) {
        tasks.add(existing);
        continue;
      }
      late final Future<bool> flight;
      flight =
          _refreshSingleArchiveSource(
            execution: execution,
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
            context: context,
            timeoutOverride: timeoutOverride,
            allowSidecarWakeup: allowSidecarWakeup,
          ).catchError((Object _) => false).whenComplete(() {
            if (identical(_inFlightSourceFetches[flightKey], flight)) {
              _inFlightSourceFetches.remove(flightKey);
            }
          });
      _inFlightSourceFetches[flightKey] = flight;
      tasks.add(flight);
    }
    if (tasks.isEmpty) return false;
    final results = await Future.wait(tasks);
    final ok =
        results.every((success) => success) &&
        _sessionGeneration == fence.sessionGeneration &&
        !_disposed;
    if (ok) _lastRefresh = _clock();
    return ok;
  }

  Future<bool> _refreshSingleArchiveSource({
    DanmuMatchRun? execution,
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
    DanmuSearchContext? context,
    Duration? timeoutOverride,
    bool allowSidecarWakeup = false,
  }) async {
    execution ??= DanmuMatchRun(isCurrent: () => matchesFence(fence));
    final mappedNumber = seriesBinding == null || episodeNumber == null
        ? null
        : context != null
        ? context.mapped(seriesBinding, episodeNumber)
        : seriesBinding.mapEpisode(episodeNumber);
    if (mappedNumber == null) seriesBinding = null;
    // Supplemental matches are scheduled by the session after the primary.
    if (sourceId == supplementalSourceId) return false;
    if (!matchesFence(fence) ||
        !isSourceEnabled(sourceId) ||
        !canQuerySidecar) {
      return false;
    }
    final client = _sidecarClient;
    if (client == null && _externalSourceFetcher == null) return false;

    if (isOpportunistic) {
      // Opportunistic SWR only runs when the managed sidecar is already alive
      // or an enabled missing source already woke the instance.
      if (client != null && !client.isManagedRunning) {
        return false;
      }
      _opportunisticRefreshCount++;
    } else {
      _firstScreenRemoteRequestCount++;
      if (allowSidecarWakeup && client != null && _externalSourceFetcher == null) {
        final ok = await ensureSidecarAvailable();
        if (!ok || !matchesFence(fence) || !isSourceEnabled(sourceId)) {
          return false;
        }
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
          // A stale archive is evidence for its own endpoint and episode,
          // never permission to change the binding via a fresh title search.
          if (isOpportunistic && boundEpisode == null) {
            final id = _lastMatchedEpisodeId;
            if (id == null || id <= 0 || _lastMatchedServerUrl.isEmpty) {
              return false;
            }
            boundEpisode = DanmakuEpisodeBinding(
              mediaCanonicalId: mediaCanonicalId,
              episodeKey: episodeKey,
              episodeId: id,
              sidecarSessionId: null,
              catalogId: _lastMatchedBangumiId?.toString(),
              bangumiTitle: _lastMatchedBangumiTitle,
              label: _lastMatchedLabel,
              serverUrl: _lastMatchedServerUrl,
              serverLabel: _lastMatchedServerLabel,
              updatedAt: restoredEntry?.archivedAt ?? _clock(),
            );
          }
          final run = execution;
          Future<DanmuMatchFetchResult?> review(DanmuMatchFetchResult? value) async {
            if (context == null || value == null) return value;
            return reviewAutomaticMatch(value, context, episodeNumber,
                current: () => matchesFence(fence) && run.active);
          }
          if (boundEpisode != null) {
            fetched = await client.fetchBinding(boundEpisode,
                execution: execution, budget: timeoutOverride);
            if (!boundEpisode.isManual) fetched = await review(fetched);
          }
          if (fetched == null &&
              boundEpisode != null &&
              (isOpportunistic || boundEpisode.isManual || execution.rateLimited)) {
            return false;
          }
          if (fetched == null &&
              seriesBinding != null &&
              episodeNumber != null &&
              episodeNumber > 0) {
            fetched = await client.fetchEpisodeByBangumiId(
              execution: execution,
              sourceId: 'danmu_api',
              bangumiId: seriesBinding.catalogId,
              episodeNumber: mappedNumber!,
              labelOffset: seriesBinding.labelOffset,
              bangumiTitle: seriesBinding.bangumiTitle,
              serverUrl: seriesBinding.serverUrl,
              serverLabel: seriesBinding.serverLabel,
              deadlineOverride: timeoutOverride,
            );
            if (!seriesBinding.isManual) fetched = await review(fetched);
          }
          if (fetched == null &&
              seriesBinding != null &&
              (seriesBinding.isManual || execution.rateLimited)) {
            return false;
          }
          if (fetched == null) {
            fetched = await client.matchAndFetch(
            execution: execution,
            sourceId: 'danmu_api',
            fileName: fileName ?? mediaTitle ?? episodeKey,
            fileHash16Mb: fileHash16Mb,
            fileSizeBytes: fileSizeBytes,
            videoDurationSeconds: _matchSeconds(context),
            fallbackTitle: mediaTitle,
            fallbackEpisodeNumber: episodeNumber,
            fallbackSeasonNumber: _seasonForEpisode(episodeKey),
            context: context,
            deadlineOverride: timeoutOverride,
            );
            fetched = await review(fetched);
            if (fetched?.trusted != true) return false;
          }
        }
      }
    } catch (_) {
      // Network, timeout, and parse errors never overwrite healthy archives.
      return false;
    }

    if (fetched == null || fetched.comments.isEmpty) {
      // Empty response must never clobber an existing healthy archive.
      return false;
    }
    final existingCount = _sources[sourceId]?.rawComments.length ?? 0;
    // A user-requested refresh must not replace an existing pool with
    // a partial response. Explicit binding changes use a separate path.
    if (allowSidecarWakeup && sourceId == 'danmu_api' &&
        fetched.comments.length < existingCount) {
      return false;
    }
    if (isOpportunistic &&
        existingCount >= const DanmakuAlignmentConfig().minSourceCount &&
        fetched.comments.length < existingCount) {
      return false;
    }
    if (!matchesFence(fence) ||
        !isSourceEnabled(sourceId) ||
        !canQuerySidecar) {
      return false;
    }

    final applied = await applyRemoteArchiveComments(
      episodeKey: episodeKey,
      mediaCanonicalId: mediaCanonicalId,
      expectedFence: fence,
      manualBinding: boundEpisode?.isManual == true,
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
    return applied.sources.any(
      (source) => source.sourceId == sourceId && source.commentCount > 0,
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
    await _rebuildMergedTimeline();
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
        rawComments: parsed.toList(),
      );
    } catch (_) {
      // Ignore malformed external danmaku file without crashing playback.
    }
  }

  Future<void> _loadUserDanmakuFile(DanmakuBindingKey key, int revision) async {
    final file = _userDanmakuFileFor(key);
    try {
      // Both existence checks are independent. Keep the common cold miss
      // to one round trip before the archive decision.
      final safe = key.episodeKey.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
      final legacy = File(p.join(_userDanmakuDir, '$safe.json'));
      final (hasCurrent, hasLegacy) = await (file.exists(), legacy.exists()).wait;
      String raw;
      if (hasCurrent) {
        raw = await file.readAsString();
      } else {
        // The old filename is lossy. Never infer ownership from playback order.
        if (!hasLegacy) return;
        final rows = jsonDecode(await legacy.readAsString());
        if (rows is! List ||
            rows.isEmpty ||
            !rows.every(
              (row) =>
                  row is Map &&
                  row['mediaCanonicalId'] == key.mediaCanonicalId &&
                  row['episodeKey'] == key.episodeKey,
            )) {
          return;
        }
        raw = jsonEncode(rows);
        if (!_isCurrentEpisode(revision)) return;
        await file.writeAsString(raw, flush: true);
      }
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
        rawComments: parsed.toList(),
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
    final change = ++_offsetRevision;
    if (_largePool) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      if (_disposed ||
          change != _offsetRevision ||
          !identical(bucket, _sources[sourceId])) {
        return;
      }
    }
    await _rebuildMergedTimeline();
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
      await _rebuildMergedTimeline();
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
        if (!_validPrimary(entry, decoded)) return;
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
        await _rebuildMergedTimeline();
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
      await _rebuildMergedTimeline(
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

    final key = _personalKey;
    final revision = _episodeRevision;
    var persisted = false;
    if (key != null &&
        key.isValid &&
        key.mediaCanonicalId.trim().isNotEmpty &&
        key.episodeKey == request.episodeKey) {
      final previous = _personalWrites ?? Future<void>.value();
      await (_personalWrites = previous.then((_) async {
        if (!_isCurrentEpisode(revision)) return;
        final comments = [...?_sources['user_local']?.rawComments, comment];
        final file = _userDanmakuFileFor(key);
        try {
          await file.parent.create(recursive: true);
          final staging = File('${file.path}.tmp');
          await staging.writeAsString(
            jsonEncode([
              for (final c in comments)
                {
                  'id': c.id,
                  'timestampMs': c.timestamp.inMilliseconds,
                  'mode': c.mode.name,
                  'colorArgb': c.colorArgb,
                  'fontSize': c.fontSize,
                  'text': c.text,
                  'isSelf': true,
                },
            ]),
            flush: true,
          );
          await staging.rename(file.path);
          persisted = true;
        } on FileSystemException {
          return;
        }
        if (!_isCurrentEpisode(revision)) return;
        _sources['user_local'] = _DanmakuSourceBucket(
          info: DanmakuSourceInfo(
            sourceId: 'user_local',
            providerName: '本地发送记录',
            label: '我的弹幕 (${comments.length})',
            commentCount: comments.length,
          ),
          rawComments: comments,
        );
      }));
      if (persisted && _isCurrentEpisode(revision)) {
        await _rebuildMergedTimeline(alignSources: false);
        _emitSources();
      }
    }
    return DanmakuSendResult(
      comment: comment,
      persistedLocally: persisted,
      syncedUpstream: false,
      upstreamError: request.syncUpstream ? '目前仅支持本地保存' : null,
    );
  }

  File _userDanmakuFileFor(DanmakuBindingKey key) {
    final digest = sha256.convert(
      utf8.encode(
        jsonEncode([
          key.mediaCanonicalId.trim().toLowerCase(),
          key.episodeKey.trim(),
        ]),
      ),
    );
    return File(p.join(_userDanmakuDir, 'v2-$digest.json'));
  }

  void _handleBlockRulesChanged() {
    unawaited(_rebuildMergedTimeline(alignSources: false));
  }

  int _buildRevision = 0;
  int _offsetRevision = 0;

  Future<void> _rebuildMergedTimeline({bool alignSources = true}) async {
    final revision = ++_buildRevision;
    final session = _sessionGeneration;
    _debugTimelineRebuildCount++;
    final job = _TimelineJob(
      {
        for (final e in _sources.entries)
          e.key:
              _DanmakuSourceBucket(
                  info: e.value.info,
                  rawComments: e.value.rawComments,
                )
                ..manualOffsetMs = e.value.manualOffsetMs
                ..manualEnabled = e.value.manualEnabled,
      },
      _filterConfig,
      _blockRuleStore?.current ?? DanmakuBlockListConfig.defaults,
      alignSources,
      _mediaDuration,
      _heatmapSegments,
    );
    final result = _largePool ? await job.runDetached() : job.build();
    if (_disposed ||
        revision != _buildRevision ||
        session != _sessionGeneration) {
      return;
    }
    if (alignSources) {
      _alignmentResults = result.alignment;
      for (final info in result.infos) {
        _sources[info.sourceId]?.info = info;
      }
    }
    _mergedComments = result.comments;
    _mergeCountsById = result.counts;
    _formattedBurstIds = result.formatted;
    _burstItems = result.bursts;
    _densityBuckets = result.buckets;
    _burstPeaks = result.peaks;
    if (job.duration != _mediaDuration) _recomputeHeatmap();
    _bumpTimelineRevision();
  }

  bool get _largePool =>
      _sources.values.fold<int>(
        0,
        (sum, bucket) => sum + bucket.rawComments.length,
      ) >=
      5000;

  void _bumpTimelineRevision() {
    _timelineRevision++;
    if (!_disposed) _timelineChanges.value = _timelineRevision;
  }

  void _recomputeHeatmap() {
    _densityBuckets = DanmakuParser.computeHeatmapBuckets(
      _mergedComments,
      duration: _mediaDuration,
      segments: _heatmapSegments,
      burstCounts: {
        for (final id in _formattedBurstIds) id: _mergeCountsById[id]!,
      },
    );
    _burstPeaks = DanmakuBurstPeakExtractor.extractPeaks(
      buckets: _densityBuckets,
      bursts: _burstItems,
    );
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
    _preparedBody = null;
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

  // One speculative body, consumed only by an identical content-addressed
  // index row. A changed hash or a clear forces a fresh validated read.
  (OfflineDanmakuIndexEntry, _DecodedArchiveBucket)? _preparedBody;

  Future<bool> prepareArchiveBody(
    OfflineDanmakuIndexEntry entry,
    bool Function() current,
  ) async {
    final archive = _offlineArchive;
    if (archive == null) return false;
    final body = await _readAndDecodeArchiveEntry(archive, entry);
    if (!current() || body == null || body.comments.isEmpty) return false;
    _preparedBody = (entry, body);
    return true;
  }

  Future<_DecodedArchiveBucket?> _readAndDecodeArchiveEntry(
    OfflineDanmakuArchive archive,
    OfflineDanmakuIndexEntry entry,
  ) async {
    try {
      final prepared = _preparedBody;
      if (prepared != null &&
          prepared.$1.episode == entry.episode &&
          prepared.$1.sourceId == entry.sourceId &&
          prepared.$1.sha256 == entry.sha256 &&
          prepared.$1.encoding == entry.encoding &&
          prepared.$1.byteCount == entry.byteCount &&
          prepared.$1.commentCount == entry.commentCount) {
        _preparedBody = null;
        return prepared.$2;
      }
      final Uint8List? rawBytes;
      if (archive is BoundedOfflineDanmakuArchive) {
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
      final body = rawBytes.length > 32 * 1024
          ? await Isolate.run(() => _decodeArchiveBody(input))
          : _decodeArchiveBody(input);
      if (body != null &&
          archive is BoundedOfflineDanmakuArchive &&
          !await archive.isWithinCommentBatchLimits(
            body.comments.map((c) => c.text),
          )) {
        return null;
      }
      return body;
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
    if (archive is BoundedOfflineDanmakuArchive) {
      try {
        if (!await archive.isWithinCommentBatchLimits(
          rawComments.map((c) => c.text),
        )) {
          return;
        }
      } catch (_) {
        return;
      }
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
      if (archive is BoundedOfflineDanmakuArchive) {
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

typedef _TimelineResult = ({
  List<DanmakuComment> comments,
  List<DanmakuSourceInfo> infos,
  Map<String, DanmakuAlignmentResult> alignment,
  Map<String, int> counts,
  Set<String> formatted,
  List<DanmakuBurstItem> bursts,
  List<DanmakuDensityBucket> buckets,
  List<DanmakuBurstPeak> peaks,
});

/// Contains only Dart values. Never capture the pipeline, client or notifiers.
final class _TimelineJob {
  _TimelineJob(
    this._sources,
    this._filterConfig,
    this.rules,
    this.alignSources,
    this.duration,
    this.segments,
  );
  final Map<String, _DanmakuSourceBucket> _sources;
  final DanmakuFilterConfig _filterConfig;
  final DanmakuBlockListConfig rules;
  final bool alignSources;
  final Duration duration;
  final int segments;
  static const supplementalSourceId = VelaDanmakuPipeline.supplementalSourceId;
  Map<String, DanmakuAlignmentResult> _alignmentResults = const {};

  Future<_TimelineResult> runDetached() => Isolate.run(build);

  _TimelineResult build() {
    if (alignSources) _updateSourceAlignment();
    final combined = <DanmakuComment>[];
    String displayText(String raw) =>
        DanmakuTextConverter.convert(raw, _filterConfig.scriptMode);
    DanmakuComment displayed(DanmakuComment c) {
      final text = displayText(c.text);
      if (text == c.text) return c;
      return DanmakuComment(
        id: c.id,
        sourceId: c.sourceId,
        timestamp: c.timestamp,
        text: text,
        mode: c.mode,
        colorArgb: c.colorArgb,
        fontSize: c.fontSize,
        isSelf: c.isSelf,
      );
    }

    final matcher = DanmakuBlockMatcher.compile(
      config: rules,
      legacyBlockedKeywords: _filterConfig.blockedKeywords,
    );

    for (final bucket in _sources.values) {
      if (!bucket.info.enabled) continue;
      final offset = bucket.info.offset;
      for (final c in bucket.rawComments) {
        if (!_isModeAllowed(c.mode)) continue;
        if (!_filterConfig.showColored && c.colorArgb != 0xFFFFFFFF) continue;
        if (matcher.isBlocked(c.text, convertedText: displayText(c.text))) {
          continue;
        }
        final shifted = c.timestamp + offset;
        if (shifted < Duration.zero) continue;
        combined.add(
          offset == Duration.zero
              ? c
              : DanmakuComment(
                  id: c.id,
                  sourceId: c.sourceId,
                  timestamp: shifted,
                  text: c.text,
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

    for (var i = 0; i < burstItems.length; i++) {
      final item = burstItems[i];
      burstItems[i] = item.copyWith(displayText: displayText(item.displayText));
    }
    display.sort((a, b) => a.timestamp.compareTo(b.timestamp));

    final deduped = DanmakuDeduplicator.deduplicate(
      display,
      strength: _filterConfig.effectiveDedupStrength,
    );

    final buckets = DanmakuParser.computeHeatmapBuckets(
      deduped.comments,
      duration: duration,
      segments: segments,
      burstCounts: burstCounts,
    );
    return (
      comments: List<DanmakuComment>.unmodifiable(
        deduped.comments.map(displayed),
      ),
      infos: List<DanmakuSourceInfo>.unmodifiable(
        _sources.values.map((e) => e.info),
      ),
      alignment: _alignmentResults,
      counts: Map<String, int>.unmodifiable({
        ...deduped.mergeCountsById,
        ...burstCounts,
      }),
      formatted: Set<String>.unmodifiable(burstCounts.keys),
      bursts: List<DanmakuBurstItem>.unmodifiable(burstItems),
      buckets: List<DanmakuDensityBucket>.unmodifiable(buckets),
      peaks: List<DanmakuBurstPeak>.unmodifiable(
        DanmakuBurstPeakExtractor.extractPeaks(
          buckets: buckets,
          bursts: burstItems,
        ),
      ),
    );
  }

  bool _isModeAllowed(DanmakuMode mode) {
    return switch (mode) {
      DanmakuMode.topFixed => _filterConfig.showTop,
      DanmakuMode.bottomFixed => _filterConfig.showBottom,
      DanmakuMode.advanced => _filterConfig.showAdvanced,
      DanmakuMode.scrollRtl ||
      DanmakuMode.reverseScrollLtr => _filterConfig.showScroll,
    };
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
      final canAlign =
          reference != null &&
          !identical(reference, bucket) &&
          bucket.info.enabled &&
          sourceId != 'user_local';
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
      final compatible =
          alignment.autoApplied &&
          (_filterConfig.autoAlignEnabled || alignment.suggestedOffsetMs == 0);
      final enabled =
          supplement.manualEnabled ?? (primary.info.enabled && compatible);
      final manual = supplement.manualOffsetMs;
      final auto = enabled && compatible && manual == null;
      final offset =
          manual ??
          (auto
              ? primary.info.offset.inMilliseconds + alignment.appliedOffsetMs
              : 0);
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
        (byMode[comment.mode] ??= []).add(
          DanmakuBurstSourceEntry(
            id: '$i',
            text: DanmakuTextConverter.convert(
              comment.text,
              DanmakuScriptMode.toSimplified,
            ),
            timestampMs: comment.timestamp.inMilliseconds,
          ),
        );
      }
    }
    for (final items in byMode.values) {
      for (final burst in DanmakuBurstClusterer.cluster(items: items)) {
        final representative = comments[int.parse(burst.sourceItemIds.first)];
        if (burst.repeatCount == 1) {
          out.add(representative);
          continue;
        }
        final label =
            representative.text +
            burst.displayText.substring(burst.displayText.lastIndexOf(' ×'));
        burstItems.add(burst.copyWith(displayText: label));
        counts[representative.id] = burst.repeatCount;
        out.add(
          DanmakuComment(
            id: representative.id,
            sourceId: representative.sourceId,
            timestamp: representative.timestamp,
            text: label,
            mode: representative.mode,
            colorArgb: representative.colorArgb,
            fontSize: representative.fontSize,
          ),
        );
      }
    }
    return out;
  }
}
