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
import 'managed_runtime_store.dart';
import 'seven_zip_extractor.dart';
import 'windows_proxy_resolver.dart';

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
    this.readActiveSource,
    this.readByorBound,
    this.readProxyOverride,
    this.onInstallActivated,
    this.onBeforeUninstall,
  }) : store = store ?? ManagedRuntimeStore(),
       manifest = manifest ?? EnhancementManifest.official,
       extractor = extractor ?? SevenZipArchiveExtractor(),
       diskSpaceProbe = diskSpaceProbe ?? const WindowsDiskSpaceProbe(),
       proxyResolver = proxyResolver ?? WindowsProxyResolver(),
       // ignore: prefer_initializing_formals
       _managedRootDisplayOverride = managedRootDisplayOverride {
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

  /// Optional hooks supplied by [VelaPlayerController] / [VelaEnhancementService].
  final EnhancementRuntimeSource Function()? readActiveSource;
  final bool Function()? readByorBound;
  final String Function()? readProxyOverride;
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
  bool _initialized = false;
  bool _disposed = false;
  int _installCounter = 0;
  DiagnosticProxyMode _lastProxyMode = DiagnosticProxyMode.direct;

  DiagnosticProxyMode get lastResolvedProxyMode => _lastProxyMode;

  String get managedRootDisplay =>
      _managedRootDisplayOverride ??
      '${VelaDataDir.current().displayPath}\\enhancement_runtime';

  Future<void> initialize() async {
    if (_disposed) return;
    await store.load();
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
    final activePath = store.activeReleasePath;

    var baseFilesVerified = false;
    var rifeFileVerified = false;
    if (activePath != null) {
      final inspection = await inspectEnhancementRuntime(activePath);
      baseFilesVerified =
          inspection.error == null &&
          inspection.ajiDllPresent &&
          inspection.nvinferPresent &&
          inspection.confPresent &&
          inspection.upscaleModelPresent;
      rifeFileVerified = inspection.rife426ModelPresent;
    }

    final kind = EnhancementDownloadPolicy.evaluateManagedState(
      index: store.index,
      manifest: manifest,
      baseFilesVerified: baseFilesVerified,
      rifeFileVerified: rifeFileVerified,
    );

    final snapshot = ManagedRuntimeSnapshot(
      kind: kind,
      activeSource: readActiveSource?.call() ?? EnhancementRuntimeSource.none,
      installedBundleVersion: active?.bundleVersion ?? '',
      targetBundleVersion: manifest.upstreamVersion,
      installedComponentIds:
          active?.componentIds ?? const <String>[],
      hasBase: (active?.hasBase ?? false) && baseFilesVerified,
      hasRife: (active?.hasRife ?? false) && rifeFileVerified,
      hasPendingCleanup: store.index.pendingCleanupIds.isNotEmpty,
      managedRootDisplay: managedRootDisplay,
      byorBound: readByorBound?.call() ?? false,
      proxyOverride: (readProxyOverride?.call() ?? '').trim(),
      extractorAvailable: probedExtractor.available,
      extractorLabel: probedExtractor.sourceLabel,
      lastMessage: lastMessage,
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
    if (_disposed || downloadState.value.isRunning) return;
    await _ensureInitialized();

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
      EnhancementDownloadErrorCode errorCode = EnhancementDownloadErrorCode.none,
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
      // Validate manifest completeness.
      if (components.length != expectedCount ||
          components.any(
            (c) =>
                !c.isVerified ||
                !c.hasDownloadUrl ||
                c.sizeBytes == null ||
                c.sizeBytes! <= 0 ||
                c.sha256 == null ||
                c.sha256!.trim().length != 64,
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

      // Resolve 3-tier proxy.
      final proxy = await proxyResolver.resolve(
        proxyOverride: readProxyOverride?.call() ?? '',
      );
      _lastProxyMode = proxy.diagnosticMode;
      proxyDisplay = proxy.displayLabel;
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

        final archivePath = await downloader.downloadComponent(
          component,
          proxy: proxy,
          cancelToken: token,
          onProgress: ({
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

        downloadedArchives[component.id] = archivePath;
        componentStates[component.id] = EnhancementComponentProgress(
          componentId: component.id,
          fileName: component.fileName,
          phase: EnhancementDownloadPhase.completed,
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

      final inspection = await inspectEnhancementRuntime(stagingDir);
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
      await stagingDirectory.rename(releaseDir);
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

      // Delete consumed cache files immediately so disk isn't double-occupied.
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

      final onActivated = onInstallActivated;
      if (onActivated != null) {
        await onActivated();
      }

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
          errorMessage: error.message,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          proxyDisplay: proxyDisplay,
        );
      } else {
        emitState(
          phase: EnhancementDownloadPhase.failed,
          errorCode: error.errorCode,
          errorMessage: error.message,
          requiredDiskBytes: requiredDiskBytes,
          availableDiskBytes: availableDiskBytes,
          proxyDisplay: proxyDisplay,
        );
        await refreshState(lastMessage: error.message);
      }
    } catch (error) {
      if (stagingDir != null) {
        await store.tryDeleteDirectory(Directory(stagingDir));
      }
      emitState(
        phase: EnhancementDownloadPhase.failed,
        errorCode: EnhancementDownloadErrorCode.unknown,
        errorMessage: '安装增强运行时失败: $error',
        requiredDiskBytes: requiredDiskBytes,
        availableDiskBytes: availableDiskBytes,
        proxyDisplay: proxyDisplay,
      );
      await refreshState(lastMessage: '安装增强运行时失败: $error');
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
    final ajiRuntimeFile = File(
      p.join(inferenceDir.path, 'aji-runtime.json'),
    );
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
      const JsonEncoder.withIndent('  ').convert(<String, Object?>{
        'format': 1,
      }),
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
    final normalized = stripPrefix.replaceAll('\\', '/').replaceAll(
      RegExp(r'^/+|/+$'),
      '',
    );
    if (normalized.isEmpty ||
        !EnhancementDownloadPolicy.isSafeArchiveRelativePath(normalized)) {
      return;
    }
    final wrapper = Directory(p.joinAll(<String>[destDir.path, ...normalized.split('/')]));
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
