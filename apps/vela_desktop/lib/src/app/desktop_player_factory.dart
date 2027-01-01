import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ChangeNotifier, kReleaseMode;
import 'package:vela_core/vela_core.dart';

import '../config/index.dart';
import 'danmaku_session/index.dart'
    show DanmakuBlockRuleStore, DanmuApiSidecarClient, DiskDanmakuBindingStore, VelaDanmakuPipeline;
import '../media/bangumi/index.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/managed_runtime_store.dart';
import '../storage/index.dart';
import 'desktop_library.dart';
import 'playback_orchestrator/sleep_recovery.dart';
import 'system_watch_aids_coordinator.dart';

/// Assembles one shared production dependency graph per desktop player.
abstract final class DesktopPlayerFactory {
  // The Windows entry point supplies the process boundary before creating
  // the first graph. Replacements after sleep use the same binding.
  static LibmpvPlanBPlayerBackend Function(
    NativeVideoSurfaceHost host,
    String logFile,
    QualityRuntimeConfig? Function() quality,
  )? createPlayer;
  /// The root owns this handle. Each replacement gets a new desktop graph.
  static SleepRecovery<T> createSleepRecovery<T extends ChangeNotifier>({
    required T Function() create,
    required SystemWatchAidsCoordinator Function(T) watchAids,
  }) => SleepRecovery(
    create,
    (player, resume) => watchAids(player).onSleepReturn = resume,
    (player) => watchAids(player).reportSleepFailure(),
  );

  static BoundedOfflineDanmakuArchive createOfflineArchive(
    DesktopLibrary library,
  ) => _LazyOfflineDanmakuArchive(library);

  static ({
    LibmpvPlanBPlayerBackend backend,
    AnimeJaNaiQualityEngine quality,
    VelaDanmakuPipeline danmaku,
    DanmakuBlockRuleStore blockRuleStore,
    LocalFileMediaSourceProvider media,
    DesktopLibrary library,
    LocalWatchHistoryStore history,
    AppSettingsStore settings,
    DiskDanmakuBindingStore bindingCache,
    HttpBangumiSearchClient search,
    VelaEnhancementService enhancement,
    EnhancementInstallerService installer,
    Win32PlanBSurfaceHost surfaceHost,
    Win32DpapiCredentialStore credentialStore,
    RecentThumbCache thumbCache,
  }) createDefault(
    VelaRuntimeConfig config, {
    AppSettingsStore? settingsStore,
    required Future<void> Function() onInstallActivated,
    required Future<void> Function() onBeforeUninstall,
  }) {
    final surfaceHost = Win32PlanBSurfaceHost();
    late final AnimeJaNaiQualityEngine quality;
    final make = createPlayer;
    if (kReleaseMode && make == null) throw StateError('缺少独立播放入口');
    final backend = make == null
        ? LibmpvPlanBPlayerBackend(surfaceHost: surfaceHost, mpvLogFile: config.mpvLogFile)
        : make(surfaceHost, config.mpvLogFile, () => quality.runtimeConfig);
    quality = AnimeJaNaiQualityEngine(backend: backend);
    final managedStore = ManagedRuntimeStore();
    final enhancement = VelaEnhancementService(
      qualityEngine: quality,
      managedStore: managedStore,
    );
    final settings = settingsStore ?? AppSettingsStore();
    final enhancementInstaller = EnhancementInstallerService(
      readDownloadSource: () => settings.downloadSourcePreferences,
      store: managedStore,
      readActiveSource: () => enhancement.preferences.runtimeSource,
      readByorBound: () => enhancement.preferences.hasByorRoot,
      readProxyOverride: () => enhancement.preferences.proxyOverride,
      readManagedRuntimeRoot: () => enhancement.preferences.managedRuntimeRoot,
      onManagedRuntimeRootChanged: (nextRoot) =>
          enhancement.setManagedRuntimeRoot(nextRoot),
      onRootChangedRefresh: () => enhancement.refreshAfterManagedRootChanged(),
      onInstallActivated: onInstallActivated,
      onBeforeUninstall: onBeforeUninstall,
    );
    final library = DesktopLibrary(VelaDataDir.current());
    final credentialStore = Win32DpapiCredentialStore(dataDir: library.dataDir);
    final thumbCache = RecentThumbCache(dataDir: library.dataDir);
    final history = library.history;
    final media = LocalFileMediaSourceProvider(
      historyStore: history,
      defaultDirectory: config.defaultMediaDir,
    );
    final blockRuleStore = DanmakuBlockRuleStore();
    final danmaku = VelaDanmakuPipeline(
      blockRuleStore: blockRuleStore,
      runtimeSettings: settings,
      offlineArchive: createOfflineArchive(library),
      sidecarClient: DanmuApiSidecarClient(
        baseEndpoint: config.danmuApiEndpoint,
        launcherPath: config.danmuApiLauncherPath,
        serverEndpoints: config.danmuServers,
        initialOutboundProxy: settings.danmakuOutboundProxy,
      ),
    );
    return (
      backend: backend,
      quality: quality,
      danmaku: danmaku,
      blockRuleStore: blockRuleStore,
      media: media,
      history: history,
      settings: settings,
      library: library,
      bindingCache: library.bindings,
      search: HttpBangumiSearchClient(),
      enhancement: enhancement,
      installer: enhancementInstaller,
      surfaceHost: surfaceHost,
      credentialStore: credentialStore,
      thumbCache: thumbCache,
    );
  }
}

/// Binds the offline danmaku archive to the shared desktop SQLite repository
/// only after the library finishes its first-frame deferred open.
final class _LazyOfflineDanmakuArchive
    implements OfflineDanmakuArchiveManagement, BoundedOfflineDanmakuArchive {
  _LazyOfflineDanmakuArchive(this._library);

  final DesktopLibrary _library;
  SqliteLibraryRepository? _boundRepository;
  FileOfflineDanmakuArchive? _archive;

  Future<FileOfflineDanmakuArchive?> _resolve() async {
    var repo = _library.repository;
    if (repo == null) {
      await _library.ready();
      repo = _library.repository;
    }
    if (repo == null) {
      _boundRepository = null;
      _archive = null;
      return null;
    }
    if (!identical(repo, _boundRepository)) {
      _boundRepository = repo;
      _archive = FileOfflineDanmakuArchive(repo);
    }
    return _archive;
  }

  @override
  Future<bool> isWithinCommentBatchLimits(
    Iterable<String> commentTexts,
  ) async =>
      (await _resolve())?.isWithinCommentBatchLimits(commentTexts) ?? false;

  @override
  Future<Uint8List?> readDecompressed(OfflineDanmakuIndexEntry entry) async =>
      (await _resolve())?.readDecompressed(entry);

  @override
  Future<OfflineDanmakuIndexEntry> writeCompressed({
    required DanmakuBindingKey episode,
    required String sourceId,
    required Uint8List rawBody,
    required DateTime archivedAt,
    int bodyVersion = 1,
    OfflineDanmakuBodyEncoding encoding = OfflineDanmakuBodyEncoding.gzip,
    DateTime? lastAccessedAt,
    DateTime? validatedAt,
    int commentCount = 0,
    String providerKey = '',
    String bindingFingerprint = '',
  }) async {
    final archive = await _resolve();
    if (archive == null) throw StateError('Archive unavailable');
    return archive.writeCompressed(
      episode: episode,
      sourceId: sourceId,
      rawBody: rawBody,
      archivedAt: archivedAt,
      bodyVersion: bodyVersion,
      encoding: encoding,
      lastAccessedAt: lastAccessedAt,
      validatedAt: validatedAt,
      commentCount: commentCount,
      providerKey: providerKey,
      bindingFingerprint: bindingFingerprint,
    );
  }

  @override
  Future<List<OfflineDanmakuIndexEntry>> list(DanmakuBindingKey episode) async {
    final archive = await _resolve();
    if (archive == null) return const <OfflineDanmakuIndexEntry>[];
    return archive.list(episode);
  }

  @override
  Future<List<OfflineDanmakuIndexEntry>> listAllEntries() async {
    final archive = await _resolve();
    if (archive == null) return const <OfflineDanmakuIndexEntry>[];
    return archive.listAllEntries();
  }

  @override
  Future<void> write(
    OfflineDanmakuIndexEntry entry,
    Uint8List body,
  ) async {
    await (await _resolve())?.write(entry, body);
  }

  @override
  Future<Uint8List?> read(OfflineDanmakuIndexEntry entry) async {
    final archive = await _resolve();
    if (archive == null) return null;
    return archive.read(entry);
  }

  @override
  Future<void> remove(DanmakuBindingKey episode, String sourceId) async {
    await (await _resolve())?.remove(episode, sourceId);
  }

  @override
  Future<OfflineDanmakuArchiveStats> stats({
    int maxBytes = kDefaultOfflineArchiveMaxBytes,
  }) async {
    final archive = await _resolve();
    if (archive == null) {
      return OfflineDanmakuArchiveStats(
        uniqueBodyCount: 0,
        indexEntryCount: 0,
        uniquePhysicalBytes: 0,
        totalCommentCount: 0,
        maxBytes: maxBytes,
      );
    }
    return archive.stats(maxBytes: maxBytes);
  }

  @override
  Future<void> touch(
    Iterable<({DanmakuBindingKey episode, String sourceId})> targets,
    DateTime accessedAt,
  ) async {
    await (await _resolve())?.touch(targets, accessedAt);
  }

  @override
  Future<int> evictToLimit({
    required int maxBytes,
    Set<String> protectedSha256 = const <String>{},
    double targetFillRatio = 0.90,
  }) async {
    final archive = await _resolve();
    if (archive == null) return 0;
    return archive.evictToLimit(
      maxBytes: maxBytes,
      protectedSha256: protectedSha256,
      targetFillRatio: targetFillRatio,
    );
  }

  @override
  Future<void> clearAll({
    Set<String> protectedSha256 = const <String>{},
  }) async {
    await (await _resolve())?.clearAll(protectedSha256: protectedSha256);
  }
}
