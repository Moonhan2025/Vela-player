import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import '../danmaku/danmu_api_sidecar_client.dart';
import '../danmaku/danmaku_binding_store.dart';
import '../danmaku/danmaku_block_rule_store.dart';
import '../danmaku/vela_danmaku_pipeline.dart';
import '../media/bangumi_search_client.dart';
import '../media/local_file_media_source_provider.dart';
import '../media/recent_thumb_cache.dart';
import '../playback/libmpv_plan_b_player_backend.dart';
import '../playback/win32_plan_b_surface_host.dart';
import '../quality/animejanai_quality_engine.dart';
import '../quality/enhancement_installer_service.dart';
import '../quality/enhancement_service.dart';
import '../quality/managed_runtime_store.dart';
import '../storage/credentials/win32_dpapi_credential_store.dart';
import 'app_settings_store.dart';
import 'desktop_library.dart';

/// Assembles one shared production dependency graph per desktop player.
abstract final class DesktopPlayerFactory {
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
    final backend = LibmpvPlanBPlayerBackend(
      surfaceHost: surfaceHost,
      mpvLogFile: config.mpvLogFile,
    );
    final quality = AnimeJaNaiQualityEngine(backend: backend);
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
      sidecarClient: DanmuApiSidecarClient(
        baseEndpoint: config.danmuApiEndpoint,
        launcherPath: config.danmuApiLauncherPath,
        serverEndpoints: config.danmuServers,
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
