import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../config/vela_data_dir.dart';
import 'disk_space_probe.dart';
import 'enhancement_downloader.dart';
import 'enhancement_runtime_inspector.dart';
import 'enhancement_service.dart'
    show EnhancementDirectoryPicker, pickEnhancementRuntimeDirectory;
import 'managed_runtime_store.dart';
import 'network_settings.dart';
import 'seven_zip_extractor.dart';
import 'windows_proxy_resolver.dart';

/// Writability probe seam for unit-testing permission rejections on Windows.
typedef DirectoryWritableProbe = Future<bool> Function(String directoryPath);

/// Directory rename seam for unit-testing transient Windows sharing failures.
typedef DirectoryRenameFn = Future<void> Function(
  Directory source,
  String destination,
);

/// Structured outcome from changing, resetting, or cleaning a managed root.
@immutable
class ManagedRootChangeResult {
  const ManagedRootChangeResult({
    required this.changed,
    this.cancelled = false,
    this.resolvedRootPath = '',
    this.reusedExistingInstall = false,
    this.previousRootHasInstalled = false,
    this.message = '',
    this.rejection = ManagedRuntimePathRejection.none,
  });

  final bool changed;
  final bool cancelled;
  final String resolvedRootPath;
  final bool reusedExistingInstall;
  final bool previousRootHasInstalled;
  final String message;
  final ManagedRuntimePathRejection rejection;
}

/// Orchestrates official AnimeJaNai runtime download, verification, Scheme 1A
/// 7z extraction, layout normalization, versioned atomic activation, incremental
/// RIFE add-on cloning, cache cleanup, and uninstall.
///
/// Updates [downloadState] and [runtimeState] exclusively through standalone
/// [ValueNotifier] instances so the playback stage never rebuilds on progress.
class EnhancementInstallerService {
  EnhancementInstallerService({
    ManagedRuntimeStore? store,
    EnhancementManifest? manifest,
    EnhancementDownloader? downloader,
    ArchiveExtractor? extractor,
    DiskSpaceProbe? diskSpaceProbe,
    WindowsProxyResolver? proxyResolver,
    String? managedRootDisplayOverride,
    String? defaultRootDir,
    String? executableDir,
    EnhancementDirectoryPicker? directoryPicker,
    DirectoryWritableProbe? writableProbe,
    DirectoryRenameFn? renameDirectory,
    this.readActiveSource,
    this.readByorBound,
    this.readProxyOverride,
    this.readDownloadSource,
    this.readManagedRuntimeRoot,
    this.onManagedRuntimeRootChanged,
    this.onRootChangedRefresh,
    this.onInstallActivated,
    this.onBeforeUninstall,
  }) : store = store ?? ManagedRuntimeStore(),
       manifest = manifest ?? EnhancementManifest.official,
       extractor = extractor ?? SevenZipArchiveExtractor(),
       diskSpaceProbe = diskSpaceProbe ?? const WindowsDiskSpaceProbe(),
       proxyResolver = proxyResolver ?? WindowsProxyResolver(),
       // ignore: prefer_initializing_formals
       _managedRootDisplayOverride = managedRootDisplayOverride,
       _executableDir = executableDir ?? _defaultExecutableDir(),
       // ignore: prefer_initializing_formals
       _directoryPicker = directoryPicker,
       _writableProbe = writableProbe ?? _defaultWritableProbe,
       _renameDirectory = renameDirectory ?? _defaultRenameDirectory {
    _defaultRootDir = defaultRootDir ?? this.store.rootDir;
    this.downloader =
        downloader ?? EnhancementDownloader(cacheDir: this.store.cacheDir);
  }

  final ManagedRuntimeStore store;
  final EnhancementManifest manifest;
  late final EnhancementDownloader downloader;
  final ArchiveExtractor extractor;
  final DiskSpaceProbe diskSpaceProbe;
  final WindowsProxyResolver proxyResolver;
  final String? _managedRootDisplayOverride;
  late final String _defaultRootDir;
  final String _executableDir;
  final EnhancementDirectoryPicker? _directoryPicker;
  final DirectoryWritableProbe _writableProbe;
  final DirectoryRenameFn _renameDirectory;

  /// Optional hooks supplied by [VelaPlayerController] / [VelaEnhancementService].
  final EnhancementRuntimeSource Function()? readActiveSource;
  final bool Function()? readByorBound;
  final String Function()? readProxyOverride;
  final DownloadSourcePreferences Function()? readDownloadSource;
  final String Function()? readManagedRuntimeRoot;
  final Future<void> Function(String nextRoot)? onManagedRuntimeRootChanged;
  final Future<void> Function()? onRootChangedRefresh;
  final Future<void> Function()? onInstallActivated;
  final Future<void> Function()? onBeforeUninstall;

  final ValueNotifier<EnhancementDownloadTaskState> downloadState =
      ValueNotifier<EnhancementDownloadTaskState>(
        EnhancementDownloadTaskState.idle,
      );

  final ValueNotifier<ManagedRuntimeSnapshot> runtimeState =
      ValueNotifier<ManagedRuntimeSnapshot>(ManagedRuntimeSnapshot.initial);

  static const String canonicalTrtRelativePath =
      r'..\runtime\packs\trt-runtime\11.4.0.106-cuda13.4';

  DownloadCancelToken? _activeCancelToken;
  EnhancementInstallProfile? _lastProfile;
  String? _previousRootPendingUninstall;
  bool _initialized = false;
  bool _disposed = false;
  int _installCounter = 0;
  DiagnosticProxyMode _lastProxyMode = DiagnosticProxyMode.direct;

  DiagnosticProxyMode get lastResolvedProxyMode => _lastProxyMode;

  bool get _isCustomLocation {
    final configured = (readManagedRuntimeRoot?.call() ?? '').trim();
    if (configured.isNotEmpty) {
      return true;
    }
    return !ManagedRuntimePathPolicy.isSameDirectory(
      store.rootDir,
      _defaultRootDir,
    );
  }

  String get managedRootDisplay =>
      _managedRootDisplayOverride ??
      (_isCustomLocation
          ? store.rootDir
          : '${VelaDataDir.current().displayPath}\\enhancement_runtime');

  Future<void> initialize() async {
    if (_disposed) return;
    final configuredRoot = (readManagedRuntimeRoot?.call() ?? '').trim();
    if (configuredRoot.isNotEmpty &&
        !ManagedRuntimePathPolicy.isSameDirectory(
          store.rootDir,
          configuredRoot,
        )) {
      await store.rebindRootDir(configuredRoot);
    } else {
      await store.load();
    }
    downloader.updateCacheDir(store.cacheDir);
    await refreshState();
    _initialized = true;
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await initialize();
    }
  }

  /// Refreshes [runtimeState] from the store, active release inspection, and
  /// extractor availability.
  Future<ManagedRuntimeSnapshot> refreshState({String? lastMessage}) async {
    if (_disposed) return runtimeState.value;
    await store.load();

    final probedExtractor = await extractor.probe();
    final active = store.index.activeRelease;
    var baseFilesVerified = false;
    var rifeFileVerified = false;
    final inspection = await store.inspectActiveRelease();
    if (inspection != null) {
      baseFilesVerified =
          inspection.error == null &&
          inspection.ajiDllPresent &&
          inspection.nvinferPresent &&
          inspection.confPresent &&
          inspection.upscaleModelPresent;
      rifeFileVerified = inspection.rife426ModelPresent;
      if (inspection.defaultModelsDamaged) {
        lastMessage ??= '默认超分模型缺失或校验失败，请重新安装增强运行时';
      } else if (inspection.verifiedManagedPerformance == false) {
        lastMessage ??= '性能模型不可用，已暂用均衡模型。可重新安装增强运行时恢复性能模型';
      } else if (inspection.verifiedManagedBalanced == false) {
        lastMessage ??= '均衡模型不可用，已暂用性能模型。可重新安装增强运行时恢复均衡模型';
      }
    }

    final kind = EnhancementDownloadPolicy.evaluateManagedState(
      index: store.index,
      manifest: manifest,
      baseFilesVerified: baseFilesVerified,
      rifeFileVerified: rifeFileVerified,
    );

    final previousHasInstalled =
        _previousRootPendingUninstall != null &&
        !ManagedRuntimePathPolicy.isSameDirectory(
          _previousRootPendingUninstall!,
          store.rootDir,
        );

    final snapshot = ManagedRuntimeSnapshot(
      kind: kind,
      activeSource: readActiveSource?.call() ?? EnhancementRuntimeSource.none,
      installedBundleVersion: active?.bundleVersion ?? '',
      targetBundleVersion: manifest.upstreamVersion,
      installedComponentIds: active?.componentIds ?? const <String>[],
      hasBase: (active?.hasBase ?? false) && baseFilesVerified,
      hasRife: (active?.hasRife ?? false) && rifeFileVerified,
      hasPendingCleanup: store.index.pendingCleanupIds.isNotEmpty,
      managedRootDisplay: managedRootDisplay,
      byorBound: readByorBound?.call() ?? false,
      proxyOverride: (readProxyOverride?.call() ?? '').trim(),
      extractorAvailable: probedExtractor.available,
      extractorLabel: probedExtractor.sourceLabel,
      lastMessage: lastMessage,
      isCustomLocation: _isCustomLocation,
      previousLocationHasInstalled: previousHasInstalled,
    );

    if (!_disposed) {
      runtimeState.value = snapshot;
    }
    return snapshot;
  }

  /// Starts downloading & installing the base runtime or full (base + RIFE).
  /// If a non-empty intact `.part` exists from a prior paused/failed/cancelled
  /// attempt, the downloader resumes via HTTP `Range` automatically.
  Future<void> startInstall({required bool includeRife}) {
    final profile = includeRife
        ? EnhancementInstallProfile.fullWithRife
        : EnhancementInstallProfile.baseOnly;
    return _runInstall(profile);
  }

  /// Downloads & installs only the optional RIFE 4.26 add-on on top of the
  /// active base release (copying the active release into fresh staging so
  /// mapped DLLs in `releases/<oldId>` are never overwritten in place).
  Future<void> installRifeAddon() =>
      _runInstall(EnhancementInstallProfile.rifeAddonOnly);

  Future<void> pause() async {
    if (_disposed) return;
    final token = _activeCancelToken;
    if (token != null && downloadState.value.canPause) {
      token.pause();
    }
  }

  Future<void> resume() async {
    if (_disposed) return;
    final state = downloadState.value;
    if (state.isRunning) return;
    final profile = _lastProfile ?? state.profile;
    await _runInstall(profile);
  }

  Future<void> cancel() async {
    if (_disposed) return;
    final token = _activeCancelToken;
    if (token != null && downloadState.value.isRunning) {
      token.cancel();
      return;
    }
    if (downloadState.value.phase == EnhancementDownloadPhase.paused) {
      final current = downloadState.value;
      _publishTask(
        EnhancementDownloadTaskState(
          phase: EnhancementDownloadPhase.cancelled,
          profile: current.profile,
          components: current.components,
          activeComponentId: current.activeComponentId,
          receivedBytes: current.receivedBytes,
          totalBytes: current.totalBytes,
          speedBytesPerSec: 0,
          extractFraction: current.extractFraction,
          requiredDiskBytes: current.requiredDiskBytes,
          availableDiskBytes: current.availableDiskBytes,
          errorCode: EnhancementDownloadErrorCode.cancelled,
          errorMessage: '下载已取消',
          proxyDisplay: current.proxyDisplay,
        ),
      );
    }
  }

  Future<void> clearCache() async {
    if (_disposed || downloadState.value.isRunning) return;
    await _ensureInitialized();
    await store.clearCacheDirectory();
    if (!downloadState.value.isRunning) {
      _publishTask(EnhancementDownloadTaskState.idle);
    }
    await refreshState(lastMessage: '已清理下载缓存');
  }

  /// Opens the OS folder picker and changes the managed runtime directory.
  Future<ManagedRootChangeResult> pickAndChangeManagedRoot() async {
    if (_disposed) {
      return const ManagedRootChangeResult(changed: false, message: '安装服务已释放');
    }
    if (downloadState.value.isRunning || downloadState.value.canResume) {
      const msg = '下载或安装任务进行中，请先完成或取消后再更改保存位置。';
      await refreshState(lastMessage: msg);
      return const ManagedRootChangeResult(changed: false, message: msg);
    }
    final picker = _directoryPicker ?? pickEnhancementRuntimeDirectory;
    final picked = await picker();
    if (picked == null || picked.trim().isEmpty) {
      return const ManagedRootChangeResult(changed: false, cancelled: true);
    }
    return changeManagedRoot(picked);
  }

  /// Validates and switches the managed runtime save directory to
  /// [rawSelectedDir], enforcing install-dir protection, subdir isolation,
  /// anti-nesting, writability probing, and fail-open S0 transitions.
  Future<ManagedRootChangeResult> changeManagedRoot(
    String rawSelectedDir,
  ) async {
    if (_disposed) {
      return const ManagedRootChangeResult(changed: false, message: '安装服务已释放');
    }
    if (downloadState.value.isRunning || downloadState.value.canResume) {
      const msg = '下载或安装任务进行中，请先完成或取消后再更改保存位置。';
      await refreshState(lastMessage: msg);
      return const ManagedRootChangeResult(changed: false, message: msg);
    }

    final precheck = ManagedRuntimePathPolicy.resolveCustomRoot(
      rawSelectedDir: rawSelectedDir,
      executableDir: _executableDir,
      selectedDirAlreadyHasIndex: false,
      isWritable: true,
    );
    if (!precheck.isValid) {
      final msg = precheck.errorMessage ?? '所选目录无效';
      await refreshState(lastMessage: msg);
      return ManagedRootChangeResult(
        changed: false,
        rejection: precheck.rejection,
        message: msg,
      );
    }

    final selectedTrimmed = rawSelectedDir.trim();
    var hasIndex = false;
    try {
      hasIndex = await File(
        p.join(selectedTrimmed, ManagedRuntimePathPolicy.indexFileName),
      ).exists();
    } catch (_) {
      hasIndex = false;
    }

    var writable = await _writableProbe(selectedTrimmed);
    if (writable) {
      final candidate = ManagedRuntimePathPolicy.resolveCustomRoot(
        rawSelectedDir: rawSelectedDir,
        executableDir: _executableDir,
        selectedDirAlreadyHasIndex: hasIndex,
        isWritable: true,
      );
      if (candidate.isValid &&
          !ManagedRuntimePathPolicy.isSameDirectory(
            selectedTrimmed,
            candidate.resolvedRootPath,
          )) {
        try {
          if (await Directory(candidate.resolvedRootPath).exists()) {
            writable = await _writableProbe(candidate.resolvedRootPath);
          }
        } catch (_) {
          writable = false;
        }
      }
    }

    final resolution = ManagedRuntimePathPolicy.resolveCustomRoot(
      rawSelectedDir: rawSelectedDir,
      executableDir: _executableDir,
      selectedDirAlreadyHasIndex: hasIndex,
      isWritable: writable,
    );
    if (!resolution.isValid) {
      final msg = resolution.errorMessage ?? '所选目录不可用';
      await refreshState(lastMessage: msg);
      return ManagedRootChangeResult(
        changed: false,
        rejection: resolution.rejection,
        message: msg,
      );
    }

    final persistedValue =
        ManagedRuntimePathPolicy.isSameDirectory(
          resolution.resolvedRootPath,
          _defaultRootDir,
        )
        ? ''
        : resolution.resolvedRootPath;

    return _switchManagedRoot(
      targetRootPath: resolution.resolvedRootPath,
      persistedRootValue: persistedValue,
      reusedExistingDir: resolution.reusedExistingRoot,
    );
  }

  /// Resets the managed runtime save directory back to the default app data
  /// directory.
  Future<ManagedRootChangeResult> resetManagedRootToDefault() async {
    return _switchManagedRoot(
      targetRootPath: _defaultRootDir,
      persistedRootValue: '',
      reusedExistingDir: false,
    );
  }

  /// Cleans up Vela-managed runtime contents from the previous save directory
  /// after switching away from an installed directory.
  Future<ManagedRootChangeResult> uninstallPreviousManagedRoot() async {
    if (_disposed) {
      return const ManagedRootChangeResult(changed: false, message: '安装服务已释放');
    }
    if (downloadState.value.isRunning || downloadState.value.canResume) {
      const msg = '下载或安装任务进行中，请先完成或取消后再清理旧目录。';
      return const ManagedRootChangeResult(changed: false, message: msg);
    }
    final prevRoot = _previousRootPendingUninstall;
    if (prevRoot == null ||
        prevRoot.trim().isEmpty ||
        ManagedRuntimePathPolicy.isSameDirectory(prevRoot, store.rootDir)) {
      _previousRootPendingUninstall = null;
      await refreshState();
      return const ManagedRootChangeResult(
        changed: false,
        message: '没有需要清理的旧目录文件。',
      );
    }

    final lockedIds = await store.cleanManagedContentsAt(prevRoot);
    _previousRootPendingUninstall = null;
    final msg = lockedIds.isEmpty
        ? '已清理原保存位置中的官方组件文件'
        : '已清理原位置大部分文件，部分占用文件将在重启后释放';
    await refreshState(lastMessage: msg);
    return ManagedRootChangeResult(
      changed: true,
      resolvedRootPath: prevRoot,
      message: msg,
    );
  }

  Future<ManagedRootChangeResult> _switchManagedRoot({
    required String targetRootPath,
    required String persistedRootValue,
    required bool reusedExistingDir,
  }) async {
    if (_disposed) {
      return const ManagedRootChangeResult(changed: false, message: '安装服务已释放');
    }
    if (downloadState.value.isRunning || downloadState.value.canResume) {
      const msg = '下载或安装任务进行中，请先完成或取消后再更改保存位置。';
      await refreshState(lastMessage: msg);
      return const ManagedRootChangeResult(changed: false, message: msg);
    }
    await _ensureInitialized();
    if (downloadState.value.isRunning || downloadState.value.canResume) {
      const msg = '下载或安装任务进行中，请先完成或取消后再更改保存位置。';
      await refreshState(lastMessage: msg);
      return const ManagedRootChangeResult(changed: false, message: msg);
    }

    if (ManagedRuntimePathPolicy.isSameDirectory(
      store.rootDir,
      targetRootPath,
    )) {
      if (persistedRootValue.isEmpty &&
          (readManagedRuntimeRoot?.call() ?? '').trim().isNotEmpty) {
        await onManagedRuntimeRootChanged?.call('');
        await refreshState();
      }
      return ManagedRootChangeResult(
        changed: false,
        resolvedRootPath: store.rootDir,
        message: persistedRootValue.isEmpty ? '当前已使用默认保存位置。' : '当前已使用该保存位置。',
      );
    }

    final previousRoot = store.rootDir;
    final previousSource =
        readActiveSource?.call() ?? EnhancementRuntimeSource.none;
    final previousHadInstalled =
        runtimeState.value.isInstalled || store.index.activeRelease != null;

    if (previousSource == EnhancementRuntimeSource.managed) {
      final beforeUninstall = onBeforeUninstall;
      if (beforeUninstall != null) {
        await beforeUninstall();
      }
    }

    final onRootChanged = onManagedRuntimeRootChanged;
    if (onRootChanged != null) {
      await onRootChanged(persistedRootValue);
    }

    await store.rebindRootDir(targetRootPath);
    downloader.updateCacheDir(store.cacheDir);
    if (!downloadState.value.isRunning) {
      _publishTask(EnhancementDownloadTaskState.idle);
    }

    if (previousHadInstalled &&
        !ManagedRuntimePathPolicy.isSameDirectory(
          previousRoot,
          targetRootPath,
        )) {
      _previousRootPendingUninstall = previousRoot;
    } else if (_previousRootPendingUninstall != null &&
        ManagedRuntimePathPolicy.isSameDirectory(
          _previousRootPendingUninstall!,
          targetRootPath,
        )) {
      _previousRootPendingUninstall = null;
    }

    final snap = await refreshState();
    final reusedExistingInstall = snap.isInstalled;
    if (reusedExistingInstall) {
      if (previousSource != EnhancementRuntimeSource.byor) {
        final onActivated = onInstallActivated;
        if (onActivated != null) {
          await onActivated();
        }
      } else {
        final onRefresh = onRootChangedRefresh;
        if (onRefresh != null) {
          await onRefresh();
        }
      }
      final msg = reusedExistingDir
          ? '已切换至新目录并识别到现有官方组件，可直接启用'
          : '已切换保存位置并识别到现有官方组件，可直接启用';
      await refreshState(lastMessage: msg);
      return ManagedRootChangeResult(
        changed: true,
        resolvedRootPath: store.rootDir,
        reusedExistingInstall: true,
        previousRootHasInstalled:
            runtimeState.value.previousLocationHasInstalled,
        message: msg,
      );
    }

    final onRefresh = onRootChangedRefresh;
    if (onRefresh != null) {
      await onRefresh();
    }
    final msg = snap.kind == ManagedRuntimeStateKind.corrupted
        ? '已切换保存位置，但该目录内的官方组件不完整，请重新下载修复'
        : previousHadInstalled
        ? '已更改保存位置，请在新位置重新下载官方组件；原位置旧文件可按需清理'
        : '已更改保存位置，请在新位置下载官方组件';
    await refreshState(lastMessage: msg);
    return ManagedRootChangeResult(
      changed: true,
      resolvedRootPath: store.rootDir,
      reusedExistingInstall: false,
      previousRootHasInstalled: runtimeState.value.previousLocationHasInstalled,
      message: msg,
    );
  }

  static String _defaultExecutableDir() {
    try {
      return p.dirname(Platform.resolvedExecutable);
    } catch (_) {
      return '';
    }
  }

  static Future<bool> _defaultWritableProbe(String directoryPath) async {
    try {
      final dir = Directory(directoryPath);
      if (!await dir.exists()) {
        return false;
      }
      final probe = File(
        p.join(
          dir.path,
          '.vela_write_probe_${DateTime.now().microsecondsSinceEpoch}.tmp',
        ),
      );
      try {
        await probe.writeAsString('ok', flush: true);
        return true;
      } finally {
        try {
          if (await probe.exists()) {
            await probe.delete();
          }
        } catch (_) {}
      }
    } catch (_) {
      return false;
    }
  }

  /// Uninstalls all managed releases: switches `VelaEnhancementService` to S0
  /// first, clears `activeInstallId`, removes release dirs (recording locked
  /// Windows DLL dirs in `pendingCleanupIds`).
  Future<void> uninstall() async {
    if (_disposed) return;
    if (downloadState.value.isRunning ||
        downloadState.value.phase == EnhancementDownloadPhase.paused) {
      await cancel();
    }
    await _ensureInitialized();

    final beforeUninstall = onBeforeUninstall;
    if (beforeUninstall != null) {
      await beforeUninstall();
    }

    final lockedIds = await store.deleteAllReleasesAndStaging();
    await store.save(
      ManagedRuntimeIndex(
        schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
        activeInstallId: '',
        releases: const <ManagedRuntimeReleaseRecord>[],
        pendingCleanupIds: lockedIds,
      ),
    );
    await store.flush();

    _publishTask(EnhancementDownloadTaskState.idle);
    await refreshState(
      lastMessage: lockedIds.isEmpty
          ? '已卸载托管增强运行时'
          : '已卸载托管运行时，部分被占用的旧文件将在下次启动时清理',
    );
  }

  Future<void> _runInstall(EnhancementInstallProfile profile) async {
    if (_disposed ||
        _activeCancelToken != null ||
        downloadState.value.isRunning) {
      return;
    }
    // Freeze preferences for one run. Resume rechecks the allowed candidates
    // before the downloader decides whether a saved Range is still usable.
    final source =
        readDownloadSource?.call() ?? DownloadSourcePreferences.defaults;

    _lastProfile = profile;
    final token = DownloadCancelToken();
    _activeCancelToken = token;

    final components = EnhancementDownloadPolicy.selectComponents(
      manifest: manifest,
      profile: profile,
    );
    final expectedCount = switch (profile) {
      EnhancementInstallProfile.baseOnly => 2,
      EnhancementInstallProfile.fullWithRife => 3,
      EnhancementInstallProfile.rifeAddonOnly => 1,
    };

    var componentStates = <String, EnhancementComponentProgress>{
      for (final c in components)
        c.id: EnhancementComponentProgress(
          componentId: c.id,
          fileName: c.fileName,
          phase: EnhancementDownloadPhase.idle,
          totalBytes: c.sizeBytes ?? 0,
        ),
    };

    var totalBytes = 0;
    for (final c in components) {
      totalBytes += c.sizeBytes ?? 0;
    }

    void emitState({
      required EnhancementDownloadPhase phase,
      String? activeComponentId,
      int speedBytesPerSec = 0,
      double extractFraction = 0.0,
      int requiredDiskBytes = 0,
      int? availableDiskBytes,
      EnhancementDownloadErrorCode errorCode =
          EnhancementDownloadErrorCode.none,
      String? errorMessage,
      String proxyDisplay = '',
    }) {
      var receivedSum = 0;
      for (final c in components) {
        receivedSum += componentStates[c.id]?.receivedBytes ?? 0;
      }
      _publishTask(
        EnhancementDownloadTaskState(
          phase: phase,
          profile: profile,
          components: List<EnhancementComponentProgress>.unmodifiable(
            components.map((c) => componentStates[c.id]!),
          ),
          activeComponentId: activeComponentId,
          receivedBytes: receivedSum,
          totalBytes: totalBytes,
          speedBytesPerSec: speedBytesPerSec,
          extractFraction: extractFraction,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          errorCode: errorCode,
          errorMessage: errorMessage,
          proxyDisplay: proxyDisplay,
        ),
      );
    }

    String? stagingDir;
    var proxyDisplay = '';
    var requiredDiskBytes = 0;
    int? availableDiskBytes;

    try {
      emitState(phase: EnhancementDownloadPhase.preflightSpace);
      await _ensureInitialized();
      if (_disposed) return;
      if (token.isInterrupted) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.cancelled,
          '下载已取消',
        );
      }
      // Validate manifest completeness.
      if (components.length != expectedCount ||
          components.any(
            (c) =>
                !c.isVerified ||
                !c.hasDownloadUrl ||
                c.sizeBytes == null ||
                c.sizeBytes! <= 0 ||
                c.sha256 == null ||
                !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(c.sha256!.trim()),
          )) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.manifestIncomplete,
          '增强组件清单不完整或缺少校验信息',
        );
      }

      // For incremental RIFE add-on, an active base release must exist.
      final previousRecord = store.index.activeRelease;
      final previousReleasePath = store.activeReleasePath;
      if (profile == EnhancementInstallProfile.rifeAddonOnly &&
          (previousRecord == null ||
              previousReleasePath == null ||
              !previousRecord.hasBase ||
              !await Directory(previousReleasePath).exists())) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.layoutInvalid,
          '请先安装基础超分运行时后再安装 RIFE 4.26 扩展包',
        );
      }

      // Check 7zr extractor availability before starting large downloads.
      final probedExtractor = await extractor.probe();
      if (!probedExtractor.available) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.extractorMissing,
          probedExtractor.error ?? '未找到 7zr.exe 解压器',
        );
      }

      // Inherit unified network settings when no module-specific proxy is set.
      final moduleOverride = (readProxyOverride?.call() ?? '').trim();
      final proxy = moduleOverride.isNotEmpty
          ? await proxyResolver.resolve(
              mode: VelaProxyMode.custom,
              proxyOverride: moduleOverride,
            )
          : await proxyResolver.resolveFromSettings();
      _lastProxyMode = proxy.diagnosticMode;
      proxyDisplay = switch (proxy.diagnosticMode) {
        DiagnosticProxyMode.custom => '自定义代理',
        DiagnosticProxyMode.system => '系统代理',
        DiagnosticProxyMode.direct => '直连',
      };
      if (proxy.hasError) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.proxyError,
          proxy.validationError ?? '代理地址无效',
        );
      }

      // Disk space pre-flight.
      emitState(
        phase: EnhancementDownloadPhase.preflightSpace,
        proxyDisplay: proxyDisplay,
      );

      final existingParts = <String, int>{};
      for (final c in components) {
        final existing = await downloader.existingCachedBytes(c);
        existingParts[c.id] = existing;
        componentStates[c.id] = EnhancementComponentProgress(
          componentId: c.id,
          fileName: c.fileName,
          phase: EnhancementDownloadPhase.preflightSpace,
          receivedBytes: existing,
          totalBytes: c.sizeBytes ?? 0,
          resumed: existing > 0,
        );
      }

      final baseCopyBytes = profile == EnhancementInstallProfile.rifeAddonOnly
          ? await store.computeActiveReleaseBytes()
          : 0;

      requiredDiskBytes = EnhancementDownloadPolicy.estimateRequiredDiskBytes(
        components,
        existingPartBytes: existingParts,
        baseReleaseCopyBytes: baseCopyBytes,
      );
      availableDiskBytes = await diskSpaceProbe.queryAvailableBytes(
        store.rootDir,
      );

      if (availableDiskBytes != null &&
          availableDiskBytes < requiredDiskBytes) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.insufficientDiskSpace,
          '可用磁盘空间不足：需要 ${_formatMiB(requiredDiskBytes)}，当前可用 ${_formatMiB(availableDiskBytes)}',
        );
      }

      // Download & verify each component sequentially.
      final downloadedArchives = <String, String>{};
      for (final component in components) {
        if (token.isInterrupted) {
          throw EnhancementInstallerException(
            EnhancementDownloadErrorCode.cancelled,
            token.isPaused ? '下载已暂停' : '下载已取消',
            isPause: token.isPaused,
          );
        }

        DownloadHitSource? hit;
        final archivePath = await downloader.downloadComponent(
          component,
          candidateUris: DownloadMirrorRouter.buildCandidateUris(
            Uri.parse(component.downloadUrl.trim()),
            source,
          ),
          onSourceResolved: (value) => hit = value,
          proxy: proxy,
          cancelToken: token,
          onProgress:
              ({
                required int receivedBytes,
                required int totalBytes,
                required int speedBytesPerSec,
                required bool resumed,
              }) {
                componentStates[component.id] = EnhancementComponentProgress(
                  componentId: component.id,
                  fileName: component.fileName,
                  phase: EnhancementDownloadPhase.downloading,
                  receivedBytes: receivedBytes,
                  totalBytes: totalBytes,
                  resumed: resumed,
                );
                emitState(
                  phase: EnhancementDownloadPhase.downloading,
                  activeComponentId: component.id,
                  speedBytesPerSec: speedBytesPerSec,
                  requiredDiskBytes: requiredDiskBytes,
                  availableDiskBytes: availableDiskBytes,
                  proxyDisplay: proxyDisplay,
                );
              },
          onVerifying: () {
            componentStates[component.id] = EnhancementComponentProgress(
              componentId: component.id,
              fileName: component.fileName,
              phase: EnhancementDownloadPhase.verifying,
              receivedBytes: component.sizeBytes ?? 0,
              totalBytes: component.sizeBytes ?? 0,
              resumed: componentStates[component.id]?.resumed ?? false,
            );
            emitState(
              phase: EnhancementDownloadPhase.verifying,
              activeComponentId: component.id,
              requiredDiskBytes: requiredDiskBytes,
              availableDiskBytes: availableDiskBytes,
              proxyDisplay: proxyDisplay,
            );
          },
        );

        if (token.isInterrupted) {
          throw EnhancementInstallerException(
            EnhancementDownloadErrorCode.cancelled,
            token.isPaused ? '下载已暂停' : '下载已取消',
            isPause: token.isPaused,
          );
        }
        downloadedArchives[component.id] = archivePath;
        componentStates[component.id] = EnhancementComponentProgress(
          componentId: component.id,
          fileName: component.fileName,
          phase: EnhancementDownloadPhase.completed,
          source: hit,
          receivedBytes: component.sizeBytes ?? 0,
          totalBytes: component.sizeBytes ?? 0,
          resumed: componentStates[component.id]?.resumed ?? false,
        );
      }

      // Prepare fresh staging/<installId>/ directory.
      final installId = _nextInstallId();
      stagingDir = store.stagingDirFor(installId);
      final stagingDirectory = Directory(stagingDir);
      if (await stagingDirectory.exists()) {
        await stagingDirectory.delete(recursive: true);
      }
      await stagingDirectory.create(recursive: true);

      emitState(
        phase: EnhancementDownloadPhase.extracting,
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );

      // Incremental RIFE add-on: copy base release into fresh staging first.
      if (profile == EnhancementInstallProfile.rifeAddonOnly &&
          previousReleasePath != null) {
        await _copyDirectoryRecursive(
          Directory(previousReleasePath),
          stagingDirectory,
          token,
        );
      }

      // Validate (Zip-Slip / Symlink) and extract each archive.
      for (var i = 0; i < components.length; i++) {
        final component = components[i];
        final archivePath = downloadedArchives[component.id]!;
        final subdir = component.archiveLayout.targetSubdir.trim();
        if (subdir.isNotEmpty &&
            !EnhancementDownloadPolicy.isSafeArchiveRelativePath(subdir)) {
          throw EnhancementInstallerException(
            EnhancementDownloadErrorCode.unsafeArchivePath,
            '非法的目标解压子目录: $subdir',
          );
        }

        // Explicit Zip-Slip & symlink pre-check (also enforced by SevenZipArchiveExtractor).
        final entries = await extractor.listEntries(archivePath);
        for (final entry in entries) {
          if (entry.isLink ||
              !EnhancementDownloadPolicy.isSafeArchiveRelativePath(
                entry.path,
              )) {
            throw EnhancementInstallerException(
              EnhancementDownloadErrorCode.unsafeArchivePath,
              '检测到不安全的归档条目: ${entry.path}',
            );
          }
        }

        final destDir = subdir.isEmpty
            ? stagingDir
            : p.join(stagingDir, subdir);

        await extractor.extract(
          archivePath: archivePath,
          destinationDir: destDir,
          cancelToken: token,
          onProgress: (fraction) {
            final overallExtract =
                ((i + fraction.clamp(0.0, 1.0)) / components.length).clamp(
                  0.0,
                  1.0,
                );
            componentStates[component.id] = EnhancementComponentProgress(
              componentId: component.id,
              fileName: component.fileName,
              phase: EnhancementDownloadPhase.extracting,
              source: componentStates[component.id]?.source,
              receivedBytes: component.sizeBytes ?? 0,
              totalBytes: component.sizeBytes ?? 0,
              extractFraction: fraction.clamp(0.0, 1.0),
              resumed: componentStates[component.id]?.resumed ?? false,
            );
            emitState(
              phase: EnhancementDownloadPhase.extracting,
              activeComponentId: component.id,
              extractFraction: overallExtract,
              requiredDiskBytes: requiredDiskBytes,
              availableDiskBytes: availableDiskBytes,
              proxyDisplay: proxyDisplay,
            );
          },
        );

        final stripPrefix = component.archiveLayout.stripLeadingPrefix.trim();
        if (stripPrefix.isNotEmpty) {
          await _stripLeadingPrefix(Directory(destDir), stripPrefix);
        }

        componentStates[component.id] = EnhancementComponentProgress(
          componentId: component.id,
          fileName: component.fileName,
          phase: EnhancementDownloadPhase.completed,
          source: componentStates[component.id]?.source,
          receivedBytes: component.sizeBytes ?? 0,
          totalBytes: component.sizeBytes ?? 0,
          extractFraction: 1.0,
          resumed: componentStates[component.id]?.resumed ?? false,
        );
      }

      // Normalize canonical AnimeJaNai metadata inside staging/<installId>/.
      await _writeCanonicalManagedMetadata(stagingDir);

      // Post-unpack inspection.
      emitState(
        phase: EnhancementDownloadPhase.inspecting,
        extractFraction: 1.0,
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );

      final inspection = await inspectEnhancementRuntime(
        stagingDir,
        origin: EnhancementChainOrigin.managed,
        overlaySha256: profile == EnhancementInstallProfile.rifeAddonOnly
            ? previousRecord?.componentSha256s[EnhancementComponentIds.overlay]
            : manifest.componentById(EnhancementComponentIds.overlay)?.sha256,
        rifeSha256: profile == EnhancementInstallProfile.baseOnly
            ? null
            : manifest.componentById(EnhancementComponentIds.rife)?.sha256,
      );
      if (token.isInterrupted) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.cancelled,
          '安装已取消',
        );
      }
      // A new official base must contain both models. Adding RIFE to an
      // existing base can keep using its single verified upscale model.
      if (inspection.defaultModelsDamaged ||
          (profile != EnhancementInstallProfile.rifeAddonOnly &&
              inspection.rejectedUpscaleModels.isNotEmpty)) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.layoutInvalid,
          '默认超分模型缺失或校验失败，请重新安装增强运行时',
        );
      }
      final baseOk =
          inspection.error == null &&
          inspection.ajiDllPresent &&
          inspection.nvinferPresent &&
          inspection.confPresent &&
          inspection.upscaleModelPresent;
      final rifeOk =
          profile == EnhancementInstallProfile.baseOnly ||
          inspection.rife426ModelPresent;
      if (!baseOk || !rifeOk) {
        throw const EnhancementInstallerException(
          EnhancementDownloadErrorCode.layoutInvalid,
          '解压后的增强运行时目录缺少必要组件（aji.dll / nvinfer_11.dll / 模型或配置）',
        );
      }

      // Atomic activation: staging/<installId> -> releases/<installId>.
      emitState(
        phase: EnhancementDownloadPhase.activating,
        extractFraction: 1.0,
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );

      await Directory(store.releasesRootDir).create(recursive: true);
      final releaseDir = store.releaseDirFor(installId);
      await _activateStagingDirectory(stagingDirectory, releaseDir, token);
      stagingDir = null; // Ownership transferred to releases/<installId>.

      final mergedComponentIds = <String>[
        if (profile == EnhancementInstallProfile.rifeAddonOnly &&
            previousRecord != null)
          ...previousRecord.componentIds,
        for (final c in components)
          if (profile != EnhancementInstallProfile.rifeAddonOnly ||
              !(previousRecord?.componentIds.contains(c.id) ?? false))
            c.id,
      ];

      final mergedSha256s = <String, String>{
        if (profile == EnhancementInstallProfile.rifeAddonOnly &&
            previousRecord != null)
          ...previousRecord.componentSha256s,
        for (final c in components) c.id: c.sha256!.trim().toLowerCase(),
      };

      final newRecord = ManagedRuntimeReleaseRecord(
        installId: installId,
        bundleVersion: manifest.upstreamVersion,
        componentIds: List<String>.unmodifiable(mergedComponentIds),
        componentSha256s: Map<String, String>.unmodifiable(mergedSha256s),
        installedAtIso: DateTime.now().toUtc().toIso8601String(),
      );

      final previousIndex = store.index;
      final pending = <String>{
        ...previousIndex.pendingCleanupIds,
        if (previousRecord != null) previousRecord.installId,
      }..remove(installId);
      // Publish and notify before sweeping the old release. A full disk or
      // failed callback must leave the last working installation recoverable.
      try {
        if (token.isInterrupted) {
          throw const EnhancementInstallerException(
            EnhancementDownloadErrorCode.cancelled,
            '安装已取消',
          );
        }
        await store.publishActivation(
          ManagedRuntimeIndex(
            schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
            activeInstallId: installId,
            releases: [newRecord],
            pendingCleanupIds: pending.toList(),
          ),
        );
        await onInstallActivated?.call();
      } catch (_) {
        if (store.index.activeInstallId == installId) {
          await store.publishActivation(previousIndex);
        }
        await store.tryDeleteDirectory(Directory(releaseDir));
        rethrow;
      }

      // Delete consumed cache files only after durable activation.
      for (final component in components) {
        await _deleteFileQuietly(File(downloader.finalArchivePath(component)));
        await _deleteFileQuietly(File(downloader.partArchivePath(component)));
        await _deleteFileQuietly(File(downloader.metaPath(component)));
      }

      // Attempt to delete superseded release dirs; locked DLL dirs go to pendingCleanupIds.
      final pendingCleanupIds = await store.sweepSupersededReleases(
        keepInstallId: installId,
        existingPendingIds: store.index.pendingCleanupIds,
      );

      await store.save(
        ManagedRuntimeIndex(
          schemaVersion: ManagedRuntimeIndex.currentSchemaVersion,
          activeInstallId: installId,
          releases: <ManagedRuntimeReleaseRecord>[newRecord],
          pendingCleanupIds: pendingCleanupIds,
        ),
      );
      await store.flush();

      emitState(
        phase: EnhancementDownloadPhase.completed,
        extractFraction: 1.0,
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );
      await refreshState(
        lastMessage: pendingCleanupIds.isEmpty
            ? '托管增强运行时安装完成'
            : '托管增强运行时已更新，旧版本文件将在下次启动时清理',
      );
    } on EnhancementInstallerException catch (error) {
      if (stagingDir != null) {
        await store.tryDeleteDirectory(Directory(stagingDir));
      }
      final message = switch (error.errorCode) {
        EnhancementDownloadErrorCode.networkError => '网络连接失败',
        EnhancementDownloadErrorCode.proxyError => '代理配置无效',
        EnhancementDownloadErrorCode.timeout => '下载超时',
        _ => error.message,
      };
      if (error.isPause) {
        emitState(
          phase: EnhancementDownloadPhase.paused,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          proxyDisplay: proxyDisplay,
        );
      } else if (error.errorCode == EnhancementDownloadErrorCode.cancelled) {
        emitState(
          phase: EnhancementDownloadPhase.cancelled,
          errorCode: EnhancementDownloadErrorCode.cancelled,
          errorMessage: message,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          proxyDisplay: proxyDisplay,
        );
      } else {
        emitState(
          phase: EnhancementDownloadPhase.failed,
          errorCode: error.errorCode,
          errorMessage: message,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          proxyDisplay: proxyDisplay,
        );
        await refreshState(lastMessage: message);
      }
    } catch (error) {
      if (stagingDir != null) {
        await store.tryDeleteDirectory(Directory(stagingDir));
      }
      emitState(
        phase: EnhancementDownloadPhase.failed,
        errorCode: EnhancementDownloadErrorCode.unknown,
        errorMessage: '安装增强运行时失败（${error.runtimeType}）',
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );
      await refreshState(lastMessage: '安装增强运行时失败（${error.runtimeType}）');
    } finally {
      if (identical(_activeCancelToken, token)) {
        _activeCancelToken = null;
      }
    }
  }

  Future<void> _writeCanonicalManagedMetadata(String stagingRoot) async {
    final animejanaiDir = p.join(stagingRoot, 'animejanai');
    final confFile = File(p.join(animejanaiDir, 'animejanai.conf'));
    if (!await confFile.exists()) {
      await confFile.parent.create(recursive: true);
      await confFile.writeAsString(
        EnhancementDownloadPolicy.defaultManagedAnimeJaNaiConf(),
      );
    }

    final inferenceDir = Directory(p.join(animejanaiDir, 'inference'));
    await inferenceDir.create(recursive: true);
    final ajiRuntimeFile = File(p.join(inferenceDir.path, 'aji-runtime.json'));
    await ajiRuntimeFile.writeAsString(
      const JsonEncoder.withIndent('  ').convert(<String, Object?>{
        'format': 1,
        'trt': canonicalTrtRelativePath,
      }),
    );

    final runtimeDir = Directory(p.join(animejanaiDir, 'runtime'));
    await runtimeDir.create(recursive: true);
    final storeFile = File(p.join(runtimeDir.path, 'store.json'));
    await storeFile.writeAsString(
      const JsonEncoder.withIndent('  ')
          .convert(<String, Object?>{'format': 1}),
    );
  }

  static Future<void> _copyDirectoryRecursive(
    Directory source,
    Directory target,
    DownloadCancelToken cancelToken,
  ) async {
    await target.create(recursive: true);
    await for (final entity in source.list(followLinks: false)) {
      if (cancelToken.isInterrupted) {
        throw EnhancementInstallerException(
          EnhancementDownloadErrorCode.cancelled,
          cancelToken.isPaused ? '任务已暂停' : '任务已取消',
          isPause: cancelToken.isPaused,
        );
      }
      final base = p.basename(entity.path);
      final destPath = p.join(target.path, base);
      if (entity is Directory) {
        await _copyDirectoryRecursive(entity, Directory(destPath), cancelToken);
      } else if (entity is File) {
        await entity.copy(destPath);
      }
    }
  }

  static Future<void> _stripLeadingPrefix(
    Directory destDir,
    String stripPrefix,
  ) async {
    final normalized = stripPrefix
        .replaceAll('\\', '/')
        .replaceAll(RegExp(r'^/+|/+$'), '');
    if (normalized.isEmpty ||
        !EnhancementDownloadPolicy.isSafeArchiveRelativePath(normalized)) {
      return;
    }
    final wrapper = Directory(
      p.joinAll(<String>[destDir.path, ...normalized.split('/')]),
    );
    if (!await wrapper.exists()) {
      return;
    }
    await for (final entity in wrapper.list(followLinks: false)) {
      final targetPath = p.join(destDir.path, p.basename(entity.path));
      if (entity is File) {
        await entity.rename(targetPath);
      } else if (entity is Directory) {
        await _mergeMoveDirectory(entity, Directory(targetPath));
      }
    }
    await wrapper.delete(recursive: true);
  }

  static Future<void> _mergeMoveDirectory(
    Directory source,
    Directory target,
  ) async {
    if (!await target.exists()) {
      await source.rename(target.path);
      return;
    }
    await for (final entity in source.list(followLinks: false)) {
      final destPath = p.join(target.path, p.basename(entity.path));
      if (entity is File) {
        await entity.rename(destPath);
      } else if (entity is Directory) {
        await _mergeMoveDirectory(entity, Directory(destPath));
      }
    }
    await source.delete(recursive: true);
  }

  static Future<void> _defaultRenameDirectory(
    Directory source,
    String destination,
  ) async {
    await source.rename(destination);
  }

  static const int _stagingRenameMaxAttempts = 9;
  static const Duration _stagingRenameRetryDelay = Duration(milliseconds: 50);

  Future<void> _activateStagingDirectory(
    Directory stagingDirectory,
    String releaseDir,
    DownloadCancelToken token,
  ) async {
    final destination = Directory(releaseDir);
    for (var attempt = 1; attempt <= _stagingRenameMaxAttempts; attempt++) {
      _throwIfInterrupted(token);
      if (await destination.exists()) {
        throw FileSystemException(
          'Activation destination already exists',
          releaseDir,
        );
      }
      try {
        await _renameDirectory(stagingDirectory, releaseDir);
        return;
      } on FileSystemException catch (error) {
        _throwIfInterrupted(token);
        if (!_isRetryableStagingRename(error) ||
            attempt >= _stagingRenameMaxAttempts) {
          rethrow;
        }
        if (!await _waitForStagingRenameRetry(token)) {
          _throwIfInterrupted(token);
        }
      }
    }
  }

  static bool _isRetryableStagingRename(FileSystemException error) {
    if (!Platform.isWindows) return false;
    final code = error.osError?.errorCode;
    return code == 5 || code == 32 || code == 33;
  }

  static Future<bool> _waitForStagingRenameRetry(DownloadCancelToken token) {
    if (token.isInterrupted) return Future<bool>.value(false);
    final completer = Completer<bool>();
    void onInterrupted() {
      if (!completer.isCompleted) completer.complete(false);
    }

    token.addListener(onInterrupted);
    final timer = Timer(_stagingRenameRetryDelay, () {
      if (!completer.isCompleted) completer.complete(!token.isInterrupted);
    });
    return completer.future.whenComplete(() {
      timer.cancel();
      token.removeListener(onInterrupted);
    });
  }

  static void _throwIfInterrupted(DownloadCancelToken token) {
    if (!token.isInterrupted) return;
    throw EnhancementInstallerException(
      EnhancementDownloadErrorCode.cancelled,
      token.isPaused ? '下载已暂停' : '安装已取消',
      isPause: token.isPaused,
    );
  }

  String _nextInstallId() {
    _installCounter++;
    return 'rel-${DateTime.now().toUtc().millisecondsSinceEpoch}-$_installCounter';
  }

  void _publishTask(EnhancementDownloadTaskState next) {
    if (_disposed) return;
    downloadState.value = next;
  }

  static Future<void> _deleteFileQuietly(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }

  static String _formatMiB(int bytes) {
    final mib = bytes / (1024 * 1024);
    if (mib >= 1024) {
      return '${(mib / 1024).toStringAsFixed(2)} GB';
    }
    return '${mib.toStringAsFixed(1)} MB';
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeCancelToken?.cancel();
    downloadState.dispose();
    runtimeState.dispose();
  }
}
