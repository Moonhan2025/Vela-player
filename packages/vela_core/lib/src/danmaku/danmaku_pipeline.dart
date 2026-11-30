import 'package:meta/meta.dart';

/// Visual scroll or anchor behavior of a danmaku comment.
enum DanmakuMode {
  scrollRtl,
  topFixed,
  bottomFixed,
  reverseScrollLtr,
  advanced,
}

/// Immutable single danmaku comment aligned to media timeline.
@immutable
class DanmakuComment {
  const DanmakuComment({
    required this.id,
    required this.sourceId,
    required this.timestamp,
    required this.text,
    required this.mode,
    required this.colorArgb,
    this.fontSize = 25.0,
    this.isSelf = false,
  });

  final String id;
  final String sourceId;
  final Duration timestamp;
  final String text;
  final DanmakuMode mode;
  final int colorArgb;
  final double fontSize;
  final bool isSelf;
}

/// Metadata and per-source timeline shift for an attached danmaku feed.
@immutable
class DanmakuSourceInfo {
  const DanmakuSourceInfo({
    required this.sourceId,
    required this.providerName,
    required this.label,
    required this.commentCount,
    this.offset = Duration.zero,
    this.enabled = true,
  });

  final String sourceId;
  final String providerName;
  final String label;
  final int commentCount;
  final Duration offset;
  final bool enabled;
}

/// One bucket in the 120-segment high-energy danmaku heatmap bar.
@immutable
class DanmakuDensityBucket {
  const DanmakuDensityBucket({
    required this.bucketIndex,
    required this.start,
    required this.end,
    required this.count,
    required this.normalizedIntensity,
  });

  final int bucketIndex;
  final Duration start;
  final Duration end;
  final int count;
  final double normalizedIntensity;
}

/// Configurable aggressiveness for three-layer danmaku deduplication.
enum DanmakuDedupStrength {
  /// Disables all deduplication layers.
  off,

  /// Balanced exact + near-duplicate + cross-source merging (default).
  standard,

  /// Wider time windows and looser near-duplicate threshold for dense pools.
  aggressive,
}

/// Filter, deduplication, and lane density settings for [DanmakuPipeline].
@immutable
class DanmakuFilterConfig {
  const DanmakuFilterConfig({
    this.deduplicate = true,
    this.dedupStrength = DanmakuDedupStrength.standard,
    this.blockedKeywords = const <String>[],
    this.maxVisibleLanes = 10,
    this.showTop = true,
    this.showBottom = true,
    this.showScroll = true,
    this.showColored = true,
    this.showAdvanced = true,
  });

  final bool deduplicate;
  final DanmakuDedupStrength dedupStrength;
  final List<String> blockedKeywords;
  final int maxVisibleLanes;
  final bool showTop;
  final bool showBottom;
  final bool showScroll;
  final bool showColored;
  final bool showAdvanced;

  /// Effective strength honoring both the legacy [deduplicate] boolean and
  /// [dedupStrength].
  DanmakuDedupStrength get effectiveDedupStrength =>
      deduplicate ? dedupStrength : DanmakuDedupStrength.off;

  DanmakuFilterConfig copyWith({
    bool? deduplicate,
    DanmakuDedupStrength? dedupStrength,
    List<String>? blockedKeywords,
    int? maxVisibleLanes,
    bool? showTop,
    bool? showBottom,
    bool? showScroll,
    bool? showColored,
    bool? showAdvanced,
  }) {
    var nextDedup = deduplicate ?? this.deduplicate;
    var nextStrength = dedupStrength ?? this.dedupStrength;
    if (dedupStrength != null && deduplicate == null) {
      nextDedup = dedupStrength != DanmakuDedupStrength.off;
    } else if (deduplicate == true &&
        dedupStrength == null &&
        nextStrength == DanmakuDedupStrength.off) {
      nextStrength = DanmakuDedupStrength.standard;
    } else if (deduplicate == false && dedupStrength == null) {
      nextStrength = DanmakuDedupStrength.off;
    }
    return DanmakuFilterConfig(
      deduplicate: nextDedup,
      dedupStrength: nextStrength,
      blockedKeywords: blockedKeywords ?? this.blockedKeywords,
      maxVisibleLanes: maxVisibleLanes ?? this.maxVisibleLanes,
      showTop: showTop ?? this.showTop,
      showBottom: showBottom ?? this.showBottom,
      showScroll: showScroll ?? this.showScroll,
      showColored: showColored ?? this.showColored,
      showAdvanced: showAdvanced ?? this.showAdvanced,
    );
  }
}

/// Result returned when loading and merging comments for a media episode.
@immutable
class DanmakuLoadResult {
  const DanmakuLoadResult({
    required this.episodeKey,
    required this.sources,
    required this.totalMergedCount,
    required this.densityBuckets,
  });

  final String episodeKey;
  final List<DanmakuSourceInfo> sources;
  final int totalMergedCount;
  final List<DanmakuDensityBucket> densityBuckets;
}

/// Outbound comment payload for local echo and optional upstream pool sync.
@immutable
class DanmakuSendRequest {
  const DanmakuSendRequest({
    required this.episodeKey,
    required this.timestamp,
    required this.text,
    this.mode = DanmakuMode.scrollRtl,
    this.colorArgb = 0xFFFFFFFF,
    this.fontSize = 25.0,
    this.syncUpstream = false,
  });

  final String episodeKey;
  final Duration timestamp;
  final String text;
  final DanmakuMode mode;
  final int colorArgb;
  final double fontSize;
  final bool syncUpstream;
}

/// Result of posting a danmaku comment locally and optionally upstream.
@immutable
class DanmakuSendResult {
  const DanmakuSendResult({
    required this.comment,
    required this.persistedLocally,
    required this.syncedUpstream,
    this.upstreamError,
  });

  final DanmakuComment comment;
  final bool persistedLocally;
  final bool syncedUpstream;
  final String? upstreamError;
}

/// Contract 3: Multi-source danmaku aggregator, 120Hz window provider, and
/// bidirectional comment dispatcher.
///
/// Note: Any AGPL-3.0 external provider (such as `danmu_api`) MUST sit behind
/// an out-of-process sidecar boundary implemented below this interface.
abstract interface class DanmakuPipeline {
  Stream<List<DanmakuSourceInfo>> get sourcesStream;

  Future<DanmakuLoadResult> loadForEpisode({
    required String episodeKey,
    String? localSidecarPath,
    String? mediaTitle,
    int? episodeNumber,
    int heatmapSegments = 120,
  });

  /// Returns comments active around [position] within `[-lookbehind, +lookahead]`
  /// for smooth 120Hz Flutter ticker rendering.
  List<DanmakuComment> queryWindow(
    Duration position, {
    Duration lookbehind = const Duration(seconds: 8),
    Duration lookahead = const Duration(milliseconds: 500),
  });

  Future<void> setSourceOffset(String sourceId, Duration offset);

  Future<void> setSourceEnabled(String sourceId, bool enabled);

  Future<void> updateFilter(DanmakuFilterConfig config);

  Future<DanmakuSendResult> sendComment(DanmakuSendRequest request);

  Future<void> clear();

  Future<void> dispose();
}
