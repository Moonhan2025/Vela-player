/// One display adapter reported by the native runner.
///
/// Populated via `getGpuDiagnostics`; used both for the diagnostics report and
/// for the legacy-driver hardware-decode guard.
class GpuAdapterInfo {
  const GpuAdapterInfo({
    required this.description,
    required this.vendorId,
    required this.deviceId,
    required this.driverVersion,
    required this.driverDate,
    required this.active,
    this.deviceIdString = '',
  });

  final String description;
  final int vendorId;
  final int deviceId;
  final String deviceIdString;
  final String driverVersion;
  final String driverDate;
  final bool active;

  bool get isIntel => vendorId == 0x8086;
  bool get isNvidia => vendorId == 0x10DE;
  bool get isAmd => vendorId == 0x1002 || vendorId == 0x1022;

  /// Major component of e.g. `26.20.100.8142`; 0 when unparsable.
  int get driverMajor {
    final match = RegExp(r'^\s*(\d+)').firstMatch(driverVersion);
    return match == null ? 0 : (int.tryParse(match.group(1)!) ?? 0);
  }

  String get label {
    final name = description.trim().isEmpty
        ? (deviceIdString.trim().isEmpty ? 'GPU' : deviceIdString.trim())
        : description.trim();
    return driverVersion.trim().isEmpty
        ? name
        : '$name (driver ${driverVersion.trim()})';
  }

  factory GpuAdapterInfo.fromMap(Map<Object?, Object?> raw) {
    return GpuAdapterInfo(
      description: '${raw['description'] ?? ''}'.trim(),
      vendorId: (raw['vendorId'] as num?)?.toInt() ?? 0,
      deviceId: (raw['deviceId'] as num?)?.toInt() ?? 0,
      deviceIdString: '${raw['deviceIdString'] ?? ''}'.trim(),
      driverVersion: '${raw['driverVersion'] ?? ''}'.trim(),
      driverDate: '${raw['driverDate'] ?? ''}'.trim(),
      active: raw['active'] == true,
    );
  }
}

/// Result of applying the hardware-decode compatibility guard.
class HwdecDecision {
  const HwdecDecision(this.hwdec, [this.fallbackReason]);

  final String hwdec;

  /// Non-null when the guard overrode the requested mode.
  final String? fallbackReason;

  bool get changed => fallbackReason != null;
}

/// Old Intel DCH drivers (Skylake/Kaby Lake era, 26.x/27.x) deadlock inside
/// their GPU video interop pipeline (d3d11va/auto-copy/dxva2 all hang) on
/// some machines. Software decode is the only reliable path there.
///
/// The guard only applies to Intel-only systems so hybrid laptops with a
/// discrete NVIDIA/AMD GPU keep their hardware decode.
HwdecDecision resolveHwdecForAdapters(
  String requested,
  List<GpuAdapterInfo> adapters,
) {
  final normalized = requested.trim().isEmpty
      ? 'auto'
      : requested.trim().toLowerCase();
  if (normalized == 'no' || normalized == 'none') {
    return HwdecDecision(normalized);
  }
  final hasDiscrete = adapters.any((a) => a.isNvidia || a.isAmd);
  if (hasDiscrete) {
    return HwdecDecision(normalized);
  }
  final legacyIntel = adapters.where(
    (a) => a.isIntel && a.driverMajor > 0 && a.driverMajor < 30,
  );
  if (legacyIntel.isEmpty) {
    return HwdecDecision(normalized);
  }
  final adapter = legacyIntel.first;
  return HwdecDecision(
    'no',
    '检测到旧版 Intel 显卡驱动 ${adapter.driverVersion}，'
        '硬件解码会卡死，已切换为软件解码',
  );
}
