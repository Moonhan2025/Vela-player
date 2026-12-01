import 'package:meta/meta.dart';

import 'enhancement_preferences.dart';
import 'enhancement_preset.dart';

/// Hardware tier for the NVIDIA TensorRT enhancement runtime.
enum EnhancementGpuTier { officialSm89, tryRunSm75To86, unsupported }

/// Minimal, platform-agnostic GPU facts collected by the app layer.
@immutable
class EnhancementGpuInfo {
  const EnhancementGpuInfo({
    required this.vendorId,
    required this.name,
    required this.driverVersion,
    this.computeCapabilityMajor,
    this.computeCapabilityMinor,
  });

  /// NVIDIA PCI vendor id (`0x10DE`).
  static const int nvidiaVendorId = 0x10DE;

  final int vendorId;
  final String name;
  final String driverVersion;
  final int? computeCapabilityMajor;
  final int? computeCapabilityMinor;

  bool get isNvidia => vendorId == nvidiaVendorId;

  bool get hasDriverVersion => driverVersion.trim().isNotEmpty;
}

/// NVIDIA sm89 / RTX 40 is the officially validated baseline. RTX 20/30
/// (sm75–sm86) may be tried at the user's own risk. Anything else — including
/// every non-NVIDIA adapter — stays on S0 passthrough.
EnhancementGpuTier classifyEnhancementGpu(EnhancementGpuInfo gpu) {
  if (!gpu.isNvidia) {
    return EnhancementGpuTier.unsupported;
  }

  final major = gpu.computeCapabilityMajor;
  final minor = gpu.computeCapabilityMinor;
  if (major != null && minor != null) {
    final sm = major * 10 + minor;
    if (sm == 89) {
      return EnhancementGpuTier.officialSm89;
    }
    if (sm >= 75 && sm <= 86) {
      return EnhancementGpuTier.tryRunSm75To86;
    }
    return EnhancementGpuTier.unsupported;
  }

  final name = gpu.name;
  if (RegExp(r'\bRTX\s*40\d{2}\b', caseSensitive: false).hasMatch(name)) {
    return EnhancementGpuTier.officialSm89;
  }
  if (RegExp(
    r'\bRTX\s*(?:20|30)\d{2}\b',
    caseSensitive: false,
  ).hasMatch(name)) {
    return EnhancementGpuTier.tryRunSm75To86;
  }
  return EnhancementGpuTier.unsupported;
}

/// Presence of the files required to mount `@aji:animejanai`.
@immutable
class EnhancementRuntimeFiles {
  const EnhancementRuntimeFiles({
    required this.ajiDllPresent,
    required this.nvinferPresent,
    required this.confPresent,
    required this.upscaleModelPresent,
    required this.rifeModelDirPresent,
    required this.rife426ModelPresent,
  });

  static const EnhancementRuntimeFiles none = EnhancementRuntimeFiles(
    ajiDllPresent: false,
    nvinferPresent: false,
    confPresent: false,
    upscaleModelPresent: false,
    rifeModelDirPresent: false,
    rife426ModelPresent: false,
  );

  final bool ajiDllPresent;
  final bool nvinferPresent;
  final bool confPresent;
  final bool upscaleModelPresent;
  final bool rifeModelDirPresent;
  final bool rife426ModelPresent;
}

/// Stable identifiers for preflight findings.
enum EnhancementCheckId {
  gpuUnsupported,
  gpuTryRun,
  driverMissing,
  ajiDllMissing,
  nvinferMissing,
  confMissing,
  upscaleModelMissing,
  rifeModelMissing,
  byorNotBound,
  byorNotVerified,
  presetSlotMissing,
}

/// One structured preflight finding for the control center and diagnostics.
@immutable
class EnhancementMissingItem {
  const EnhancementMissingItem({
    required this.id,
    required this.label,
    required this.hint,
    required this.blocking,
  });

  final EnhancementCheckId id;
  final String label;
  final String hint;
  final bool blocking;
}

/// Everything the pure preflight needs; the app layer collects the facts.
@immutable
class EnhancementPreflightInput {
  const EnhancementPreflightInput({
    required this.gpu,
    required this.files,
    required this.preset,
    required this.byorBound,
    required this.byorVerified,
    required this.presetSlotAvailable,
    this.runtimeSource = EnhancementRuntimeSource.none,
  });

  final EnhancementGpuInfo gpu;
  final EnhancementRuntimeFiles files;
  final EnhancementPreset preset;
  final bool byorBound;
  final bool byorVerified;
  final bool presetSlotAvailable;
  final EnhancementRuntimeSource runtimeSource;
}

/// Pure preflight verdict.
@immutable
class EnhancementPreflightResult {
  const EnhancementPreflightResult({
    required this.gpuTier,
    required this.items,
  });

  final EnhancementGpuTier gpuTier;
  final List<EnhancementMissingItem> items;

  bool get ready => blockingItems.isEmpty;

  List<EnhancementMissingItem> get blockingItems => items
      .where((item) => item.blocking)
      .toList(growable: false);

  List<EnhancementMissingItem> get warnings =>
      items.where((item) => !item.blocking).toList(growable: false);

  String get summary {
    final blocking = blockingItems.length;
    if (blocking > 0) {
      return '缺少 $blocking 项增强条件';
    }
    if (warnings.isNotEmpty) {
      return '可试运行（存在提示）';
    }
    return '增强运行时就绪';
  }
}

/// Evaluates the enhancement preflight.
///
/// S0 is always ready: passthrough never mounts the runtime, so GPU, BYOR and
/// file checks are irrelevant. S1 requires aji + nvinfer + conf + upscale
/// model + RIFE 4.26; S2 drops the RIFE requirement; S3 requires aji +
/// nvinfer + conf + RIFE 4.26 without an upscale model.
///
/// Blocking findings: unsupported GPU, missing driver, missing files, unbound
/// BYOR runtime, missing preset slot. Warnings: try-run GPU tier and an
/// unverified (but bound) BYOR runtime.
EnhancementPreflightResult evaluateEnhancementPreflight(
  EnhancementPreflightInput input,
) {
  final tier = classifyEnhancementGpu(input.gpu);
  if (input.preset == EnhancementPreset.s0Passthrough) {
    return EnhancementPreflightResult(
      gpuTier: tier,
      items: const <EnhancementMissingItem>[],
    );
  }

  final items = <EnhancementMissingItem>[];
  void add(EnhancementCheckId id, {required bool blocking}) {
    items.add(
      _missingItem(
        id,
        blocking: blocking,
        runtimeSource: input.runtimeSource,
      ),
    );
  }

  switch (tier) {
    case EnhancementGpuTier.unsupported:
      add(EnhancementCheckId.gpuUnsupported, blocking: true);
      break;
    case EnhancementGpuTier.tryRunSm75To86:
      add(EnhancementCheckId.gpuTryRun, blocking: false);
      break;
    case EnhancementGpuTier.officialSm89:
      break;
  }

  if (!input.gpu.hasDriverVersion) {
    add(EnhancementCheckId.driverMissing, blocking: true);
  }

  final files = input.files;
  if (!files.ajiDllPresent) {
    add(EnhancementCheckId.ajiDllMissing, blocking: true);
  }
  if (!files.nvinferPresent) {
    add(EnhancementCheckId.nvinferMissing, blocking: true);
  }
  if (!files.confPresent) {
    add(EnhancementCheckId.confMissing, blocking: true);
  }
  if (input.preset.usesUpscale && !files.upscaleModelPresent) {
    add(EnhancementCheckId.upscaleModelMissing, blocking: true);
  }
  if (input.preset.usesRife && !files.rife426ModelPresent) {
    add(EnhancementCheckId.rifeModelMissing, blocking: true);
  }

  if (!input.byorBound) {
    add(EnhancementCheckId.byorNotBound, blocking: true);
  }
  if (!input.byorVerified) {
    add(EnhancementCheckId.byorNotVerified, blocking: false);
  }
  if (!input.presetSlotAvailable) {
    add(EnhancementCheckId.presetSlotMissing, blocking: true);
  }

  return EnhancementPreflightResult(gpuTier: tier, items: items);
}

EnhancementMissingItem _missingItem(
  EnhancementCheckId id, {
  required bool blocking,
  required EnhancementRuntimeSource runtimeSource,
}) {
  return switch (id) {
    EnhancementCheckId.gpuUnsupported => EnhancementMissingItem(
      id: id,
      label: '显卡不受支持',
      hint: '需要 NVIDIA RTX 显卡；非 NVIDIA 显卡保持原画直通。',
      blocking: blocking,
    ),
    EnhancementCheckId.gpuTryRun => EnhancementMissingItem(
      id: id,
      label: '显卡未在官方验证基线',
      hint: '官方验证基线为 RTX 40（sm89）；RTX 20/30 可尝试运行，稳定性与性能未验证。',
      blocking: blocking,
    ),
    EnhancementCheckId.driverMissing => EnhancementMissingItem(
      id: id,
      label: '显卡驱动信息缺失',
      hint: '请安装或更新 NVIDIA 驱动后重试。',
      blocking: blocking,
    ),
    EnhancementCheckId.ajiDllMissing => EnhancementMissingItem(
      id: id,
      label: '缺少 aji*.dll',
      hint: '运行时中未找到 animejanai/inference/aji.dll。',
      blocking: blocking,
    ),
    EnhancementCheckId.nvinferMissing => EnhancementMissingItem(
      id: id,
      label: '缺少 nvinfer_11.dll',
      hint: '需要 TensorRT 11.4 运行时；请下载托管运行时或导入完整的自备运行时目录。',
      blocking: blocking,
    ),
    EnhancementCheckId.confMissing => EnhancementMissingItem(
      id: id,
      label: '缺少 animejanai.conf',
      hint: '运行时未提供 AnimeJaNai 配置，无法解析档位槽位。',
      blocking: blocking,
    ),
    EnhancementCheckId.upscaleModelMissing => EnhancementMissingItem(
      id: id,
      label: '缺少超分模型',
      hint: '运行时 onnx 目录中未找到 AnimeJaNai 超分模型。',
      blocking: blocking,
    ),
    EnhancementCheckId.rifeModelMissing => EnhancementMissingItem(
      id: id,
      label: '缺少 RIFE 4.26 模型',
      hint: runtimeSource == EnhancementRuntimeSource.managed
          ? '当前仅安装基础超分组件；如需 S1/S3 补帧，请在控制中心安装可选 RIFE 4.26 扩展包（rife_v4.26.onnx）。'
          : '运行时 rife 目录中未找到 rife_v4.26.onnx。',
      blocking: blocking,
    ),
    EnhancementCheckId.byorNotBound => EnhancementMissingItem(
      id: id,
      label: '未绑定增强运行时',
      hint: runtimeSource == EnhancementRuntimeSource.managed
          ? '托管增强运行时尚未就绪，请在控制中心下载托管运行时，或导入自备（BYOR）AnimeJaNai 运行时目录。'
          : '请在控制中心一键下载托管运行时，或导入自备（BYOR）AnimeJaNai 运行时目录。',
      blocking: blocking,
    ),
    EnhancementCheckId.byorNotVerified => EnhancementMissingItem(
      id: id,
      label: '运行时代码未校验',
      hint: runtimeSource == EnhancementRuntimeSource.managed
          ? '尚未完成托管运行时校验，增强可能不可用。'
          : '尚未完成 BYOR 校验，增强可能不可用。',
      blocking: blocking,
    ),
    EnhancementCheckId.presetSlotMissing => EnhancementMissingItem(
      id: id,
      label: '配置缺少所选档位槽位',
      hint: 'animejanai.conf 中未找到对应的 S1/S2/S3 槽位。',
      blocking: blocking,
    ),
  };
}