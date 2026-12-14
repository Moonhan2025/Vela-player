import 'dart:math' as math;

import 'package:meta/meta.dart';

import '../json_fields.dart';
import 'player_backend.dart';

@immutable
final class SubtitlePresentationConfig {
  const SubtitlePresentationConfig({
    double scale = 1.0,
    int verticalPos = 100,
    this.autoLoadSiblingFonts = true,
  }) : scale = scale != scale
           ? 1.0
           : scale < minScale
           ? minScale
           : scale > maxScale ? maxScale : scale,
       verticalPos = verticalPos < minVerticalPos
           ? minVerticalPos
           : verticalPos > maxVerticalPos ? maxVerticalPos : verticalPos;

  static const double minScale = 0.5;
  static const double maxScale = 2.0;
  static const int minVerticalPos = 0;
  static const int maxVerticalPos = 150;
  static const SubtitlePresentationConfig defaults = SubtitlePresentationConfig();

  final double scale;
  final int verticalPos;
  final bool autoLoadSiblingFonts;

  Map<String, Object?> toJson() => <String, Object?>{
    'scale': scale,
    'verticalPos': verticalPos,
    'autoLoadSiblingFonts': autoLoadSiblingFonts,
  };

  factory SubtitlePresentationConfig.fromJson(Object? raw) {
    if (raw is! Map<Object?, Object?>) return defaults;
    return SubtitlePresentationConfig(
      scale: jsonDouble(raw['scale'], minScale, maxScale) ?? defaults.scale,
      verticalPos: jsonInt(raw['verticalPos']) ?? defaults.verticalPos,
      autoLoadSiblingFonts:
          jsonBool(raw['autoLoadSiblingFonts']) ?? defaults.autoLoadSiblingFonts,
    );
  }

  SubtitlePresentationConfig copyWith({
    double? scale,
    int? verticalPos,
    bool? autoLoadSiblingFonts,
  }) => SubtitlePresentationConfig(
    scale: scale ?? this.scale,
    verticalPos: verticalPos ?? this.verticalPos,
    autoLoadSiblingFonts: autoLoadSiblingFonts ?? this.autoLoadSiblingFonts,
  );

  @override
  bool operator ==(Object other) =>
      other is SubtitlePresentationConfig &&
      scale == other.scale &&
      verticalPos == other.verticalPos &&
      autoLoadSiblingFonts == other.autoLoadSiblingFonts;

  @override
  int get hashCode => Object.hash(scale, verticalPos, autoLoadSiblingFonts);
}

/// Resolves an explicit secondary track ID against the current subtitle list.
String? resolveActiveSecondarySubtitleTrackId({
  required Object? secondarySid,
  required Iterable<TrackInfo> tracks,
}) {
  final id = switch (secondarySid) {
    int() => secondarySid,
    String() => int.tryParse(secondarySid.trim(), radix: 10),
    _ => null,
  };
  if (id == null || id <= 0) return null;

  for (final track in tracks) {
    if (track.type == TrackType.subtitle &&
        int.tryParse(track.id, radix: 10) == id) {
      return track.id;
    }
  }
  return null;
}

/// Decision outcome for ruling 2A safe subtitle avoidance.
enum SubtitleAvoidanceDecisionKind {
  allowShift,
  skipAssOrSsa,
  skipGraphical,
  skipPositionedTag,
  skipHardcodedOrUnknown,
  skipDisabled,
}

/// Immutable assessment describing whether a subtitle track may be shifted
/// above an occluded bottom OSD and by how many additional pixels.
@immutable
final class SubtitleAvoidanceAssessment {
  const SubtitleAvoidanceAssessment({
    required this.decision,
    this.additionalMarginPx = 0,
  }) : isSafeToShift = decision == SubtitleAvoidanceDecisionKind.allowShift;

  final SubtitleAvoidanceDecisionKind decision;
  final bool isSafeToShift;
  final int additionalMarginPx;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SubtitleAvoidanceAssessment &&
          decision == other.decision &&
          isSafeToShift == other.isSafeToShift &&
          additionalMarginPx == other.additionalMarginPx;

  @override
  int get hashCode => Object.hash(decision, isSafeToShift, additionalMarginPx);
}

/// Ruling 2A pure-Dart subtitle avoidance policy:
/// - Entire ASS/SSA tracks are always skipped (`skipAssOrSsa`).
/// - Graphical/bitmap subtitles (PGS, VobSub, etc.) are skipped.
/// - Positioned override tags (`\pos(`, `\move(`, `\an`) are skipped.
/// - Hardcoded or unknown codecs fail closed (`skipHardcodedOrUnknown`).
/// - Only explicit safe bottom-text codecs are shifted.
abstract final class SubtitleAvoidancePolicy {
  static const Set<String> _safeTextCodecs = <String>{
    'subrip',
    'srt',
    'webvtt',
    'vtt',
    'mov_text',
    'text',
    'utf8',
    'plain',
    's_text/utf8',
    's_text/srt',
    's_text/webvtt',
  };

  static final RegExp _assSsaCodecRegex = RegExp(
    r'(?:^|[^a-z0-9])(ass|ssa|substation|substation_alpha)(?:[^a-z0-9]|$)',
  );
  static final RegExp _graphicalCodecRegex = RegExp(
    r'(?:^|[^a-z0-9])(hdmv_pgs_subtitle|pgs|pgssub|dvd_subtitle|dvdsub|vobsub|dvb_subtitle|dvbsub|xsub|bitmap|s_hdmv/pgs|s_vobsub)(?:[^a-z0-9]|$)',
  );
  static final RegExp _positionedTagRegex = RegExp(
    r'\\(?:pos\s*\(|move\s*\(|an(?:\d|[^a-zA-Z]|$))',
    caseSensitive: false,
  );

  static SubtitleAvoidanceAssessment evaluateTrack(
    TrackInfo? track, {
    bool enabled = true,
    String? sampleEventText,
    int osdOccludedHeightPx = 0,
    int userBaselineMarginPx = 0,
    int safeGapPx = 12,
  }) {
    if (!enabled) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipDisabled,
      );
    }
    if (track == null || track.type != TrackType.subtitle) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipHardcodedOrUnknown,
      );
    }

    final codec = track.codec?.trim().toLowerCase() ?? '';
    if (codec.isEmpty || codec == 'unknown') {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipHardcodedOrUnknown,
      );
    }
    if (_assSsaCodecRegex.hasMatch(codec)) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipAssOrSsa,
      );
    }
    if (_graphicalCodecRegex.hasMatch(codec)) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipGraphical,
      );
    }
    if (!_safeTextCodecs.contains(codec)) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipHardcodedOrUnknown,
      );
    }
    if (sampleEventText != null &&
        _positionedTagRegex.hasMatch(sampleEventText)) {
      return const SubtitleAvoidanceAssessment(
        decision: SubtitleAvoidanceDecisionKind.skipPositionedTag,
      );
    }

    return SubtitleAvoidanceAssessment(
      decision: SubtitleAvoidanceDecisionKind.allowShift,
      additionalMarginPx: computeAdditionalMarginPx(
        osdOccludedHeightPx: osdOccludedHeightPx,
        userBaselineMarginPx: userBaselineMarginPx,
        safeGapPx: safeGapPx,
      ),
    );
  }

  /// Computes only the remaining vertical margin gap beyond
  /// [userBaselineMarginPx] so manual user offsets are preserved without
  /// double-stacking.
  static int computeAdditionalMarginPx({
    required int osdOccludedHeightPx,
    required int userBaselineMarginPx,
    int safeGapPx = 12,
  }) {
    if (osdOccludedHeightPx <= 0) return 0;
    final safeGap = safeGapPx < 0 ? 0 : safeGapPx;
    final baseline = userBaselineMarginPx < 0 ? 0 : userBaselineMarginPx;
    return math.max(0, osdOccludedHeightPx + safeGap - baseline);
  }
}
