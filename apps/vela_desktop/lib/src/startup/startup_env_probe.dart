import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../config/vela_data_dir.dart';
import '../config/vela_runtime_config.dart';
import '../playback/gpu_compat.dart';
import '../quality/windows_proxy_resolver.dart';

/// MethodChannel shared with the native runner (`vela/plan_b_surface`).
const String velaStartupChannelName = 'vela/plan_b_surface';

/// Runner-side startup pre-flight method. Read-only: it never creates a
/// surface, swapchain or mpv object.
const String velaStartupProbeMethod = 'getStartupEnvironment';

/// Lightweight (<2 ms) runner-side signature method. Read-only: reads OS
/// build/UBR and display driver registry keys without loading Vulkan or DXGI.
const String velaStartupSignatureMethod = 'getStartupEnvironmentSignature';

/// Startup verdict produced by the pre-flight gate.
///
/// `ready` is the only state that may construct the player shell; every other
/// state renders an actionable Chinese error page instead so
/// `controller.initialize()` (libmpv load + empty-state VO warm-up) never runs
/// on a machine that cannot support Plan B.
enum StartupStatus {
  ready,
  libmpvMissing,
  vulkanLoaderMissing,
  vulkanDriverMissing,
  vulkanInstanceFailed,
  vulkanNoDevice,
  nativeBridgeUnavailable,
  probeFailed,
}

/// One Vulkan Installable Client Driver registered under
/// `SOFTWARE\Khronos\Vulkan\Drivers`.
class VulkanIcdEntry {
  const VulkanIcdEntry({required this.name, this.jsonPath = ''});

  final String name;
  final String jsonPath;

  factory VulkanIcdEntry.fromMap(Map<Object?, Object?> raw) {
    return VulkanIcdEntry(
      name: '${raw['name'] ?? ''}'.trim(),
      jsonPath: '${raw['jsonPath'] ?? ''}'.trim(),
    );
  }

  String get label => name.isEmpty ? '未知 ICD' : name;
}

/// Result of the native Vulkan pre-flight (loader, ICD registry, instance and
/// physical-device count).
class VulkanProbeResult {
  const VulkanProbeResult({
    this.loaderFound = false,
    this.loaderPath = '',
    this.loaderApiVersion = '',
    this.icds = const <VulkanIcdEntry>[],
    this.instanceCreated = false,
    this.vkResult = 0,
    this.vkResultName = '',
    this.deviceEnumerationOk = false,
    this.physicalDeviceCount = 0,
    this.error = '',
    this.elapsedMs = 0,
  });

  final bool loaderFound;
  final String loaderPath;
  final String loaderApiVersion;
  final List<VulkanIcdEntry> icds;
  final bool instanceCreated;
  final int vkResult;
  final String vkResultName;
  final bool deviceEnumerationOk;
  final int physicalDeviceCount;

  /// Runner-side probe failure (missing export, malformed loader, ...).
  final String error;
  final int elapsedMs;

  factory VulkanProbeResult.fromMap(Map<Object?, Object?> raw) {
    final icds = <VulkanIcdEntry>[];
    final rawIcds = raw['icds'];
    if (rawIcds is List<Object?>) {
      for (final item in rawIcds) {
        final map = _asStringKeyedMap(item);
        if (map != null) {
          icds.add(VulkanIcdEntry.fromMap(map));
        }
      }
    }
    return VulkanProbeResult(
      loaderFound: raw['loaderFound'] == true,
      loaderPath: '${raw['loaderPath'] ?? ''}'.trim(),
      loaderApiVersion: '${raw['loaderApiVersion'] ?? ''}'.trim(),
      icds: List<VulkanIcdEntry>.unmodifiable(icds),
      instanceCreated: raw['instanceCreated'] == true,
      vkResult: (raw['vkResult'] as num?)?.toInt() ?? 0,
      vkResultName: '${raw['vkResultName'] ?? ''}'.trim(),
      deviceEnumerationOk: raw['deviceEnumerationOk'] == true,
      physicalDeviceCount: (raw['physicalDeviceCount'] as num?)?.toInt() ?? 0,
      error: '${raw['error'] ?? ''}'.trim(),
      elapsedMs: (raw['elapsedMs'] as num?)?.toInt() ?? 0,
    );
  }

  String get resultLabel {
    final name = vkResultName.isEmpty ? 'VkResult $vkResult' : vkResultName;
    return '$name ($vkResult)';
  }

  String get icdSummary {
    if (icds.isEmpty) {
      // Modern drivers may skip the Khronos registry and be discovered by the
      // loader directly; never present this as "no Vulkan driver" on its own.
      return '注册表未登记（loader 可能通过驱动包自动发现）';
    }
    return '${icds.length} 个 (${icds.map((e) => e.label).join(', ')})';
  }
}

/// Windows version/build reported by the runner (`RtlGetVersion` + registry).
class StartupOsInfo {
  const StartupOsInfo({
    this.productName = '',
    this.displayVersion = '',
    this.major = 0,
    this.minor = 0,
    this.build = 0,
    this.ubr = 0,
    this.architecture = '',
  });

  final String productName;
  final String displayVersion;
  final int major;
  final int minor;
  final int build;
  final int ubr;
  final String architecture;

  factory StartupOsInfo.fromMap(Map<Object?, Object?> raw) {
    return StartupOsInfo(
      productName: '${raw['productName'] ?? ''}'.trim(),
      displayVersion: '${raw['displayVersion'] ?? ''}'.trim(),
      major: (raw['major'] as num?)?.toInt() ?? 0,
      minor: (raw['minor'] as num?)?.toInt() ?? 0,
      build: (raw['build'] as num?)?.toInt() ?? 0,
      ubr: (raw['ubr'] as num?)?.toInt() ?? 0,
      architecture: '${raw['architecture'] ?? ''}'.trim(),
    );
  }

  /// `Windows 11 24H2 (build 26100.2314, x64)` style label.
  String get label {
    final family = _familyLabel();
    final parts = <String>[
      if (family.isNotEmpty) family,
      if (displayVersion.isNotEmpty) displayVersion,
      if (build > 0) 'build $build${ubr > 0 ? '.$ubr' : ''}',
      if (architecture.isNotEmpty) architecture,
    ];
    return parts.isEmpty ? '未知系统' : parts.join(' ');
  }

  String _familyLabel() {
    // The registry `ProductName` still says "Windows 10" on Windows 11; the
    // build number is the only reliable discriminator.
    if (major == 10 && build >= 22000) {
      return 'Windows 11';
    }
    if (productName.isNotEmpty) {
      return productName;
    }
    if (major > 0) {
      return 'Windows $major.$minor';
    }
    return '';
  }

  Map<String, Object?> toMap() => <String, Object?>{
        'productName': productName,
        'displayVersion': displayVersion,
        'major': major,
        'minor': minor,
        'build': build,
        'ubr': ubr,
        'architecture': architecture,
      };
}

/// Actionable Chinese copy for one startup verdict.
class StartupCopy {
  const StartupCopy({
    required this.title,
    required this.detail,
    this.hints = const <String>[],
  });

  final String title;
  final String detail;
  final List<String> hints;
}

/// Pure verdict mapping: the first failing check wins.
///
/// The physical-device count from `vkEnumeratePhysicalDevices` is the ground
/// truth, not the registry ICD list: recent NVIDIA/AMD drivers on Windows can
/// work through loader-side driver discovery while leaving
/// `SOFTWARE\Khronos\Vulkan\Drivers` empty (measured on a working RTX 4070
/// SUPER machine: `icds=0`, `devices=1`). An empty ICD list is therefore only
/// reported as [StartupStatus.vulkanDriverMissing] when the loader also fails
/// to produce an instance or any device.
StartupStatus classifyStartupEnvironment({
  required bool libmpvPresent,
  required bool vulkanLoaderFound,
  required int icdCount,
  required bool instanceCreated,
  required int physicalDeviceCount,
}) {
  if (!vulkanLoaderFound) {
    return StartupStatus.vulkanLoaderMissing;
  }
  if (!instanceCreated) {
    return icdCount <= 0
        ? StartupStatus.vulkanDriverMissing
        : StartupStatus.vulkanInstanceFailed;
  }
  if (physicalDeviceCount <= 0) {
    return icdCount <= 0
        ? StartupStatus.vulkanDriverMissing
        : StartupStatus.vulkanNoDevice;
  }
  if (!libmpvPresent) {
    return StartupStatus.libmpvMissing;
  }
  return StartupStatus.ready;
}

/// Literal, deliberately narrow vocabulary for remote-streaming / casting
/// virtual displays. Measured on an RTX 4070 SUPER machine: an Oray/Bigmax
/// virtual adapter reserved ~214 MB of the Vulkan heap and starved Plan B into
/// a black screen (`VK_ERROR_OUT_OF_DEVICE_MEMORY`). A broad "virtual" match
/// would flag legitimate paravirtualized GPUs, so only these names are matched.
const List<String> _virtualDisplayKeywords = <String>[
  'oray',
  'sunlogin',
  '向日葵',
  'bigmax',
  'virtual monitor',
  'idddriver',
];

/// Statuses where a virtual display can plausibly explain the Vulkan failure.
const Set<StartupStatus> _virtualDisplayHintStatuses = <StartupStatus>{
  StartupStatus.vulkanDriverMissing,
  StartupStatus.vulkanInstanceFailed,
  StartupStatus.vulkanNoDevice,
};

/// Pure scan of the enumerated adapters for known virtual-display drivers.
///
/// Matching is case-insensitive over `description + deviceIdString` and keeps
/// the input order. The result never blocks startup; it only feeds the hint and
/// the diagnostics summary.
List<GpuAdapterInfo> detectVirtualDisplayAdapters(
  List<GpuAdapterInfo> adapters,
) {
  final detected = <GpuAdapterInfo>[];
  for (final adapter in adapters) {
    final haystack = '${adapter.description} ${adapter.deviceIdString}'
        .toLowerCase();
    if (_virtualDisplayKeywords.any((keyword) => haystack.contains(keyword))) {
      detected.add(adapter);
    }
  }
  return detected;
}

String _virtualDisplayName(GpuAdapterInfo adapter) {
  final description = adapter.description.trim();
  if (description.isNotEmpty) {
    return description;
  }
  final deviceId = adapter.deviceIdString.trim();
  return deviceId.isEmpty ? '未知适配器' : deviceId;
}

String _formatVirtualDisplayNames(List<GpuAdapterInfo> adapters) =>
    adapters.map(_virtualDisplayName).join('、');

/// Pure copy table for [StartupStatus]; kept separate so it can be unit tested
/// without a widget tree or a native channel.
StartupCopy startupCopyFor(StartupStatus status) {
  switch (status) {
    case StartupStatus.ready:
      return const StartupCopy(
        title: '运行环境检查通过',
        detail: '播放渲染环境启动条件已满足。',
      );
    case StartupStatus.libmpvMissing:
      return const StartupCopy(
        title: '缺少 libmpv-2.dll',
        detail: '播放内核 libmpv-2.dll 不在程序目录，播放引擎无法初始化。',
        hints: <String>[
          '请使用完整的 Vela 便携包，不要把 exe 单独拷贝出来',
          '或运行 apps/vela_desktop/scripts/inject_runtime.ps1 注入运行时',
          '确认 libmpv-2.dll 与 vela_desktop.exe 位于同一目录',
        ],
      );
    case StartupStatus.vulkanLoaderMissing:
      return const StartupCopy(
        title: '缺少 Vulkan 运行库（vulkan-1.dll）',
        detail: '系统中找不到 vulkan-1.dll：libmpv 静态依赖它，gpu-next 也无法创建 Vulkan 设备。',
        hints: <String>[
          '安装/更新显卡驱动（NVIDIA、AMD、Intel 官方驱动自带 Vulkan 运行库）',
          '不要从其他程序目录手工拷贝 vulkan-1.dll',
          '若使用精简版系统，请安装完整版 Windows 运行库',
        ],
      );
    case StartupStatus.vulkanDriverMissing:
      return const StartupCopy(
        title: '未检测到显卡 Vulkan 驱动',
        detail: '已找到 vulkan-1.dll，但既没有登记 Vulkan ICD，也没有枚举到任何显卡。',
        hints: <String>[
          '更新显卡驱动到官方最新版本后重试',
          '虚拟机、远程桌面、无独立显卡的云主机通常不提供 Vulkan',
          '核显机器请确认已安装 Intel/AMD 官方驱动，而不是系统自带基础显示驱动',
        ],
      );
    case StartupStatus.vulkanInstanceFailed:
      return const StartupCopy(
        title: 'Vulkan 初始化失败',
        detail: 'vkCreateInstance 未能创建 Vulkan 实例，渲染引擎无法启动。',
        hints: <String>[
          '关闭显卡覆盖层（Discord/Steam/MSI Afterburner 等）后重试',
          '更新或重装显卡驱动（建议清洁安装）',
          '笔记本双显卡请确认独立显卡未被禁用',
        ],
      );
    case StartupStatus.vulkanNoDevice:
      return const StartupCopy(
        title: 'Vulkan 未发现可用显卡',
        detail: 'Vulkan 实例创建成功，但物理设备数为 0，没有可用于硬件渲染的 GPU。',
        hints: <String>[
          '确认显示器/渲染显卡不是被远程桌面或虚拟机接管的虚拟适配器',
          '尝试在显卡控制面板中把 vela_desktop.exe 指定给独立显卡',
          '更新显卡驱动后重试',
        ],
      );
    case StartupStatus.nativeBridgeUnavailable:
      return const StartupCopy(
        title: '无法连接原生启动检测',
        detail: '原生检测通道不可用，可能运行在非 Windows 桌面环境或原生组件未加载。',
        hints: <String>[
          '请使用 Windows 版 vela_desktop.exe 启动',
          '若从压缩包解压，请确认整个程序目录完整',
          '重新解压便携包后重试',
        ],
      );
    case StartupStatus.probeFailed:
      return const StartupCopy(
        title: '启动检测异常',
        detail: '原生启动检测返回了无法解析的结果，播放环境状态未知。',
        hints: <String>[
          '点击“重新检测”再试一次',
          '如反复失败，请复制诊断摘要并在 issue 中反馈',
        ],
      );
  }
}

/// Immutable startup pre-flight snapshot used by the gate, the error page and
/// the diagnostics summary.
class StartupEnvironmentSnapshot {
  const StartupEnvironmentSnapshot({
    required this.status,
    this.os = const StartupOsInfo(),
    this.vulkan = const VulkanProbeResult(),
    this.gpuAdapters = const <GpuAdapterInfo>[],
    this.libmpvPath,
    this.libmpvBytes = 0,
    this.nativeError = '',
    this.gpuDriverFingerprint = '',
  });

  final StartupStatus status;
  final StartupOsInfo os;
  final VulkanProbeResult vulkan;
  final List<GpuAdapterInfo> gpuAdapters;
  final String? libmpvPath;
  final int libmpvBytes;

  /// Extra runner/channel failure detail (empty when not applicable).
  final String nativeError;

  /// Normalized GPU driver fingerprint reported by the runner for cache checks.
  final String gpuDriverFingerprint;

  bool get ready => status == StartupStatus.ready;

  bool get libmpvPresent => (libmpvPath ?? '').isNotEmpty;

  /// Remote-streaming / casting virtual displays among [gpuAdapters].
  List<GpuAdapterInfo> get virtualDisplayAdapters =>
      detectVirtualDisplayAdapters(gpuAdapters);

  StartupCopy get copy => startupCopyFor(status);

  String get title => copy.title;

  String get detail {
    final base = copy.detail;
    if (nativeError.isEmpty) {
      return base;
    }
    return '$base\n原生探测：$nativeError';
  }

  List<String> get hints {
    final base = copy.hints;
    final withProbe =
        (status != StartupStatus.vulkanInstanceFailed ||
            vulkan.vkResultName.isEmpty)
        ? base
        : <String>['探测结果：${vulkan.resultLabel}', ...base];
    final virtualAdapters = virtualDisplayAdapters;
    if (!_virtualDisplayHintStatuses.contains(status) ||
        virtualAdapters.isEmpty) {
      return withProbe;
    }
    return <String>[
      ...withProbe,
      '检测到疑似虚拟显示适配器：${_formatVirtualDisplayNames(virtualAdapters)}。'
          '远程串流/投屏类虚拟显示器（Oray/向日葵/Bigmax 等）可能占用 Vulkan 显存，'
          '导致黑屏或 VK_ERROR_OUT_OF_DEVICE_MEMORY；'
          '如不使用，请在设备管理器禁用该显示设备后重启。',
    ];
  }

  factory StartupEnvironmentSnapshot.fromNative(
    Map<Object?, Object?> raw, {
    String? libmpvPath,
    int libmpvBytes = 0,
  }) {
    final os = StartupOsInfo.fromMap(_asStringKeyedMap(raw['os']) ??
        const <Object?, Object?>{});
    final vulkanMap = _asStringKeyedMap(raw['vulkan']);
    if (vulkanMap == null) {
      return StartupEnvironmentSnapshot(
        status: StartupStatus.probeFailed,
        os: os,
        libmpvPath: libmpvPath,
        libmpvBytes: libmpvBytes,
        nativeError: '原生检测未返回 Vulkan 结果',
      );
    }
    final vulkan = VulkanProbeResult.fromMap(vulkanMap);
    final adapters = <GpuAdapterInfo>[];
    final rawAdapters = raw['gpuAdapters'];
    if (rawAdapters is List<Object?>) {
      for (final item in rawAdapters) {
        final map = _asStringKeyedMap(item);
        if (map != null) {
          adapters.add(GpuAdapterInfo.fromMap(map));
        }
      }
    }
    final present = (libmpvPath ?? '').isNotEmpty;
    final status = classifyStartupEnvironment(
      libmpvPresent: present,
      vulkanLoaderFound: vulkan.loaderFound,
      icdCount: vulkan.icds.length,
      instanceCreated: vulkan.instanceCreated,
      physicalDeviceCount: vulkan.physicalDeviceCount,
    );
    return StartupEnvironmentSnapshot(
      status: status,
      os: os,
      vulkan: vulkan,
      gpuAdapters: List<GpuAdapterInfo>.unmodifiable(adapters),
      libmpvPath: libmpvPath,
      libmpvBytes: libmpvBytes,
      nativeError: status == StartupStatus.ready ? '' : vulkan.error,
      gpuDriverFingerprint: '${raw['gpuDriverFingerprint'] ?? ''}'.trim(),
    );
  }

  factory StartupEnvironmentSnapshot.bridgeUnavailable(
    String reason, {
    String? libmpvPath,
    int libmpvBytes = 0,
  }) {
    return StartupEnvironmentSnapshot(
      status: StartupStatus.nativeBridgeUnavailable,
      libmpvPath: libmpvPath,
      libmpvBytes: libmpvBytes,
      nativeError: reason,
    );
  }

  factory StartupEnvironmentSnapshot.probeUnavailable(
    String reason, {
    String? libmpvPath,
    int libmpvBytes = 0,
  }) {
    return StartupEnvironmentSnapshot(
      status: StartupStatus.probeFailed,
      libmpvPath: libmpvPath,
      libmpvBytes: libmpvBytes,
      nativeError: reason,
    );
  }
}

/// Thin MethodChannel client. Never throws: every transport failure becomes a
/// snapshot with an explicit (actionable) status so the gate can show a page
/// instead of crashing during boot.
class StartupEnvironmentProbe {
  const StartupEnvironmentProbe({
    this.channel = const MethodChannel(velaStartupChannelName),
    this.vulkanLoaderPath,
  });

  final MethodChannel channel;
  final String? vulkanLoaderPath;

  /// Reads the lightweight (<2 ms) OS/GPU driver signature plus local DLL
  /// metadata without triggering Vulkan loader initialization or DXGI.
  /// Returns `null` on any transport or missing-binary failure so callers fail
  /// closed to the blocking [probe].
  Future<({StartupEnvSignature signature, int elapsedMs})?> readSignature({
    VelaRuntimeConfig? runtimeConfig,
    String appVersion = kAppVersion,
  }) async {
    try {
      final raw = await channel
          .invokeMethod<Map<Object?, Object?>>(velaStartupSignatureMethod);
      if (raw == null) {
        return null;
      }
      final osBuild = (raw['osBuild'] as num?)?.toInt() ?? 0;
      final osUbr = (raw['osUbr'] as num?)?.toInt() ?? 0;
      final gpuFingerprint = '${raw['gpuDriverFingerprint'] ?? ''}'.trim();
      final elapsedMs = (raw['elapsedMs'] as num?)?.toInt() ?? 0;
      if (gpuFingerprint.isEmpty) {
        return null;
      }
      final libmpvPath = _resolveLibmpvPath(runtimeConfig);
      final libmpvMeta = _fileMeta(libmpvPath);
      final vulkanMeta = _fileMeta(_resolveVulkanLoaderPath(null));
      final signature = StartupEnvSignature(
        osBuild: osBuild,
        osUbr: osUbr,
        gpuDriverFingerprint: gpuFingerprint,
        vulkanLoaderBytes: vulkanMeta.bytes,
        vulkanLoaderMtimeMs: vulkanMeta.mtimeMs,
        libmpvBytes: libmpvMeta.bytes,
        libmpvMtimeMs: libmpvMeta.mtimeMs,
        appVersion: appVersion,
      );
      return (signature: signature, elapsedMs: elapsedMs);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Derives a [StartupEnvSignature] from a passing [StartupEnvironmentSnapshot].
  StartupEnvSignature? signatureForSnapshot(
    StartupEnvironmentSnapshot snapshot, {
    String appVersion = kAppVersion,
  }) {
    if (!snapshot.ready) {
      return null;
    }
    final fingerprint = snapshot.gpuDriverFingerprint.trim();
    if (fingerprint.isEmpty) {
      return null;
    }
    final vulkanMeta =
        _fileMeta(_resolveVulkanLoaderPath(snapshot.vulkan.loaderPath));
    final libmpvMeta = _fileMeta(snapshot.libmpvPath);
    final sig = StartupEnvSignature(
      osBuild: snapshot.os.build,
      osUbr: snapshot.os.ubr,
      gpuDriverFingerprint: fingerprint,
      vulkanLoaderBytes: vulkanMeta.bytes,
      vulkanLoaderMtimeMs: vulkanMeta.mtimeMs,
      libmpvBytes: libmpvMeta.bytes,
      libmpvMtimeMs: libmpvMeta.mtimeMs,
      appVersion: appVersion,
    );
    return sig.hasRequiredBinaries ? sig : null;
  }

  Future<StartupEnvironmentSnapshot> probe({
    VelaRuntimeConfig? runtimeConfig,
  }) async {
    final libmpvPath = _resolveLibmpvPath(runtimeConfig);
    final libmpvBytes = _libmpvBytes(libmpvPath);
    try {
      final raw = await channel
          .invokeMethod<Map<Object?, Object?>>(velaStartupProbeMethod);
      if (raw == null) {
        return StartupEnvironmentSnapshot.probeUnavailable(
          '原生检测返回空结果',
          libmpvPath: libmpvPath,
          libmpvBytes: libmpvBytes,
        );
      }
      return StartupEnvironmentSnapshot.fromNative(
        raw,
        libmpvPath: libmpvPath,
        libmpvBytes: libmpvBytes,
      );
    } on MissingPluginException {
      return StartupEnvironmentSnapshot.bridgeUnavailable(
        '未找到 $velaStartupChannelName 通道（当前平台没有原生 runner）',
        libmpvPath: libmpvPath,
        libmpvBytes: libmpvBytes,
      );
    } on PlatformException catch (error) {
      return StartupEnvironmentSnapshot.probeUnavailable(
        '${error.code}: ${error.message ?? '原生检测失败'}',
        libmpvPath: libmpvPath,
        libmpvBytes: libmpvBytes,
      );
    } catch (error) {
      return StartupEnvironmentSnapshot.probeUnavailable(
        '启动检测异常：$error',
        libmpvPath: libmpvPath,
        libmpvBytes: libmpvBytes,
      );
    }
  }

  static String? _resolveLibmpvPath(VelaRuntimeConfig? runtimeConfig) {
    if (runtimeConfig == null) {
      return null;
    }
    try {
      return runtimeConfig.resolveLibmpvPath();
    } catch (_) {
      // resolvedExecutable is unavailable in plain unit tests.
      return null;
    }
  }

  static int _libmpvBytes(String? path) => _fileMeta(path).bytes;

  String? _resolveVulkanLoaderPath(String? probeLoaderPath) {
    final override = vulkanLoaderPath?.trim();
    if (override != null && override.isNotEmpty) {
      return override;
    }
    final candidate = probeLoaderPath?.trim();
    if (candidate != null && candidate.isNotEmpty) {
      return candidate;
    }
    if (Platform.isWindows) {
      final sysRoot = Platform.environment['SystemRoot'] ??
          Platform.environment['WINDIR'] ??
          r'C:\Windows';
      return p.join(sysRoot, 'System32', 'vulkan-1.dll');
    }
    return null;
  }

  static ({int bytes, int mtimeMs}) _fileMeta(String? path) {
    if (path == null || path.isEmpty) {
      return (bytes: 0, mtimeMs: 0);
    }
    try {
      final stat = File(path).statSync();
      if (stat.type != FileSystemEntityType.file) {
        return (bytes: 0, mtimeMs: 0);
      }
      return (
        bytes: stat.size,
        mtimeMs: stat.modified.millisecondsSinceEpoch,
      );
    } catch (_) {
      return (bytes: 0, mtimeMs: 0);
    }
  }
}

/// Redacted, support-ready diagnostics summary.
///
/// Every string is passed through [redact] before it leaves the app so the
/// clipboard/file never carries drive-letter paths, user names, proxy URLs or
/// tokens.
class StartupDiagnosticsSummary {
  const StartupDiagnosticsSummary._();

  static const int defaultTailLines = 60;
  static const int defaultTailBytes = 24 * 1024;
  static final _libmpvHashes = <String, Future<String>>{};

  /// Single-source formatter for official enhancement manifest verification and
  /// license status counts (`verified` + `unresolved`).
  static String formatManifestSummary([EnhancementManifest? manifest]) {
    final target = manifest ?? EnhancementManifest.official;
    final verifiedCount =
        target.components.where((c) => c.isVerified).length;
    final unresolvedLicenseCount =
        target.components.where((c) => c.license == 'unresolved').length;
    final overlayLicense =
        target.componentById(EnhancementComponentIds.overlay)?.license ??
            'GPL-2.0';
    return '$verifiedCount/${target.components.length} verified · '
        'license: overlay $overlayLicense · '
        '$unresolvedLicenseCount 项 unresolved';
  }

  /// Composes the human-readable summary (not yet redacted).
  ///
  /// The session's data root is part of the summary body itself (see
  /// [dataDirDisplay]) so the startup error page and the diagnostics drawer
  /// both report it exactly once, without either caller appending its own
  /// line.
  static String compose({
    required StartupEnvironmentSnapshot snapshot,
    String appVersion = kAppVersion,
    String? dataDirDisplay,
    String libmpvHash = '',
    String planBLogTail = '',
    String danmuApiLogTail = '',
    DiagnosticProxyMode? enhancementProxyMode,
    String? managedRuntimeDisplay,
    EnhancementManifest? enhancementManifest,
    DateTime? generatedAt,
  }) {
    final now = generatedAt ?? DateTime.now();
    // [VelaDataDir] labels are already redacted (`%VAR%\Vela`); never a drive
    // letter or user name.
    final dataDir = dataDirDisplay ?? VelaDataDir.current().displayPath;
    final libmpvLine = snapshot.libmpvPresent
        ? '存在 (${formatBytes(snapshot.libmpvBytes)})'
            '${libmpvHash.isEmpty ? '' : ' · sha256=$libmpvHash'}'
        : '未找到（请确认与 vela_desktop.exe 同目录）';
    final buffer = StringBuffer()
      ..writeln('=== Vela 启动诊断摘要 ===')
      ..writeln('时间: ${now.toIso8601String()}')
      ..writeln('应用版本: $appVersion')
      ..writeln('数据目录: $dataDir')
      ..writeln('操作系统: ${snapshot.os.label}')
      ..writeln('检测结果: ${snapshot.status.name} · ${snapshot.title}')
      ..writeln(
        'GPU: ${snapshot.gpuAdapters.isEmpty ? '未枚举到显示适配器' : snapshot.gpuAdapters.map((a) => a.label).join(' | ')}',
      );
    final virtualAdapters = snapshot.virtualDisplayAdapters;
    if (virtualAdapters.isNotEmpty) {
      buffer.writeln(
        '虚拟显示驱动: 疑似 ${_formatVirtualDisplayNames(virtualAdapters)}（可能占用 Vulkan 显存）',
      );
    }
    if (enhancementProxyMode != null) {
      buffer.writeln('下载代理模式: ${enhancementProxyMode.name}');
    }
    if (managedRuntimeDisplay != null &&
        managedRuntimeDisplay.trim().isNotEmpty) {
      buffer.writeln(
        '托管增强运行时: ${_sanitizeManagedRuntimeDisplay(managedRuntimeDisplay)}',
      );
    }
    buffer
      ..writeln('libmpv-2.dll: $libmpvLine')
      ..writeln(
        'Vulkan loader: ${snapshot.vulkan.loaderFound ? '已找到 · ${snapshot.vulkan.loaderPath}' : '未找到 vulkan-1.dll'}'
        '${snapshot.vulkan.loaderApiVersion.isEmpty ? '' : ' · API ${snapshot.vulkan.loaderApiVersion}'}',
      )
      ..writeln('Vulkan ICD: ${snapshot.vulkan.icdSummary}')
      ..writeln(
        'Vulkan 探测: vkCreateInstance=${snapshot.vulkan.resultLabel}, '
        '物理设备=${snapshot.vulkan.physicalDeviceCount}, '
        '耗时=${snapshot.vulkan.elapsedMs} ms',
      );
    if (snapshot.nativeError.isNotEmpty) {
      buffer.writeln('原生错误: ${snapshot.nativeError}');
    }
    final manifestTarget = enhancementManifest ?? EnhancementManifest.official;
    buffer.writeln(
      '官方清单: AnimeJaNai ${manifestTarget.upstreamVersion} · '
      '${manifestTarget.components.length} 组件 · '
      '摘要 ${formatManifestSummary(manifestTarget)}',
    );
    buffer
      ..writeln(
        '--- vela_planb.log 尾部（最后 $defaultTailLines 行）---',
      )
      ..writeln(planBLogTail.isEmpty ? '(无日志)' : planBLogTail)
      ..writeln(
        '--- vela_danmu_api.log 尾部（最后 $defaultTailLines 行）---',
      )
      ..writeln(danmuApiLogTail.isEmpty ? '(无日志)' : danmuApiLogTail);
    return buffer.toString();
  }

  /// Reads the last [maxLines]/[maxBytes] of a log file; empty on any error.
  static String readLogTail(
    String path, {
    int maxLines = defaultTailLines,
    int maxBytes = defaultTailBytes,
  }) {
    try {
      final file = File(path);
      if (!file.existsSync()) {
        return '';
      }
      final length = file.lengthSync();
      final start = length > maxBytes ? length - maxBytes : 0;
      final reader = file.openSync();
      try {
        reader.setPositionSync(start);
        final bytes = reader.readSync(length - start);
        final text = utf8.decode(bytes, allowMalformed: true);
        final lines = const LineSplitter().convert(text);
        final tail = lines.length > maxLines
            ? lines.sublist(lines.length - maxLines)
            : lines;
        return tail.join('\n');
      } finally {
        reader.closeSync();
      }
    } catch (_) {
      return '';
    }
  }

  /// Plan B follows the app's data root. The independent sidecar uses TEMP.
  static ({String planB, String danmuApi}) readDefaultLogTails({VelaDataDir? dataDir}) {
    String planB = '';
    String danmuApi = '';
    try {
      planB = readLogTail((dataDir ?? VelaDataDir.current()).child('vela_planb.log'));
    } catch (_) {
      // A missing data root must not suppress independent sidecar evidence.
    }
    try {
      danmuApi = readLogTail(p.join(Directory.systemTemp.path, 'vela_danmu_api.log'));
    } catch (_) {
      // TEMP can be unavailable even when LOCALAPPDATA is usable.
    }
    return (planB: planB, danmuApi: danmuApi);
  }

  /// Launcher-independent summary builder used by the error page and the
  /// diagnostics drawer. Always `await` it: it returns the finished, redacted
  /// text (including the `数据目录` line and both log tails), never a
  /// future to interpolate.
  static Future<String> buildFor(
    StartupEnvironmentSnapshot snapshot, {
    String appVersion = kAppVersion,
    DiagnosticProxyMode? enhancementProxyMode,
    String? managedRuntimeDisplay,
  }) async {
    final tails = readDefaultLogTails();
    final libmpvHash = await libmpvHashFor(snapshot);
    return redact(
      compose(
        snapshot: snapshot,
        appVersion: appVersion,
        libmpvHash: libmpvHash,
        planBLogTail: tails.planB,
        danmuApiLogTail: tails.danmuApi,
        enhancementProxyMode: enhancementProxyMode,
        managedRuntimeDisplay: managedRuntimeDisplay,
      ),
    );
  }

  /// Only diagnostics consumers request the digest. The pre-flight probe
  /// checks file metadata, and the hash runs off the UI isolate on demand.
  static Future<String> libmpvHashFor(StartupEnvironmentSnapshot snapshot) {
    if (!snapshot.libmpvPresent) return Future<String>.value('');
    final path = p.normalize(p.absolute(snapshot.libmpvPath!));
    final key = Platform.isWindows ? path.toLowerCase() : path;
    return _libmpvHashes.putIfAbsent(key, () async {
      try {
        return await compute(hashFile, path, debugLabel: 'libmpv SHA-256');
      } catch (_) {
        return '';
      }
    });
  }

  /// Streaming SHA-256 of a local file (`''` on any error). Used to identify
  /// the exact libmpv build without exposing a machine-local path.
  static Future<String> hashFile(String path) async {
    try {
      final file = File(path);
      if (!file.existsSync()) {
        return '';
      }
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString();
    } catch (_) {
      return '';
    }
  }

  /// Strips paths, user names, proxy endpoints, tokens and cookies.
  static String redact(String input) {
    var text = input;

    // The sidecar sometimes logs both an identifier and its trailing bytes.
    text = text.replaceAll(
      RegExp(r'\bAliID\b[^\r\n]*', caseSensitive: false),
      'AliID=<redacted>',
    );
    // A Cookie header can contain many values separated by semicolons.
    // Remove it and sidecar URL parameters before key-value replacement
    // inserts markers that would split a URL in the endpoint matcher.
    text = text.replaceAllMapped(
      RegExp(r'\b((?:set-)?cookie)[ \t]*:[^\r\n]*', caseSensitive: false),
      (match) => '${match[1]}=<redacted>',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'''((?:127\.0\.0\.1|localhost|\[::1\]):9321(?:/[^\s"'<>?#]*)?)[?#][^\s"'<>]*''',
        caseSensitive: false,
      ),
      (match) => match[1]!,
    );

    // Redact the credential before the generic key-value matcher sees a scheme.
    text = text.replaceAllMapped(
      RegExp(
        r'\b(Basic|Bearer)\s+[A-Za-z0-9._~\-+/=]+',
        caseSensitive: false,
      ),
      (match) => '${match[1]} <redacted>',
    );
    // 2. key=value / key: value secrets (token, cookie, api key, password...).
    text = text.replaceAllMapped(
      RegExp(
        r'''\b(access[_-]?token|refresh[_-]?token|token|api[_-]?key|apikey|secret|password|passwd|pwd|cookie|authorization|session[_-]?id|sign)\s*[:=]\s*("[^"]*"|'[^']*'|(?!(?:Basic|Bearer) <redacted>)[^\s,;&]+)''',
        caseSensitive: false,
      ),
      (match) => '${match.group(1)}=<redacted>',
    );
    // 3. Proxy / endpoint URLs. The documented local sidecar endpoint stays
    //    readable; every other loopback port is a user proxy (Clash `7890`,
    //    v2ray `10808`) and is masked like a remote one.
    text = text.replaceAllMapped(
      RegExp(
        r'''\b(?:socks5h?|socks4a?|https?|ftp)://[^\s"'<>]+''',
        caseSensitive: false,
      ),
      (match) {
        final url = match.group(0)!;
        final loopback = RegExp(
          r'^(?:[a-z0-9]+)://(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?(?:/|$)',
          caseSensitive: false,
        ).hasMatch(url);
        if (loopback && !url.contains('@')) {
          return _isLocalSidecarEndpoint(url) ? url : '<local-proxy>';
        }
        return '<url>';
      },
    );
    // 3b. Bare loopback endpoints (`connect ECONNREFUSED 127.0.0.1:7897`,
    //     `localhost:10809`, `[::1]:7890`) without a scheme.
    text = text.replaceAllMapped(
      RegExp(
        r'''(?<![\w.:/\[])(?:127\.0\.0\.1|localhost|\[::1\]):\d+''',
        caseSensitive: false,
      ),
      (match) =>
          _isLocalSidecarEndpoint(match.group(0)!) ? match.group(0)! : '<local-proxy>',
    );
    // 4. Quoted Windows paths can have spaces in any segment.
    text = text.replaceAllMapped(
      RegExp(r'''(["'])((?:[A-Za-z]:[\\/]|\\\\)[^\r\n]*?)\1'''),
      (match) {
        final label = match[2]!.startsWith(r'\\') ? '<unc-path>' : '<path>';
        return match[1]! + label + match[1]!;
      },
    );
    // Unquoted drive-letter absolute paths.
    text = text.replaceAllMapped(
      RegExp(
        r'''(^|[^A-Za-z0-9])[A-Za-z]:(?:\\|/)[^\s"'<>,;|]*''',
        multiLine: true,
      ),
      (match) => '${match.group(1)}<path>',
    );
    // 5. UNC paths.
    text = text.replaceAll(
      RegExp(r'''\\\\[^\s"'<>]+'''),
      '<unc-path>',
    );
    // 6. POSIX home directories.
    text = text.replaceAllMapped(
      RegExp(r'''(/(?:home|Users)/)([^/\s"'<>]+)'''),
      (match) => '${match.group(1)}<user>',
    );
    // 7. Absolute POSIX paths outside /home (URLs were masked in step 3).
    text = text.replaceAllMapped(
      RegExp(
        r'''(^|[^\w:/])(?:/(?:tmp|var|opt|etc|root|mnt|media|srv)/[^\s"'<>]*)''',
        multiLine: true,
      ),
      (match) => '${match.group(1)}<path>',
    );
    // 8. E-mail addresses.
    text = text.replaceAll(
      RegExp(r'[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}'),
      '<email>',
    );
    return text;
  }

  static String _sanitizeManagedRuntimeDisplay(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    final hasDriveOrUncOrPosixPath = RegExp(
      r'(?:^|[^A-Za-z0-9])[A-Za-z]:[/\\]|\\\\|/(?:Users|home|tmp|var|opt|etc|root|mnt|media|Volumes|srv)/',
      caseSensitive: false,
    ).hasMatch(trimmed);
    return hasDriveOrUncOrPosixPath ? '<自定义目录>' : trimmed;
  }

  /// Port of Vela's documented local sidecar (`danmu_api`) endpoint. This is
  /// the only loopback endpoint a diagnostics summary may quote verbatim.
  static const int localSidecarPort = 9321;

  /// Whether [endpoint] is exactly the local sidecar (loopback host on
  /// [localSidecarPort]).
  static bool _isLocalSidecarEndpoint(String endpoint) {
    return RegExp(
      r'^(?:[a-z0-9]+://)?(?:127\.0\.0\.1|localhost|\[::1\]):9321(?:[/?#]|$)',
      caseSensitive: false,
    ).hasMatch(endpoint);
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) {
      return '0 B';
    }
    const units = <String>['B', 'KB', 'MB', 'GB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    final digits = unit == 0 ? 0 : 1;
    return '${value.toStringAsFixed(digits)} ${units[unit]}';
  }
}

Map<Object?, Object?>? _asStringKeyedMap(Object? raw) {
  if (raw is Map<Object?, Object?>) {
    return raw;
  }
  if (raw is Map) {
    return raw.cast<Object?, Object?>();
  }
  return null;
}
