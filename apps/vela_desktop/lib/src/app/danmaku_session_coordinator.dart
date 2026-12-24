import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/danmaku_style.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../startup/startup_timing.dart';
import 'danmaku_session/archive_and_recovery.dart';
import 'danmaku_session/binding_evidence.dart' as evidence;
import 'danmaku_session/danmaku_preferences.dart';
import 'danmaku_session/episode_load_runner.dart';
import 'danmaku_session/manual_danmaku_actions.dart';
import 'danmaku_session/session_lifecycle.dart';
import 'danmaku_session/source_settings.dart';
import 'danmaku_session/stream_preload.dart';

export 'danmaku_session/manual_danmaku_actions.dart' show DanmakuRefreshResult;

typedef DanmakuSessionFacade = DanmakuSessionCoordinator;

/// Owns danmaku loading, presentation settings and bindings for the active media.
///
/// A sidecar's `bangumiId` can be its own `animeId`. Keep it in sidecar
/// requests and bindings, never use it as a Bangumi subject ID.
class DanmakuSessionCoordinator {
  DanmakuSessionCoordinator({
    required this.danmakuPipeline,
    required this.mediaProvider,
    required ReadMediaSession readSession,
    required MediaDisplayInfo? Function(MediaItem, MediaEpisodeIdentity?) readDisplayInfo,
    required Duration Function() readInterpolatedPosition,
    required Future<void> Function(Duration) seekTo,
    required PublishToast publishToast,
    PublishActionToast? publishActionToast,
    void Function(MediaItem, String)? rememberMatchedPoster,
    int? Function(int)? cachedSubjectYear,
    required VoidCallback onChanged,
    required bool persistToDisk,
    Future<SeriesPreference?> Function(String)? readSeriesPreference,
    DanmakuBindingCacheStore? bindingCache,
    DanmakuAutoLoadCoordinator? autoLoad,
    DanmakuBlockRuleStore? blockRuleStore,
    DateTime Function()? clock,
  }) {
    final bindings = bindingCache ?? InMemoryDanmakuBindingCacheStore();
    final pipeline = danmakuPipeline;
    final rules =
        blockRuleStore ??
        (pipeline is VelaDanmakuPipeline ? pipeline.blockRuleStore : null) ??
        DanmakuBlockRuleStore(persistToDisk: persistToDisk);
    final timing = StartupTimingRecorder.instance;
    _session = SessionLifecycle(
      pipeline: pipeline,
      bindings: bindings,
      blockRules: rules,
      autoLoad: autoLoad ?? DanmakuAutoLoadCoordinator(bindingCache: bindings),
      readSession: readSession,
      displayInfo: readDisplayInfo,
      readPosition: readInterpolatedPosition,
      seekTo: seekTo,
      publishToast: publishToast,
      publishActionToast: publishActionToast,
      clock: clock ?? DateTime.now,
      onChanged: onChanged,
      beginTrace: timing.beginPlaybackTrace,
      milestone: timing.milestone,
      loadEpisode: (item, generation) => _runner.loadDanmakuForCurrent(item, generation),
      cancelManualQueries: () => _manual.cancelManualQueries(),
      discardStreamPreload: discardStreamPreload,
      retireSupplement: () => _recovery.retireSupplement(),
      checkDuration: (duration) => _recovery.checkDuration(duration),
      isVisible: () => _preferences.danmakuVisible,
      isOnline: isOnline,
      syncOffsets: () => _preferences.onSourcesChanged(),
      clearWrittenOffsets: () => _preferences.clearWrittenOffsets(),
      forgetSupplementOffset: () => _preferences.forgetSupplementOffset(),
    );
    _preferences = DanmakuPreferences(_session);
    _sources = SourceSettings(_session, _preferences);
    final bindingEvidence = evidence.BindingEvidence(_session, cachedSubjectYear, rememberMatchedPoster);
    _streams = StreamPreload(_session, bindingEvidence, _preferences, readSeriesPreference);
    _recovery = ArchiveAndRecovery(
      _session,
      bindingEvidence,
      _preferences,
      _sources,
      (pipeline, key, current) => _manual.offerSearch(pipeline, key, current),
    );
    _manual = ManualDanmakuActions(_session, _preferences, bindingEvidence, _streams, _sources, _recovery);
    _runner = EpisodeLoadRunner(_session, mediaProvider, bindingEvidence, _streams, _recovery, _preferences);
  }

  final DanmakuPipeline danmakuPipeline;
  final MediaSourceProvider mediaProvider;
  late final SessionLifecycle _session;
  late final DanmakuPreferences _preferences;
  late final SourceSettings _sources;
  late final StreamPreload _streams;
  late final ManualDanmakuActions _manual;
  late final ArchiveAndRecovery _recovery;
  late final EpisodeLoadRunner _runner;

  static bool isOnline(MediaItem item) => evidence.isOnline(item);
  static String seriesIdFor(MediaItem? item, MediaEpisodeIdentity? identity) => evidence.seriesIdFor(item, identity);
  @visibleForTesting
  static DanmuSearchContext streamTitles(MediaItem item) => evidence.searchTitlesFor(item, null, null);
  @visibleForTesting
  static bool needsSupplement(Iterable<DanmakuComment> timeline, Duration duration) =>
      ArchiveAndRecovery.needsSupplement(timeline, duration);

  int get mediaGeneration => _session.generation;
  DanmakuBlockRuleStore get danmakuBlockRuleStore => _session.blockRules;
  void attach() => _session.attach();
  void onMediaOpening([int? generation]) => _session.onMediaOpening(generation);
  void recordMeasurement(PlaybackState state, int generation) => _session.recordMeasurement(state, generation);
  bool onPlaybackSample(PlaybackState state, {int? generation}) =>
      _session.onPlaybackSample(state, generation: generation);
  void cancelLoad() => _session.cancelLoad();
  void onMediaClosing(int generation) => _session.onMediaClosing(generation);
  void clearSources() => _session.clearSources();
  void loadForCurrent(MediaItem item, int generation, {String? confirmedUri}) =>
      _session.loadForCurrent(item, generation, confirmedUri: confirmedUri);
  Future<void> attachLocalFiles(List<String> danmakuPaths, int generation) =>
      _session.attachLocalFiles(danmakuPaths, generation);
  void discardStreamPreload() => _streams.discardStreamPreload();
  void preloadStream(MediaItem item, bool Function() ownsAttempt) => _streams.preloadStream(item, ownsAttempt);
  Future<void> retryWithDisplayInfo({
    MediaEpisodeIdentity? previous,
    required MediaDisplayInfo info,
    required String rawPath,
  }) => _recovery.retryWithDisplayInfo(previous: previous, info: info, rawPath: rawPath);

  void refreshIdentity(MediaEpisodeIdentity identity, int generation) {
    _preferences.observeIdentityForOffsets(identity, generation);
    final bindingStore = _session.bindings;
    if (bindingStore is! DiskDanmakuBindingStore) return;
    // Late local identification enriches the original hash-keyed binding.
    // Other cuts must still be able to inherit that manual choice.
    final item = _session.item;
    final key = item != null && isOnline(item)
        ? evidence.bindingKeyFor(item, identity)
        : DanmakuBindingKey(mediaCanonicalId: identity.series.canonicalId, episodeKey: identity.episodeKey);
    unawaited(() async {
      await bindingStore.load();
      if (!_session.isCurrent(generation) || !identical(_session.identity, identity)) return;
      final direct = bindingStore.confirmed(key);
      if (direct != null &&
          !direct.isManual &&
          bindingStore.conflictsWithSubject(key, evidence.subjectIdFor(identity.series))) {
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
      for (final id in seriesKeys)
        if (id.trim().isNotEmpty) id.trim().toLowerCase(),
      if (oldBangumiId != null && oldBangumiId > 0) ...['bangumi:$oldBangumiId', '$oldBangumiId'],
    };
    if (owners.isEmpty) return 0;
    final episodes = episodeKeys.map((e) => e.trim()).where((e) => e.isNotEmpty).toSet();
    bool includes(DanmakuBindingKey key) =>
        owners.contains(key.mediaCanonicalId.trim().toLowerCase()) &&
        (episodes.isEmpty || episodes.contains(key.episodeKey) || key.mediaCanonicalId == 'bangumi:$oldBangumiId');
    final pipeline = _session.pipeline;
    final active = evidence.bindingKeyFor(_session.item, _session.identity);
    final keys = <DanmakuBindingKey>{};
    if (includes(active)) {
      if (pipeline is VelaDanmakuPipeline && pipeline.ownsPersonalKey(active)) {
        final restored = pipeline.lastRestoreDecision?.bindingKey;
        if (restored != null) keys.add(restored);
      }
      _session.cancelAutomaticWork();
      keys.add(active);
    }
    discardStreamPreload();
    if (pipeline is VelaDanmakuPipeline) pipeline.advanceBindingRevision();
    final store = _session.bindings;
    var removed = 0;
    if (store is DiskDanmakuBindingStore) {
      removed = await store.invalidateAutoBindingsForSeries(
        episodeKeys: episodes,
        seriesKeys: owners,
        oldBangumiId: oldBangumiId,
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
        keys: keys,
        includes: includes,
        protected: (key) =>
            store.get(key)?.isManual == true ||
            (store is DiskDanmakuBindingStore && store.getDirectTarget(key) != null),
      );
    }
    return removed;
  }

  ValueListenable<List<DanmakuBurstPeak>> get burstPeaksNotifier => _session.burstPeaksNotifier;
  Future<void> jumpToNextDanmakuBurst() => _session.jumpToNextDanmakuBurst();
  Listenable get danmakuSettingsChanges => _session.danmakuSettingsChanges;
  List<DanmakuSourceInfo> get danmakuSources => _session.danmakuSources;
  List<DanmakuDensityBucket> get densityBuckets => _session.densityBuckets;

  bool get commentRateLimited => _manual.commentRateLimited;
  int get danmakuSearchPromptVersion => _manual.danmakuSearchPromptVersion;
  String get suggestedSearchKeyword => _manual.suggestedSearchKeyword;
  bool get lastSearchPromptAuto => _manual.lastSearchPromptAuto;
  List<String> get danmakuSearchTitles => _manual.danmakuSearchTitles;
  DanmuSearchContext? get danmakuSearchContext => _manual.danmakuSearchContext;
  void openManualDanmakuSearch({bool automatic = false}) => _manual.openManualDanmakuSearch(automatic: automatic);
  Future<bool> restoreAutomaticMatch() => _manual.restoreAutomaticMatch();
  Future<List<DanmuAnimeSearchResult>> searchDanmakuAnime(
    String keyword, {
    DanmuManualQuery? query,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) => _manual.searchDanmakuAnime(keyword, query: query, onPartialResults: onPartialResults);
  Future<List<DanmuEpisodeInfo>> fetchDanmakuEpisodes(String bangumiId, {String? serverUrl, DanmuManualQuery? query}) =>
      _manual.fetchDanmakuEpisodes(bangumiId, serverUrl: serverUrl, query: query);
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
  }) => _manual.bindDanmakuEpisode(
    episodeId: episodeId,
    label: label,
    serverUrl: serverUrl,
    serverLabel: serverLabel,
    sidecarSessionId: sidecarSessionId,
    catalogId: catalogId,
    bangumiId: bangumiId,
    bangumiTitle: bangumiTitle,
    providerEpisodeNumber: providerEpisodeNumber,
    inheritSeries: inheritSeries,
  );
  Future<DanmuDirectUrlFetchResult> loadCommentsByDirectUrl(String rawUrl, {String sourceId = 'danmu_api'}) =>
      _manual.loadCommentsByDirectUrl(rawUrl, sourceId: sourceId);
  Future<DanmakuRefreshResult> refreshCurrentDanmaku({bool reconsiderSparsePool = false}) =>
      _manual.refreshCurrentDanmaku(reconsiderSparsePool: reconsiderSparsePool);

  bool get danmakuVisible => _preferences.danmakuVisible;
  double get danmakuOpacity => _preferences.danmakuOpacity;
  double get danmakuDisplayArea => _preferences.danmakuDisplayArea;
  double get danmakuFontScale => _preferences.danmakuFontScale;
  double get danmakuScrollSpeed => _preferences.danmakuScrollSpeed;
  bool get danmakuScaleWithScreen => _preferences.danmakuScaleWithScreen;
  bool get danmakuAvoidSubtitles => _preferences.danmakuAvoidSubtitles;
  String get danmakuFontFamily => _preferences.danmakuFontFamily;
  bool get danmakuBold => _preferences.danmakuBold;
  DanmakuStrokeStyle get danmakuStrokeStyle => _preferences.danmakuStrokeStyle;
  DanmakuFilterConfig get danmakuFilterConfig => _preferences.danmakuFilterConfig;
  DanmakuDedupStrength get danmakuDedupStrength => _preferences.danmakuDedupStrength;
  bool get globalDanmakuVisible => _preferences.globalDanmakuVisible;
  int get globalDanmakuOffsetMs => _preferences.globalDanmakuOffsetMs;
  DanmakuFilterConfig get globalDanmakuFilterConfig => _preferences.globalDanmakuFilterConfig;
  int? get activeSeriesDanmakuOffsetMs => _preferences.activeSeriesDanmakuOffsetMs;
  bool get inlineInteractionEnabled => _preferences.inlineInteractionEnabled;
  bool get hdrAdaptiveEnabled => _preferences.hdrAdaptiveEnabled;
  double get hdrAdaptiveStrength => _preferences.hdrAdaptiveStrength;
  int get offlineArchiveMaxBytes => _preferences.offlineArchiveMaxBytes;

  Future<void> loadPreferences() => _preferences.loadPreferences();
  Future<void> reloadAfterProfileImport() => _preferences.reloadAfterProfileImport();
  void toggleDanmakuVisible() => _preferences.toggleDanmakuVisible();
  void resetDanmakuStyleDefaults() => _preferences.resetDanmakuStyleDefaults();
  Future<void> adjustSourceOffset(String sourceId, Duration delta) => _preferences.adjustSourceOffset(sourceId, delta);
  Future<void> updateDanmakuFilter(DanmakuFilterConfig Function(DanmakuFilterConfig current) mutate) =>
      _preferences.updateDanmakuFilter(mutate);
  Future<void> applySeriesDanmakuPreferences(
    SeriesPreference? pref, {
    bool clearSourceAdjustments = true,
    bool explicitSeriesSwitch = false,
    bool sameVerifiedTrack = true,
  }) => _preferences.applySeriesDanmakuPreferences(
    pref,
    clearSourceAdjustments: clearSourceAdjustments,
    explicitSeriesSwitch: explicitSeriesSwitch,
    sameVerifiedTrack: sameVerifiedTrack,
  );
  Future<void> setDanmakuDedupStrength(DanmakuDedupStrength strength) => _preferences.setDanmakuDedupStrength(strength);
  Future<void> setOfflineArchiveMaxBytes(int maxBytes) => _preferences.setOfflineArchiveMaxBytes(maxBytes);
  Future<void> setInlineInteractionEnabled(bool enabled) => _preferences.setInlineInteractionEnabled(enabled);
  Future<void> setHdrAdaptiveEnabled(bool enabled) => _preferences.setHdrAdaptiveEnabled(enabled);
  Future<void> setHdrAdaptiveStrength(double strength) => _preferences.setHdrAdaptiveStrength(strength);
  Future<void> setGlobalDanmakuOffsetMs(int offsetMs) => _preferences.setGlobalDanmakuOffsetMs(offsetMs);
  void setDanmakuOpacity(double opacity) => _preferences.setDanmakuOpacity(opacity);
  void setDanmakuDisplayArea(double area) => _preferences.setDanmakuDisplayArea(area);
  void setDanmakuFontScale(double scale) => _preferences.setDanmakuFontScale(scale);
  void setDanmakuScrollSpeed(double speed) => _preferences.setDanmakuScrollSpeed(speed);
  void setDanmakuScaleWithScreen(bool value) => _preferences.setDanmakuScaleWithScreen(value);
  void setDanmakuAvoidSubtitles(bool value) => _preferences.setDanmakuAvoidSubtitles(value);
  void setDanmakuFontFamily(String family) => _preferences.setDanmakuFontFamily(family);
  void setDanmakuBold(bool value) => _preferences.setDanmakuBold(value);
  void setDanmakuStrokeStyle(DanmakuStrokeStyle style) => _preferences.setDanmakuStrokeStyle(style);

  SourceSettings get sourceSettings => _sources;
  SidecarLifecycle? get sidecarLifecycle => _sources.sidecarLifecycle;
  String get danmakuSidecarError => _sources.danmakuSidecarError;
  Map<String, DanmakuAlignmentResult> get danmakuAlignmentResults => _sources.danmakuAlignmentResults;
  Duration? get firstTimelinePublishedDuration => _sources.firstTimelinePublishedDuration;
  int get firstScreenRemoteRequestCount => _sources.firstScreenRemoteRequestCount;
  int get opportunisticRefreshCount => _sources.opportunisticRefreshCount;

  Future<OfflineDanmakuArchiveStats> getOfflineArchiveStats() => _sources.getOfflineArchiveStats();
  Future<void> clearOfflineArchive({bool protectActive = false}) =>
      _sources.clearOfflineArchive(protectActive: protectActive);
  Future<String?> blockDanmakuKeyword(String rawText, {String note = ''}) =>
      _sources.blockDanmakuKeyword(rawText, note: note);
  Future<String?> blockDanmakuSimilar(
    String rawText, {
    double similarityThreshold = DanmakuBlockRule.defaultSimilarityThreshold,
    String note = '',
  }) => _sources.blockDanmakuSimilar(rawText, similarityThreshold: similarityThreshold, note: note);
  Future<void> undoBlockRule(String ruleId) => _sources.undoBlockRule(ruleId);
  Future<void> toggleSourceEnabled(String sourceId, bool enabled) => _sources.toggleSourceEnabled(sourceId, enabled);
  Future<void> sendDanmaku({
    required String text,
    DanmakuMode mode = DanmakuMode.scrollRtl,
    int colorArgb = 0xFFFFFFFF,
    double fontSize = 25.0,
  }) => _sources.sendDanmaku(text: text, mode: mode, colorArgb: colorArgb, fontSize: fontSize);

  void dispose() => _session.dispose();
}
