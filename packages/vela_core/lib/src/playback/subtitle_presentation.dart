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
