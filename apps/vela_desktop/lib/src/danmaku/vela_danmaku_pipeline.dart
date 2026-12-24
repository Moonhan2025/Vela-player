import 'dart:async';

import 'package:vela_core/vela_core.dart';

import '../app/app_settings_store.dart';
import '../config/vela_data_dir.dart';
import '../storage/file_offline_danmaku_archive.dart';
import 'pipeline/archive_refresh.dart';
import 'pipeline/archive_restore.dart';
import 'pipeline/archive_storage.dart';
import 'pipeline/episode_loader.dart';
import 'pipeline/pipeline_models.dart';
import 'pipeline/sidecar_queries.dart';
import 'pipeline/source_and_personal.dart';
import 'pipeline/timeline_engine.dart';

export 'pipeline/archive_restore.dart'
    show OfflineArchiveRestoreDecision, OfflineArchiveRestoreStatus;
export 'pipeline/pipeline_models.dart' show DanmakuVersionFence, ExternalDanmakuSourceFetcher;

/// Contract 3 implementation: multi-source danmaku aggregator, deduplicator,
/// per-source offset manager, 120Hz binary-search `queryWindow` provider, and
/// `user-danmaku` persistence store.
/// Each mixin runs on this session, so overrides and async guards always
/// observe the same instance. Internal extensions stay out of the public API.
class VelaDanmakuPipeline extends PipelineSession
    with
        TimelineEngine,
        ArchiveStorage,
        ArchiveRestore,
        SidecarQueries,
        ArchiveRefresh,
        SourceAndPersonal,
        EpisodeLoader
    implements DanmakuPipeline {
  static const supplementalSourceId = pipelineSupplementalSourceId;

  VelaDanmakuPipeline({
    super.sidecarClient,
    this.runtimeSettings,
    String? userDanmakuDir,
    super.blockRuleStore,
    super.offlineArchive,
    DateTime Function()? clock,
    Duration offlineArchiveTtl = kDefaultOfflineArchiveTtl,
    int offlineArchiveMaxBytes = kDefaultOfflineArchiveMaxBytes,
    List<String> Function()? expectedExternalSourceIdsProvider,
    ExternalDanmakuSourceFetcher? externalSourceFetcher,
  }) : super(
         clock: clock ?? DateTime.now,
         lowMemoryMode: runtimeSettings == null ? null : () => runtimeSettings.lowMemoryMode,
       ) {
    configurePersonalDirectory(userDanmakuDir ?? defaultUserDanmakuDir());
    configureStorage(
      offlineArchiveMaxBytes,
      FileOfflineDanmakuArchive.defaultMaxCompressedBodyBytes,
      FileOfflineDanmakuArchive.defaultMaxDecompressedBodyBytes,
    );
    configureLoader(offlineArchiveTtl, expectedExternalSourceIdsProvider);
    configureFetcher(externalSourceFetcher);
    blockRuleStore?.configListenable.addListener(_handleBlockRulesChanged);
  }

  /// The same store instance used by the playback owner and control center.
  final AppSettingsStore? runtimeSettings;

  static String defaultUserDanmakuDir() {
    return VelaDataDir.current().child('user-danmaku');
  }

  static String? rebuildDirectUrlFromCanonicalTargetKey(String key) => rebuildDirectUrl(key);

  int advanceSessionGeneration() {
    resetEpisode();
    final generation = nextGeneration();
    // A new video can present before its identity lookup finishes. Invalidate
    // both the render list and the painter's layout in this same call, while
    // keeping the warm sidecar and keyed offline cache available.
    mediaDuration = Duration.zero;
    if (hasSources ||
        mergedComments.isNotEmpty ||
        currentDensityBuckets.isNotEmpty ||
        lastMatchedEpisodeId != null) {
      clearTimeline();
    }
    return generation;
  }

  void _handleBlockRulesChanged() {
    unawaited(rebuildMergedTimeline(alignSources: false));
  }

  @override
  Future<void> clear() async {
    pauseRemoteQueries();
    advanceSessionGeneration();
    await sidecarClient?.stop();
  }

  @override
  Future<void> dispose() async {
    if (disposed) return;
    markDisposed();
    discardCachedRemote();
    discardPreparedBody();
    blockRuleStore?.configListenable.removeListener(_handleBlockRulesChanged);
    disposeTimeline();
    await sidecarClient?.dispose();
    await closeSources();
  }
}
