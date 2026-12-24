import '../quality/windows_proxy_resolver.dart' show WindowsProxyResolver, ResolvedProxy, DiagnosticProxyMode;

export '../app/app_settings_store.dart' show AppSettingsStore;
export '../app/app_version.dart' show kAppVersion, kAppReleaseChannel;
export '../app/appearance_store.dart' show AppearanceStore;
export '../app/shortcut_coordinator.dart' show ShortcutCoordinator, resolveShortcutUsbHidUsage;
export '../quality/network_settings.dart'
    show VelaNetworkSettings, VelaNetworkSettingsStore, VelaProxyMode, StreamSourceNetworkRoute, StreamRuleProxyMode;
export '../quality/windows_proxy_resolver.dart' show DiagnosticProxyMode;
export '../startup/issue_feedback_helper.dart' show IssueFeedbackHelper;
export '../startup/startup_env_probe.dart'
    show StartupStatus, StartupEnvironmentSnapshot, StartupDiagnosticsSummary, StartupEnvironmentProbe, StartupCopy;
export '../startup/startup_timing.dart' show StartupTimingRecorder;
export 'vela_profile_backup_service.dart'
    show VelaProfileBackupService, VelaProfileTransferResult, VelaProfileExportInspection;
export 'versioned_file_store.dart' show VersionedFileStore;
export 'vela_data_dir.dart' show VelaDataDir;
export 'vela_runtime_config.dart' show VelaRuntimeConfig;
export '../startup/session_events.dart' show SessionEvents, GpuIncident, NetworkStage;
export '../startup/local_startup_service.dart' show LocalStartupService, StartupBatchScheduler;
export '../startup/startup_env_cache_store.dart' show StartupEnvCacheStore;
export '../startup/dropped_folder_scanner.dart' show maxLocalDropVideos, compareLocalDropPaths, expandDroppedPaths, localQueuePathKey;
export '../platform/win32_wake_lock.dart' show Win32WakeLock;
export '../platform/win32_system_events.dart'
    show SystemPlaybackEventProbe, SystemImageClipboard, SystemFolderOpener,
        Win32SystemPlaybackEventProbe, Win32SystemImageClipboard, Win32SystemFolderOpener;

/// Only the display endpoint and status leave the resolver. Keep the native
/// resolver injection opaque for callers supplying a registry test double.
typedef NetworkProxyStatus = ({
  bool hasError, bool hasPac, bool isDirect, String? endpoint, DiagnosticProxyMode diagnosticMode,
});

final class NetworkProxyReader {
  NetworkProxyReader({Object? resolver}) : _source = (resolver as WindowsProxyResolver?) ?? WindowsProxyResolver();

  final WindowsProxyResolver _source;
  late final read = _project(_source.resolveFromSettings);

  // Infer the settings type from the existing resolver without another host import.
  static Future<NetworkProxyStatus> Function(T) _project<T>(Future<ResolvedProxy> Function(T) resolve) =>
      (settings) async => _status(await resolve(settings));
}

NetworkProxyStatus _status(ResolvedProxy value) {
  final uri = value.proxyUri;
  return (
    hasError: value.hasError,
    hasPac: value.pacUrl != null,
    isDirect: value.isDirect,
    endpoint: uri == null ? null : uri.hasPort ? '${uri.host}:${uri.port}' : uri.host,
    diagnosticMode: value.diagnosticMode,
  );
}
