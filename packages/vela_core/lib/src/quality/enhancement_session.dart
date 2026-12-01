import 'package:meta/meta.dart';

import 'enhancement_preferences.dart';
import 'enhancement_preflight.dart';
import 'enhancement_preset.dart';

/// Whether the current source fits the validated enhancement envelope.
enum EnhancementRangeStatus { unknown, withinRange, outOfRange }

/// Validated anime source envelope: 540p–1080p short side and ≤ 31 fps.
///
/// The short side is used so both landscape and portrait sources are judged
/// consistently. [EnhancementRangeStatus.unknown] means the metadata is not
/// available yet and must never trigger an early passthrough.
abstract final class EnhancementRangePolicy {
  static const int minShortSide = 540;
  static const int maxShortSide = 1080;
  static const double maxFrameRate = 31.0;

  static EnhancementRangeStatus evaluate({
    required int width,
    required int height,
    required double fps,
  }) {
    if (width <= 0 || height <= 0 || !fps.isFinite || fps <= 0) {
      return EnhancementRangeStatus.unknown;
    }
    final shortSide = width < height ? width : height;
    if (shortSide < minShortSide || shortSide > maxShortSide) {
      return EnhancementRangeStatus.outOfRange;
    }
    if (fps > maxFrameRate) {
      return EnhancementRangeStatus.outOfRange;
    }
    return EnhancementRangeStatus.withinRange;
  }
}

/// Effective state of the enhancement pipeline for the current session.
enum EnhancementActivation {
  disabled,
  notConfigured,
  blocked,
  ready,
  active,
  bypassed,
}

enum EnhancementBypassReason { sourceOutOfRange }

/// Facts assembled by the app layer when a media file is opened.
@immutable
class EnhancementSessionInput {
  const EnhancementSessionInput({
    required this.enabled,
    required this.requestedPreset,
    required this.gpu,
    required this.files,
    required this.byorBound,
    required this.byorVerified,
    required this.resolvedSlot,
    required this.rangeStatus,
    this.runtimeSource = EnhancementRuntimeSource.none,
    this.gpuLabel = '',
    this.runtimeRootDisplay = '',
    this.lastError,
  });

  final bool enabled;
  final EnhancementPreset requestedPreset;
  final EnhancementGpuInfo gpu;
  final EnhancementRuntimeFiles files;
  final bool byorBound;
  final bool byorVerified;
  final int? resolvedSlot;
  final EnhancementRangeStatus rangeStatus;
  final EnhancementRuntimeSource runtimeSource;
  final String gpuLabel;
  final String runtimeRootDisplay;
  final String? lastError;
}

/// Immutable, UI-facing enhancement status.
@immutable
class EnhancementStatus {
  const EnhancementStatus({
    required this.enabled,
    required this.requestedPreset,
    required this.effectivePreset,
    required this.activation,
    required this.gpuTier,
    required this.preflight,
    this.runtimeSource = EnhancementRuntimeSource.none,
    this.gpuLabel = '',
    this.runtimeRootDisplay = '',
    this.resolvedSlot,
    this.bypassReason,
    this.lastError,
  });

  /// Shown by the capsule / i-T overlay when a source exceeds the envelope.
  static const String sourceOutOfRangeMessage = '当前片源超出增强范围，已自动原画直通';

  static const EnhancementStatus initial = EnhancementStatus(
    enabled: false,
    requestedPreset: EnhancementPreset.s0Passthrough,
    effectivePreset: EnhancementPreset.s0Passthrough,
    activation: EnhancementActivation.disabled,
    gpuTier: EnhancementGpuTier.unsupported,
    resolvedSlot: 0,
    preflight: EnhancementPreflightResult(
      gpuTier: EnhancementGpuTier.unsupported,
      items: <EnhancementMissingItem>[],
    ),
  );

  final bool enabled;
  final EnhancementPreset requestedPreset;

  /// Preset actually applied; S0 whenever disabled / blocked / bypassed.
  final EnhancementPreset effectivePreset;
  final EnhancementActivation activation;
  final EnhancementGpuTier gpuTier;
  final EnhancementRuntimeSource runtimeSource;
  final String gpuLabel;

  /// Sanitized runtime root for diagnostics (never a raw absolute path).
  final String runtimeRootDisplay;
  final int? resolvedSlot;
  final EnhancementPreflightResult preflight;
  final EnhancementBypassReason? bypassReason;
  final String? lastError;

  bool get isActive => activation == EnhancementActivation.active;

  bool get isBypassed => activation == EnhancementActivation.bypassed;

  bool get needsSetup =>
      activation == EnhancementActivation.notConfigured ||
      activation == EnhancementActivation.blocked;

  String get headline => switch (activation) {
    EnhancementActivation.disabled => '增强已关闭',
    EnhancementActivation.notConfigured => '未配置增强运行时',
    EnhancementActivation.blocked => '增强已回退原画直通',
    EnhancementActivation.ready => '原画直通',
    EnhancementActivation.active => '${requestedPreset.displayName} 已启用',
    EnhancementActivation.bypassed => sourceOutOfRangeMessage,
  };

  String get detail {
    switch (activation) {
      case EnhancementActivation.disabled:
        return '当前仅播放原画。';
      case EnhancementActivation.notConfigured:
        for (final item in preflight.blockingItems) {
          if (item.id == EnhancementCheckId.byorNotBound) {
            return item.hint;
          }
        }
        return preflight.blockingItems.isNotEmpty
            ? preflight.blockingItems.first.hint
            : '请在控制中心一键下载托管运行时，或导入自备（BYOR）AnimeJaNai 运行时后可启用增强。';
      case EnhancementActivation.blocked:
        final error = lastError;
        if (error != null && error.trim().isNotEmpty) {
          return error;
        }
        return preflight.blockingItems.isNotEmpty
            ? preflight.blockingItems.first.hint
            : '增强条件不满足，已安全回退原画。';
      case EnhancementActivation.ready:
        return 'S0 原画直通，不依赖增强运行时。';
      case EnhancementActivation.bypassed:
        return sourceOutOfRangeMessage;
      case EnhancementActivation.active:
        final parts = <String>[
          if (gpuLabel.trim().isNotEmpty) gpuLabel,
          if (runtimeRootDisplay.trim().isNotEmpty) runtimeRootDisplay,
        ];
        return parts.isEmpty ? '增强运行中。' : parts.join(' · ');
    }
  }
}

/// Resolves the immutable enhancement state for one media session.
///
/// Priority: disabled → S0 ready → fatal error (fail-open) → unbound BYOR →
/// preflight blocked → out-of-range bypass → missing slot → active.
/// `rangeStatus == unknown` never bypasses early; S0 is always `ready`.
EnhancementStatus resolveEnhancementStatus(EnhancementSessionInput input) {
  final preflight = evaluateEnhancementPreflight(
    EnhancementPreflightInput(
      gpu: input.gpu,
      files: input.files,
      preset: input.requestedPreset,
      byorBound: input.byorBound,
      byorVerified: input.byorVerified,
      presetSlotAvailable: input.resolvedSlot != null,
      runtimeSource: input.runtimeSource,
    ),
  );

  final error = input.lastError;
  final hasError = error != null && error.trim().isNotEmpty;

  final activation = switch ((
    input.enabled,
    input.requestedPreset,
    hasError,
    input.byorBound,
    preflight.ready,
    input.rangeStatus,
    input.resolvedSlot,
  )) {
    (false, _, _, _, _, _, _) => EnhancementActivation.disabled,
    (true, EnhancementPreset.s0Passthrough, _, _, _, _, _) =>
      EnhancementActivation.ready,
    (true, _, true, _, _, _, _) => EnhancementActivation.blocked,
    (true, _, false, false, _, _, _) =>
      EnhancementActivation.notConfigured,
    (true, _, false, true, false, _, _) => EnhancementActivation.blocked,
    (true, _, false, true, true, EnhancementRangeStatus.outOfRange, _) =>
      EnhancementActivation.bypassed,
    (true, _, false, true, true, _, null) => EnhancementActivation.blocked,
    _ => EnhancementActivation.active,
  };

  final isActive = activation == EnhancementActivation.active;
  final isBypassed = activation == EnhancementActivation.bypassed;

  return EnhancementStatus(
    enabled: input.enabled,
    requestedPreset: input.requestedPreset,
    effectivePreset:
        isActive ? input.requestedPreset : EnhancementPreset.s0Passthrough,
    activation: activation,
    gpuTier: preflight.gpuTier,
    runtimeSource: input.runtimeSource,
    gpuLabel: input.gpuLabel,
    runtimeRootDisplay: input.runtimeRootDisplay,
    resolvedSlot: input.resolvedSlot,
    preflight: preflight,
    bypassReason:
        isBypassed ? EnhancementBypassReason.sourceOutOfRange : null,
    lastError: hasError ? error : null,
  );
}