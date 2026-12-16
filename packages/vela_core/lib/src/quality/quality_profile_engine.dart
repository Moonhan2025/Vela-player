import 'dart:convert';

import 'package:meta/meta.dart';

import 'custom_enhancement_slot.dart';

/// Inference backend used by a quality chain or AnimeJaNai slot.
enum QualityBackendKind {
  passthrough,
  tensorRt,
  directMl,
  glsl,
}

/// Semantic quality tier exposed to UI selectors and Auto-Tuner.
enum QualityTier {
  passthrough,
  energySaving,
  upscaleOnly,
  interpolationOnly,
  flagship,
  custom,
}

/// Describes one configured quality / AnimeJaNai slot parsed from profile config.
@immutable
class QualitySlotSpec {
  const QualitySlotSpec({
    required this.slotIndex,
    required this.name,
    required this.tier,
    required this.backend,
    this.usesUpscale = false,
    this.usesRife = false,
    this.rifeFactor = 1.0,
    this.minResolution,
    this.maxResolution,
    this.isExperimental = false,
    this.customSlotId,
    this.isPurePostProcess = false,
    this.speedPolicy = CustomSlotSpeedPolicy.followGlobalLock,
  });

  final int slotIndex;
  final String name;
  final QualityTier tier;
  final QualityBackendKind backend;
  final bool usesUpscale;
  final bool usesRife;
  final double rifeFactor;
  final String? minResolution;
  final String? maxResolution;

  /// Test-only/experimental profile; never auto-restored on resume.
  final bool isExperimental;
  final String? customSlotId;
  final bool isPurePostProcess;
  final CustomSlotSpeedPolicy speedPolicy;
}

/// Resolves the slot to restore when resuming a recent episode.
///
/// Order of rules:
/// 1. Experimental profiles are never restored silently (`null` keeps the
///    currently active slot).
/// 2. A persisted slot that no longer exists in the loaded profile converges
///    to slot `0` (passthrough safe state) instead of failing open — sending
///    `vf-command aji slot <unknown>` would make `mpv` disable `@aji`.
int? resolveResumeSlot(int lastSlot, List<QualitySlotSpec> slots) {
  for (final slot in slots) {
    if (slot.slotIndex == lastSlot) {
      return slot.isExperimental ? null : lastSlot;
    }
  }
  return 0;
}

/// Runtime paths required to mount and control `@aji:animejanai`.
@immutable
class QualityRuntimeConfig {
  const QualityRuntimeConfig({
    required this.ajiDllPath,
    required this.animejanaiConfPath,
    required this.modelDir,
    required this.rifeModelDir,
    required this.statsLogPath,
  });

  final String ajiDllPath;
  final String animejanaiConfPath;
  final String modelDir;
  final String rifeModelDir;
  final String statsLogPath;
}

/// Outcome of switching or rebuilding a quality slot.
@immutable
class QualitySwitchResult {
  const QualitySwitchResult({
    required this.targetSlot,
    required this.succeeded,
    required this.elapsedMs,
    this.rebuiltFilterChain = false,
    this.appliedRifeSync = false,
    this.errorMessage,
  });

  final int targetSlot;
  final bool succeeded;
  final int elapsedMs;
  final bool rebuiltFilterChain;
  final bool appliedRifeSync;
  final String? errorMessage;
}

/// Stage 2 Auto-Tuner recommendation based on frame timing and drop rate.
@immutable
class AutoTuneRecommendation {
  const AutoTuneRecommendation({
    required this.recommendedSlot,
    required this.tier,
    required this.reason,
    required this.estimatedHeadroomMs,
  });

  final int recommendedSlot;
  final QualityTier tier;
  final String reason;
  final double estimatedHeadroomMs;
}

/// Shared pure-Dart `mpv` filter option escaping helpers.
abstract final class MpvOptionCodec {
  /// Escapes a file system path using `mpv`'s `%<utf8_bytes>%<path>` syntax so
  /// Windows drive letters (`C:/...`) do not split `key=value` filter options.
  static String escapeLengthPrefixedPath(String path) {
    final unified = path.replaceAll('\\', '/');
    final byteLength = utf8.encode(unified).length;
    return '%$byteLength%$unified';
  }

  /// Builds the full `@aji:animejanai:...` `vf` property string for [slot].
  static String buildAnimeJaNaiVfSpec(
    QualityRuntimeConfig config, {
    required int slot,
  }) {
    return (StringBuffer('@aji:animejanai')
          ..write(':lib=${escapeLengthPrefixedPath(config.ajiDllPath)}')
          ..write(':conf=${escapeLengthPrefixedPath(config.animejanaiConfPath)}')
          ..write(':model-dir=${escapeLengthPrefixedPath(config.modelDir)}')
          ..write(
            ':rife-model-dir=${escapeLengthPrefixedPath(config.rifeModelDir)}',
          )
          ..write(':stats=${escapeLengthPrefixedPath(config.statsLogPath)}')
          // AJI drains precomputed frames even after a slot change. Submit
          // only the current frame so RIFE never receives a queued 4K frame
          // from the previous upscale-only slot.
          ..write(':queue-depth=1')
          ..write(':slot=$slot'))
        .toString();
  }
}

/// Mirrors `animejanai_rife_sync.lua` property coupling rules.
abstract final class RifeSyncPolicy {
  /// Returns the exact `mpv` property pairs required for RIFE vs non-RIFE slots.
  static Map<String, String> propertiesFor({required bool isRifeEnabled}) {
    if (isRifeEnabled) {
      return const <String, String>{
        'video-sync': 'audio',
        'interpolation': 'no',
      };
    }
    return const <String, String>{
      'video-sync': 'display-resample',
      'interpolation': 'yes',
      'tscale': 'oversample',
    };
  }
}

/// Pure speed-lock policy shared by the controller gate and the UI.
///
/// First-version semantics: any active slot other than `0` counts as
/// "enhancement active" (no per-tier distinction). While locked, playback
/// faster than `1.0x` is clamped back to `1.0x`; slower rates stay allowed.
abstract final class SpeedLockPolicy {
  /// Conservative cumulative drop thresholds for the once-per-session
  /// "speed + enhancement may drop frames" warning (M3 steady-state red line
  /// is `frame-drop-count <= 2` over 157s, so 30/10 is far beyond normal).
  static const int frameDropWarningThreshold = 30;
  static const int decoderFrameDropWarningThreshold = 10;

  /// Whether faster-than-realtime playback is currently locked.
  static bool isLocked({
    required int activeSlot,
    required bool allowSpeedWithEnhancement,
  }) {
    return activeSlot != 0 && !allowSpeedWithEnhancement;
  }

  static bool isLockedForSlot({
    required int activeSlot,
    required bool allowSpeedWithEnhancement,
    bool isPurePostProcess = false,
    CustomSlotSpeedPolicy speedPolicy = CustomSlotSpeedPolicy.followGlobalLock,
  }) => switch (speedPolicy) {
    CustomSlotSpeedPolicy.alwaysLock1x => true,
    CustomSlotSpeedPolicy.allowSpeed => false,
    CustomSlotSpeedPolicy.followGlobalLock => !isPurePostProcess &&
        isLocked(
          activeSlot: activeSlot,
          allowSpeedWithEnhancement: allowSpeedWithEnhancement,
        ),
  };

  /// Clamps a user-requested [rate] to `1.0` when the lock is engaged and the
  /// request is faster than realtime; other rates pass through untouched.
  static double clampRate(
    double rate, {
    required int activeSlot,
    required bool allowSpeedWithEnhancement,
  }) {
    if (isLocked(
          activeSlot: activeSlot,
          allowSpeedWithEnhancement: allowSpeedWithEnhancement,
        ) &&
        rate > 1.0) {
      return 1.0;
    }
    return rate;
  }

  /// Whether the once-per-session drop warning should fire now: the user
  /// explicitly allowed speed with enhancement, an enhancement slot is
  /// active, playback is actually faster than `1.0x`, telemetry crossed a
  /// conservative threshold, and no warning was shown yet this session.
  static bool shouldWarnSpeedDrops({
    required int activeSlot,
    required bool allowSpeedWithEnhancement,
    required double rate,
    required int frameDropCount,
    required int decoderFrameDropCount,
    required bool alreadyWarned,
  }) {
    if (alreadyWarned ||
        !allowSpeedWithEnhancement ||
        activeSlot == 0 ||
        rate <= 1.0) {
      return false;
    }
    return frameDropCount >= frameDropWarningThreshold ||
        decoderFrameDropCount >= decoderFrameDropWarningThreshold;
  }
}

/// Contract 2: Quality preset, AnimeJaNai slot switching, and Auto-Tuner engine.
abstract interface class QualityProfileEngine {
  List<QualitySlotSpec> get availableSlots;

  int get activeSlot;

  bool get isFilterAttached;

  bool get isFilterFailed;

  Stream<int> get activeSlotStream;

  Future<List<QualitySlotSpec>> loadProfile(QualityRuntimeConfig config);

  /// Switches to [slotIndex] via `vf-command aji slot <slotIndex>`, rebuilding
  /// the `@aji` filter chain only if detached or previously disabled by `mpv`.
  Future<QualitySwitchResult> switchSlot(int slotIndex);

  Future<QualitySwitchResult> rebuildFilterChain(int slotIndex);

  /// Marks the active filter chain as failed (for example after observing
  /// `Disabling filter aji because it has failed` in `mpv` logs).
  void markFilterFailed();

  /// Evaluates current telemetry and recommends a safe slot reserving headroom
  /// for the 120Hz danmaku overlay.
  Future<AutoTuneRecommendation?> recommendSlotForDevice({
    required int sourceWidth,
    required int sourceHeight,
    required double sourceFps,
    double targetOverlayFps = 120.0,
  });

  Future<void> dispose();
}
