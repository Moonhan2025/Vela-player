import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../config/download_source_config.dart';
import 'enhancement_manifest.dart';
import 'enhancement_preferences.dart';

/// Profile of managed components requested for download/installation.
enum EnhancementInstallProfile { baseOnly, fullWithRife, rifeAddonOnly }

/// Fine-grained phase of a managed enhancement download/install task.
enum EnhancementDownloadPhase {
  idle,
  preflightSpace,
  downloading,
  paused,
  verifying,
  extracting,
  inspecting,
  activating,
  completed,
  cancelled,
  failed,
}

/// Structured error code emitted by managed runtime download and extraction.
enum EnhancementDownloadErrorCode {
  none,
  manifestIncomplete,
  networkError,
  proxyError,
  timeout,
  insufficientDiskSpace,
  rangeMismatch,
  sizeMismatch,
  digestMismatch,
  extractorMissing,
  unsafeArchivePath,
  extractionFailed,
  layoutInvalid,
  fileLockedDeferred,
  cancelled,
  unknown,
}

/// Overall health and install state of the managed enhancement runtime.
enum ManagedRuntimeStateKind {
  notInstalled,
  installedBaseOnly,
  installedFull,
  updateAvailable,
  corrupted,
}

/// Per-component download and extraction progress snapshot.
@immutable
class EnhancementComponentProgress {
  const EnhancementComponentProgress({
    required this.componentId,
    required this.fileName,
    required this.phase,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.extractFraction = 0.0,
    this.resumed = false,
    this.source,
    this.errorCode = EnhancementDownloadErrorCode.none,
    this.errorMessage,
  });

  final String componentId;
  final String fileName;
  final EnhancementDownloadPhase phase;
  final int receivedBytes;
  final int totalBytes;
  final double extractFraction;
  final bool resumed;
  final DownloadHitSource? source;
  final EnhancementDownloadErrorCode errorCode;
  final String? errorMessage;

  double get downloadFraction {
    if (totalBytes <= 0) {
      return 0.0;
    }
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }
}

/// Immutable overall progress and state for a managed download/install task.
@immutable
class EnhancementDownloadTaskState {
  const EnhancementDownloadTaskState({
    this.phase = EnhancementDownloadPhase.idle,
    this.profile = EnhancementInstallProfile.baseOnly,
    this.components = const <EnhancementComponentProgress>[],
    this.activeComponentId,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.speedBytesPerSec = 0,
    this.route,
    this.extractFraction = 0.0,
    this.requiredDiskBytes = 0,
    this.availableDiskBytes,
    this.errorCode = EnhancementDownloadErrorCode.none,
    this.errorMessage,
    this.proxyDisplay = '',
  });

  static const EnhancementDownloadTaskState idle =
      EnhancementDownloadTaskState(phase: EnhancementDownloadPhase.idle);

  final EnhancementDownloadPhase phase;
  final EnhancementInstallProfile profile;
  final List<EnhancementComponentProgress> components;
  final String? activeComponentId;
  final int receivedBytes;
  final int totalBytes;
  final int speedBytesPerSec;
  final DownloadRouteNotice? route;
  final double extractFraction;
  final int requiredDiskBytes;
  final int? availableDiskBytes;
  final EnhancementDownloadErrorCode errorCode;
  final String? errorMessage;
  final String proxyDisplay;

  bool get isRunning =>
      phase == EnhancementDownloadPhase.preflightSpace ||
      phase == EnhancementDownloadPhase.downloading ||
      phase == EnhancementDownloadPhase.verifying ||
      phase == EnhancementDownloadPhase.extracting ||
      phase == EnhancementDownloadPhase.inspecting ||
      phase == EnhancementDownloadPhase.activating;

  bool get canPause => phase == EnhancementDownloadPhase.downloading;

  bool get canResume => phase == EnhancementDownloadPhase.paused;

  bool get canCancel => isRunning || phase == EnhancementDownloadPhase.paused;

  double get overallDownloadFraction {
    if (totalBytes <= 0) {
      return 0.0;
    }
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }
}

/// One materialized release slot recorded inside [ManagedRuntimeIndex].
@immutable
class ManagedRuntimeReleaseRecord {
  const ManagedRuntimeReleaseRecord({
    required this.installId,
    required this.bundleVersion,
    required this.componentIds,
    required this.componentSha256s,
    required this.installedAtIso,
  });

  final String installId;
  final String bundleVersion;
  final List<String> componentIds;
  final Map<String, String> componentSha256s;
  final String installedAtIso;

  bool get hasBase =>
      componentIds.contains(EnhancementComponentIds.overlay) &&
      componentIds.contains(EnhancementComponentIds.trtRuntime);

  bool get hasRife => componentIds.contains(EnhancementComponentIds.rife);

  Map<String, Object?> toJson() => <String, Object?>{
    'installId': installId,
    'bundleVersion': bundleVersion,
    'componentIds': componentIds,
    'componentSha256s': componentSha256s,
    'installedAtIso': installedAtIso,
  };

  static ManagedRuntimeReleaseRecord? fromJson(Object? raw) {
    if (raw is! Map) {
      return null;
    }

    final Object? rawInstallId = raw['installId'];
    if (rawInstallId is! String || rawInstallId.trim().isEmpty) {
      return null;
    }

    final Object? rawBundleVersion = raw['bundleVersion'];
    final Object? rawInstalledAtIso = raw['installedAtIso'];
    final Object? rawComponentIds = raw['componentIds'];
    final Object? rawSha256s = raw['componentSha256s'];

    final componentIds = <String>[];
    if (rawComponentIds is List) {
      for (final item in rawComponentIds) {
        if (item is String && item.trim().isNotEmpty) {
          componentIds.add(item.trim());
        }
      }
    }

    final componentSha256s = <String, String>{};
    if (rawSha256s is Map) {
      for (final entry in rawSha256s.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is String &&
            key.trim().isNotEmpty &&
            value is String &&
            value.trim().isNotEmpty) {
          componentSha256s[key.trim()] = value.trim();
        }
      }
    }

    return ManagedRuntimeReleaseRecord(
      installId: rawInstallId.trim(),
      bundleVersion:
          rawBundleVersion is String ? rawBundleVersion.trim() : '',
      componentIds: List<String>.unmodifiable(componentIds),
      componentSha256s: Map<String, String>.unmodifiable(componentSha256s),
      installedAtIso:
          rawInstalledAtIso is String ? rawInstalledAtIso.trim() : '',
    );
  }
}

/// Persisted index of managed enhancement releases and deferred cleanups.
@immutable
class ManagedRuntimeIndex {
  const ManagedRuntimeIndex({
    this.schemaVersion = currentSchemaVersion,
    this.activeInstallId = '',
    this.releases = const <ManagedRuntimeReleaseRecord>[],
    this.pendingCleanupIds = const <String>[],
  });

  static const int currentSchemaVersion = 1;

  static const ManagedRuntimeIndex empty = ManagedRuntimeIndex(
    schemaVersion: currentSchemaVersion,
  );

  final int schemaVersion;
  final String activeInstallId;
  final List<ManagedRuntimeReleaseRecord> releases;
  final List<String> pendingCleanupIds;

  ManagedRuntimeReleaseRecord? get activeRelease {
    final targetId = activeInstallId.trim();
    if (targetId.isEmpty) {
      return null;
    }
    for (final release in releases) {
      if (release.installId == targetId) {
        return release;
      }
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'activeInstallId': activeInstallId,
    'releases': releases
        .map((release) => release.toJson())
        .toList(growable: false),
    'pendingCleanupIds': pendingCleanupIds,
  };

  static ManagedRuntimeIndex fromJson(Object? raw) {
    if (raw is! Map) {
      return empty;
    }

    final Object? rawVersion = raw['schemaVersion'];
    final Object? rawActiveId = raw['activeInstallId'];
    final Object? rawReleases = raw['releases'];
    final Object? rawPending = raw['pendingCleanupIds'];

    final releases = <ManagedRuntimeReleaseRecord>[];
    if (rawReleases is List) {
      for (final item in rawReleases) {
        final parsed = ManagedRuntimeReleaseRecord.fromJson(item);
        if (parsed != null) {
          releases.add(parsed);
        }
      }
    }

    final pending = <String>[];
    if (rawPending is List) {
      for (final item in rawPending) {
        if (item is String && item.trim().isNotEmpty) {
          pending.add(item.trim());
        }
      }
    }

    return ManagedRuntimeIndex(
      schemaVersion:
          rawVersion is int ? rawVersion : currentSchemaVersion,
      activeInstallId: rawActiveId is String ? rawActiveId.trim() : '',
      releases: List<ManagedRuntimeReleaseRecord>.unmodifiable(releases),
      pendingCleanupIds: List<String>.unmodifiable(pending),
    );
  }
}

/// UI-facing snapshot of the managed runtime state and environment facts.
@immutable
class ManagedRuntimeSnapshot {
  const ManagedRuntimeSnapshot({
    this.kind = ManagedRuntimeStateKind.notInstalled,
    this.activeSource = EnhancementRuntimeSource.none,
    this.installedBundleVersion = '',
    this.targetBundleVersion = EnhancementManifest.upstreamVersion,
    this.installedComponentIds = const <String>[],
    this.hasBase = false,
    this.hasRife = false,
    this.hasPendingCleanup = false,
    this.managedRootDisplay = '',
    this.byorBound = false,
    this.proxyOverride = '',
    this.extractorAvailable = true,
    this.extractorLabel = '',
    this.lastMessage,
    this.isCustomLocation = false,
    this.previousLocationHasInstalled = false,
  });

  static const ManagedRuntimeSnapshot initial = ManagedRuntimeSnapshot(
    kind: ManagedRuntimeStateKind.notInstalled,
    activeSource: EnhancementRuntimeSource.none,
  );

  final ManagedRuntimeStateKind kind;
  final EnhancementRuntimeSource activeSource;
  final String installedBundleVersion;
  final String targetBundleVersion;
  final List<String> installedComponentIds;
  final bool hasBase;
  final bool hasRife;
  final bool hasPendingCleanup;
  final String managedRootDisplay;
  final bool byorBound;
  final String proxyOverride;
  final bool extractorAvailable;
  final String extractorLabel;
  final String? lastMessage;
  final bool isCustomLocation;
  final bool previousLocationHasInstalled;

  bool get isInstalled =>
      kind == ManagedRuntimeStateKind.installedBaseOnly ||
      kind == ManagedRuntimeStateKind.installedFull ||
      kind == ManagedRuntimeStateKind.updateAvailable;

  bool get canInstallRifeAddon =>
      (kind == ManagedRuntimeStateKind.installedBaseOnly ||
          (isInstalled && hasBase)) &&
      !hasRife;

  bool get hasUpdate {
    if (kind == ManagedRuntimeStateKind.updateAvailable) {
      return true;
    }
    if (!isInstalled) {
      return false;
    }
    final installed = installedBundleVersion.trim();
    final target = targetBundleVersion.trim();
    return installed.isNotEmpty && target.isNotEmpty && installed != target;
  }
}

/// Rejection reason when resolving a user-selected custom runtime directory.
enum ManagedRuntimePathRejection {
  none,
  emptyOrInvalid,
  insideInstallDir,
  notWritable,
}

/// Pure-Dart path validation & isolation result from [ManagedRuntimePathPolicy].
@immutable
final class ManagedRuntimePathResolution {
  const ManagedRuntimePathResolution({
    required this.isValid,
    this.resolvedRootPath = '',
    this.rejection = ManagedRuntimePathRejection.none,
    this.reusedExistingRoot = false,
    this.errorMessage,
  });

  final bool isValid;
  final String resolvedRootPath;
  final ManagedRuntimePathRejection rejection;
  final bool reusedExistingRoot;
  final String? errorMessage;
}

/// Pure-Dart path normalization, anti-deletion and anti-nesting guardrails.
abstract final class ManagedRuntimePathPolicy {
  static const String isolatedSubdirName = 'vela_enhancement_runtime';
  static const String indexFileName = 'managed_runtime.json';

  static final RegExp _drivePrefixRegex = RegExp(r'^[A-Za-z]:/');
  static final RegExp _illegalWindowsCharsRegex = RegExp(r'[<>"|?*]');

  /// Validates and isolates a user-selected directory for managed runtime storage.
  static ManagedRuntimePathResolution resolveCustomRoot({
    required String rawSelectedDir,
    required String executableDir,
    required bool selectedDirAlreadyHasIndex,
    bool isWritable = true,
  }) {
    final selected = _parseAbsolutePath(rawSelectedDir);
    if (selected == null) {
      return const ManagedRuntimePathResolution(
        isValid: false,
        rejection: ManagedRuntimePathRejection.emptyOrInvalid,
        errorMessage: '请选择有效的绝对目录路径。',
      );
    }

    final exec = _parseAbsolutePath(executableDir);
    if (exec != null && _isEqualOrSubdirectory(selected, exec)) {
      return const ManagedRuntimePathResolution(
        isValid: false,
        rejection: ManagedRuntimePathRejection.insideInstallDir,
        errorMessage: '不能将增强组件保存在程序安装目录或其子目录中。',
      );
    }

    if (!isWritable) {
      return const ManagedRuntimePathResolution(
        isValid: false,
        rejection: ManagedRuntimePathRejection.notWritable,
        errorMessage: '所选目录不可写，请检查目录权限或选择其他位置。',
      );
    }

    final lastSegment =
        selected.segments.isEmpty ? '' : selected.segments.last;
    final reuseExisting = selectedDirAlreadyHasIndex ||
        lastSegment.toLowerCase() == isolatedSubdirName;

    final String resolvedPath;
    if (reuseExisting) {
      resolvedPath = selected.normalized;
    } else {
      final sep = selected.isWindows ? r'\' : '/';
      resolvedPath = selected.normalized.endsWith(sep)
          ? '${selected.normalized}$isolatedSubdirName'
          : '${selected.normalized}$sep$isolatedSubdirName';
    }

    final resolvedParsed = _parseAbsolutePath(resolvedPath);
    if (resolvedParsed == null) {
      return const ManagedRuntimePathResolution(
        isValid: false,
        rejection: ManagedRuntimePathRejection.emptyOrInvalid,
        errorMessage: '无法解析目标目录路径。',
      );
    }
    if (exec != null && _isEqualOrSubdirectory(resolvedParsed, exec)) {
      return const ManagedRuntimePathResolution(
        isValid: false,
        rejection: ManagedRuntimePathRejection.insideInstallDir,
        errorMessage: '不能将增强组件保存在程序安装目录或其子目录中。',
      );
    }

    return ManagedRuntimePathResolution(
      isValid: true,
      resolvedRootPath: resolvedPath,
      rejection: ManagedRuntimePathRejection.none,
      reusedExistingRoot: reuseExisting,
    );
  }

  /// Returns `true` only when [a] and [b] normalize to the same directory.
  static bool isSameDirectory(String a, String b) {
    final parsedA = _parseAbsolutePath(a);
    final parsedB = _parseAbsolutePath(b);
    if (parsedA == null || parsedB == null) return false;
    if (parsedA.isWindows != parsedB.isWindows) return false;
    return parsedA.isWindows
        ? parsedA.normalized.toLowerCase() == parsedB.normalized.toLowerCase()
        : parsedA.normalized == parsedB.normalized;
  }

  static bool _isEqualOrSubdirectory(
    _ParsedAbsolutePath child,
    _ParsedAbsolutePath parent,
  ) {
    if (child.isWindows != parent.isWindows) return false;
    final childNorm =
        child.isWindows ? child.normalized.toLowerCase() : child.normalized;
    final parentNorm =
        parent.isWindows ? parent.normalized.toLowerCase() : parent.normalized;
    if (childNorm == parentNorm) return true;
    final sep = parent.isWindows ? r'\' : '/';
    final prefix = parentNorm.endsWith(sep) ? parentNorm : '$parentNorm$sep';
    return childNorm.startsWith(prefix);
  }

  static _ParsedAbsolutePath? _parseAbsolutePath(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return null;
    for (final code in trimmed.codeUnits) {
      if (code < 0x20) return null;
    }

    final slashPath = trimmed.replaceAll(r'\', '/');
    if (_illegalWindowsCharsRegex.hasMatch(slashPath)) {
      return null;
    }

    // Reject colons outside a drive prefix.
    final colonIndex = slashPath.indexOf(':');
    if (colonIndex >= 0) {
      if (colonIndex != 1 || !_drivePrefixRegex.hasMatch(slashPath)) {
        return null;
      }
      if (slashPath.indexOf(':', colonIndex + 1) >= 0) {
        return null;
      }
    }

    // 1. UNC path: `//server/share[/...]`
    if (slashPath.startsWith('//')) {
      final rest = slashPath.substring(2).split('/');
      final nonEmpty = rest.where((s) => s.isNotEmpty).toList();
      if (nonEmpty.length < 2) return null;
      final server = nonEmpty[0];
      final share = nonEmpty[1];
      if (server == '.' || server == '..' || share == '.' || share == '..') {
        return null;
      }
      final stack = _resolveSegments(nonEmpty.sublist(2));
      if (stack == null) return null;
      final tail = stack.isEmpty ? '' : '\\${stack.join(r'\')}';
      return _ParsedAbsolutePath(
        normalized: '\\\\$server\\$share$tail',
        segments: List<String>.unmodifiable(stack),
        isWindows: true,
      );
    }

    // 2. Windows drive path: `D:/...`
    if (_drivePrefixRegex.hasMatch(slashPath)) {
      final drive = slashPath[0].toUpperCase();
      final stack = _resolveSegments(slashPath.substring(3).split('/'));
      if (stack == null) return null;
      final normalized =
          stack.isEmpty ? '$drive:\\' : '$drive:\\${stack.join(r'\')}';
      return _ParsedAbsolutePath(
        normalized: normalized,
        segments: List<String>.unmodifiable(stack),
        isWindows: true,
      );
    }

    // 3. POSIX absolute path: `/...`
    if (slashPath.startsWith('/')) {
      final stack = _resolveSegments(slashPath.substring(1).split('/'));
      if (stack == null) return null;
      return _ParsedAbsolutePath(
        normalized: '/${stack.join('/')}',
        segments: List<String>.unmodifiable(stack),
        isWindows: false,
      );
    }

    return null;
  }

  static List<String>? _resolveSegments(List<String> rawSegments) {
    final stack = <String>[];
    for (final raw in rawSegments) {
      if (raw.isEmpty || raw == '.') continue;
      if (raw == '..') {
        if (stack.isEmpty) return null;
        stack.removeLast();
        continue;
      }
      stack.add(raw);
    }
    return stack;
  }
}

final class _ParsedAbsolutePath {
  const _ParsedAbsolutePath({
    required this.normalized,
    required this.segments,
    required this.isWindows,
  });

  final String normalized;
  final List<String> segments;
  final bool isWindows;
}

/// Pure domain policy helpers for managed runtime download, validation and
/// canonical MIT default configuration generation.
abstract final class EnhancementDownloadPolicy {
  static const int extractionMultiplier = 4;
  static const int safetyMarginBytes = 512 * 1024 * 1024;

  static const Set<String> _windowsReservedNames = <String>{
    'CON',
    'PRN',
    'AUX',
    'NUL',
    'COM1',
    'COM2',
    'COM3',
    'COM4',
    'COM5',
    'COM6',
    'COM7',
    'COM8',
    'COM9',
    'LPT1',
    'LPT2',
    'LPT3',
    'LPT4',
    'LPT5',
    'LPT6',
    'LPT7',
    'LPT8',
    'LPT9',
  };

  /// Selects the ordered manifest components needed for [profile].
  static List<EnhancementComponent> selectComponents({
    required EnhancementManifest manifest,
    required EnhancementInstallProfile profile,
  }) {
    final ids = switch (profile) {
      EnhancementInstallProfile.baseOnly => const <String>[
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
      ],
      EnhancementInstallProfile.fullWithRife => const <String>[
        EnhancementComponentIds.overlay,
        EnhancementComponentIds.trtRuntime,
        EnhancementComponentIds.rife,
      ],
      EnhancementInstallProfile.rifeAddonOnly => const <String>[
        EnhancementComponentIds.rife,
      ],
    };

    final selected = <EnhancementComponent>[];
    for (final id in ids) {
      final component = manifest.componentById(id);
      if (component != null) {
        selected.add(component);
      }
    }
    return List<EnhancementComponent>.unmodifiable(selected);
  }

  /// Estimates required free bytes for downloading and unpacking [components].
  static int estimateRequiredDiskBytes(
    List<EnhancementComponent> components, {
    Map<String, int> existingPartBytes = const <String, int>{},
    int baseReleaseCopyBytes = 0,
  }) {
    var total = math.max(0, baseReleaseCopyBytes) + safetyMarginBytes;
    for (final component in components) {
      final archiveBytes = math.max(0, component.sizeBytes ?? 0);
      final existingPart = math.max(0, existingPartBytes[component.id] ?? 0);
      final remainingDownload = math.max(0, archiveBytes - existingPart);

      final installedBytes = component.installedBytes;
      final unpackedBytes = (installedBytes != null && installedBytes > 0)
          ? installedBytes
          : archiveBytes * extractionMultiplier;

      total += remainingDownload + unpackedBytes;
    }
    return math.max(0, total);
  }

  /// Validates that an archive entry path is strictly relative and safe on
  /// Windows (rejects traversal, drive prefixes, UNC paths, NUL bytes, and
  /// Windows reserved device names).
  static bool isSafeArchiveRelativePath(String rawPath) {
    if (rawPath.trim().isEmpty || rawPath.contains('\x00')) {
      return false;
    }

    final normalized = rawPath.replaceAll('\\', '/');
    if (normalized.startsWith('/')) {
      return false;
    }
    if (RegExp(r'^[A-Za-z]:').hasMatch(normalized)) {
      return false;
    }

    final trimmedTrailing = normalized.endsWith('/')
        ? normalized.substring(0, normalized.length - 1)
        : normalized;
    if (trimmedTrailing.isEmpty) {
      return false;
    }

    final segments = trimmedTrailing.split('/');
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        return false;
      }
      final dotIndex = segment.indexOf('.');
      final stem = (dotIndex >= 0 ? segment.substring(0, dotIndex) : segment)
          .trimRight()
          .toUpperCase();
      if (_windowsReservedNames.contains(stem)) {
        return false;
      }
    }

    return true;
  }

  /// Evaluates the managed runtime install state from persisted [index], target
  /// [manifest], and verified on-disk file checks.
  static ManagedRuntimeStateKind evaluateManagedState({
    required ManagedRuntimeIndex index,
    required EnhancementManifest manifest,
    required bool baseFilesVerified,
    required bool rifeFileVerified,
  }) {
    if (index.activeInstallId.trim().isEmpty) {
      return ManagedRuntimeStateKind.notInstalled;
    }

    final active = index.activeRelease;
    if (active == null || !active.hasBase || !baseFilesVerified) {
      return ManagedRuntimeStateKind.corrupted;
    }
    if (active.hasRife && !rifeFileVerified) {
      return ManagedRuntimeStateKind.corrupted;
    }

    if (active.bundleVersion.trim() != manifest.upstreamVersion.trim()) {
      return ManagedRuntimeStateKind.updateAvailable;
    }

    for (final componentId in active.componentIds) {
      final recordedSha = active.componentSha256s[componentId];
      final targetSha = manifest.componentById(componentId)?.sha256;
      if (recordedSha != null &&
          recordedSha.trim().isNotEmpty &&
          targetSha != null &&
          targetSha.trim().isNotEmpty &&
          recordedSha.trim().toLowerCase() != targetSha.trim().toLowerCase()) {
        return ManagedRuntimeStateKind.updateAvailable;
      }
    }

    return active.hasRife
        ? ManagedRuntimeStateKind.installedFull
        : ManagedRuntimeStateKind.installedBaseOnly;
  }

  /// Upstream-verified upscale model id (AnimeJaNai 3.12.5).
  ///
  /// The runtime resolves `chain_<n>_model_<m>_name` against `<model-dir>`, so
  /// the bare identifier is correct and a `.onnx` suffix makes the chain fail
  /// to load on the real BYOR layout.
  static const performanceModelName =
      '2x_AnimeJaNai_HD_V3.1_Performance_SPANF3_b5f48_unshuffle_fp16';
  static const balancedModelName =
      '2x_AnimeJaNai_HD_V3.1_Balanced_SPANF3_b8f64_unshuffle_fp16';

  // Historical identifiers used to verify the P and B assets, respectively.
  static String get defaultUpscaleModelName => performanceModelName;
  static const previousUpscaleModelName = balancedModelName;

  /// Resolve only Vela's shipped P/B, P/P and B/B templates. Keep explicit
  /// chains, line endings and global options intact in the runtime copy.
  /// Callers with the legacy single-model flag select only that model.
  static String resolveManagedDefaults(
    String source, {
    required bool performance,
    bool? balanced,
  }) {
    final hasBalanced = balanced ?? !performance;
    if (!performance && !hasBalanced) return source;

    String usePerformance(String text) => text
        .replaceAll('V3.1 Balanced', 'V3.1 Performance')
        .replaceAll(balancedModelName, performanceModelName);
    String useBalanced(String text) => text
        .replaceAll('V3.1 Performance', 'V3.1 Balanced')
        .replaceAll(performanceModelName, balancedModelName);

    final canonical = defaultManagedAnimeJaNaiConf().trim();
    final normalized = source.replaceAll('\r\n', '\n').trim().replaceFirst(
      'reuse_held_frames=yes', 'reuse_held_frames=no',
    );
    if (normalized != canonical &&
        normalized != usePerformance(canonical) &&
        normalized != useBalanced(canonical)) {
      return source;
    }
    if (!hasBalanced) return usePerformance(source);
    if (!performance) return useBalanced(source);

    final split = source.indexOf('[slot_2]');
    return usePerformance(source.substring(0, split)) +
        useBalanced(source.substring(split));
  }

  /// RIFE model selector understood by AnimeJaNai 3.12.5 (numeric, not a file).
  static const String _rifeModelSelector = '426';

  /// Generates the canonical MIT-licensed default `animejanai.conf` aligned
  /// with the verified upstream AnimeJaNai 3.12.5 syntax (the shape of a real
  /// BYOR `animejanai.conf` that runs S1 at ~47.6 fps on 4K output) and with
  /// `AnimeJaNaiQualityEngine.parseAnimeJaNaiConf` /
  /// `EnhancementPresetResolver.resolveSlot`.
  /// A live RIFE-to-upscale transition can invalidate held-frame comparisons.
  /// Avoid the native frame-diff path in this mixed three-slot profile.
  static String defaultManagedAnimeJaNaiConf() {
    return '''[global]
config_version=3
backend=${EnhancementNativeFirst.backend}
native=${EnhancementNativeFirst.native}
backend_auto_fallback=${EnhancementNativeFirst.backendAutoFallback}
logging=yes
reuse_held_frames=no

[slot_1]
profile_name=AnimeJaNai V3.1 Performance + RIFE 4.26
chain_1_min_resolution=960x540
chain_1_max_resolution=1920x1080
chain_1_min_fps=0
chain_1_max_fps=31
chain_1_upscale=yes
chain_1_model_1_name=$performanceModelName
chain_1_rife=yes
chain_1_rife_model=$_rifeModelSelector
chain_1_rife_factor_numerator=2
chain_1_rife_factor_denominator=1
chain_1_rife_scene_detect_threshold=0.150
chain_1_rife_ensemble=no
chain_1_rife_before_upscale=yes

[slot_2]
profile_name=AnimeJaNai V3.1 Balanced
chain_1_min_resolution=960x540
chain_1_max_resolution=1920x1080
chain_1_min_fps=0
chain_1_max_fps=31
chain_1_upscale=yes
chain_1_model_1_name=$balancedModelName
chain_1_rife=no
chain_1_rife_model=
chain_1_rife_factor_numerator=2
chain_1_rife_factor_denominator=1
chain_1_rife_scene_detect_threshold=0.150
chain_1_rife_ensemble=no
chain_1_rife_before_upscale=yes

[slot_3]
profile_name=RIFE 4.26 Only
chain_1_min_resolution=960x540
chain_1_max_resolution=1920x1080
chain_1_min_fps=0
chain_1_max_fps=31
chain_1_upscale=no
chain_1_rife=yes
chain_1_rife_model=$_rifeModelSelector
chain_1_rife_factor_numerator=2
chain_1_rife_factor_denominator=1
chain_1_rife_scene_detect_threshold=0.150
chain_1_rife_ensemble=no
chain_1_rife_before_upscale=yes
''';
  }
}
