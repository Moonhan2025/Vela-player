import 'enhancement_preferences.dart' show QualityTierLabels;
import 'quality_profile_engine.dart';

/// User-facing enhancement preset ladder.
///
/// `S0` is always available and never touches the enhancement runtime.
/// `S1`–`S3` require a bound runtime; upstream `nc_test_only` /
/// test-only slots are never part of this ladder.
enum EnhancementPreset { s0Passthrough, s1UpscaleRife, s2AjiBalanced, s3RifeOnly }

extension EnhancementPresetInfo on EnhancementPreset {
  int get index => EnhancementPreset.values.indexOf(this);

  String get shortLabel => switch (this) {
    EnhancementPreset.s0Passthrough => 'S0',
    EnhancementPreset.s1UpscaleRife => 'S1',
    EnhancementPreset.s2AjiBalanced => 'S2',
    EnhancementPreset.s3RifeOnly => 'S3',
  };

  String get displayName => switch (this) {
    EnhancementPreset.s0Passthrough => QualityTierLabels.passthrough,
    EnhancementPreset.s1UpscaleRife => QualityTierLabels.dualEngine,
    EnhancementPreset.s2AjiBalanced => QualityTierLabels.upscale,
    EnhancementPreset.s3RifeOnly => QualityTierLabels.interpolate,
  };

  /// Whether this preset needs a mounted AnimeJaNai / TensorRT runtime.
  bool get requiresRuntime => this != EnhancementPreset.s0Passthrough;

  bool get usesUpscale =>
      this == EnhancementPreset.s1UpscaleRife ||
      this == EnhancementPreset.s2AjiBalanced;

  bool get usesRife =>
      this == EnhancementPreset.s1UpscaleRife ||
      this == EnhancementPreset.s3RifeOnly;
}

/// Maps an [EnhancementPreset] onto a configured `animejanai.conf` slot.
abstract final class EnhancementPresetResolver {
  /// Returns the slot index for [preset], or `null` when no compatible
  /// non-experimental slot exists.
  ///
  /// - `S0` always resolves to `0` (passthrough is built into `@aji`).
  /// - `S1` picks the first flagship slot (upscale + RIFE).
  /// - `S2` picks the first upscale-only slot whose name mentions `v3.1` or
  ///   `balanced` (case-insensitive).
  /// - `S3` picks the first interpolation-only slot (RIFE without upscale).
  ///
  /// Experimental / `nc_test_only` / test-only slots are excluded, and the
  /// scan is ordered by [QualitySlotSpec.slotIndex] for determinism.
  static int? resolveSlot({
    required EnhancementPreset preset,
    required List<QualitySlotSpec> slots,
  }) {
    if (preset == EnhancementPreset.s0Passthrough) {
      return 0;
    }

    final ordered = <QualitySlotSpec>[...slots]
      ..sort((a, b) => a.slotIndex.compareTo(b.slotIndex));

    for (final slot in ordered) {
      if (_isExcluded(slot)) {
        continue;
      }
      switch (preset) {
        case EnhancementPreset.s1UpscaleRife:
          if (slot.tier == QualityTier.flagship &&
              slot.usesUpscale &&
              slot.usesRife) {
            return slot.slotIndex;
          }
          break;
        case EnhancementPreset.s2AjiBalanced:
          if (slot.tier == QualityTier.upscaleOnly &&
              slot.usesUpscale &&
              !slot.usesRife &&
              _isBalancedName(slot.name)) {
            return slot.slotIndex;
          }
          break;
        case EnhancementPreset.s3RifeOnly:
          if (slot.tier == QualityTier.interpolationOnly &&
              slot.usesRife &&
              !slot.usesUpscale) {
            return slot.slotIndex;
          }
          break;
        case EnhancementPreset.s0Passthrough:
          return 0;
      }
    }
    return null;
  }

  static bool _isBalancedName(String name) {
    final normalized = _normalize(name);
    return normalized.contains('v31') || normalized.contains('balanced');
  }

  static bool _isExcluded(QualitySlotSpec slot) {
    if (slot.isExperimental) {
      return true;
    }
    final normalized = _normalize(slot.name);
    return normalized.contains('nctestonly') || normalized.contains('testonly');
  }

  static String _normalize(String name) =>
      name.toLowerCase().replaceAll(RegExp('[^a-z0-9]+'), '');
}
