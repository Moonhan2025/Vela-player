import 'package:meta/meta.dart';

import 'media_display_info.dart';

enum EpisodeFeatureCategory { mainFeature, nonMainFeature }

@immutable
final class EpisodeFeatureClassification {
  const EpisodeFeatureClassification({
    required this.category,
    this.matchedToken,
  });

  final EpisodeFeatureCategory category;
  final String? matchedToken;

  bool get isNonMainFeature => category == EpisodeFeatureCategory.nonMainFeature;
  bool get isMainFeature => category == EpisodeFeatureCategory.mainFeature;
}

abstract final class EpisodeFeatureFilter {
  /// Classifies the basename with the same rules as [MediaTitleSanitizer].
  static EpisodeFeatureClassification classify(String rawPathOrFileName) {
    final token = matchFilenameFeatureToken(rawPathOrFileName);
    return EpisodeFeatureClassification(
      category: token == null
          ? EpisodeFeatureCategory.mainFeature
          : EpisodeFeatureCategory.nonMainFeature,
      matchedToken: token,
    );
  }

  static bool isNonMainFeature(String rawPathOrFileName) =>
      classify(rawPathOrFileName).isNonMainFeature;
}
