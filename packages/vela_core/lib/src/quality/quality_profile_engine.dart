import 'dart:convert';

import 'package:meta/meta.dart';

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
}

/// Returns [lastSlot] unless it points at an experimental profile, which must
/// not be restored silently when the user resumes a recent episode.
int? resolveResumeSlot(int lastSlot, List<QualitySlotSpec> slots) {
  for (final slot in slots) {
    if (slot.slotIndex == lastSlot) {
      return slot.isExperimental ? null : lastSlot;
    }
  }
  return lastSlot;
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
