import 'package:vela_core/vela_core.dart';

import '../media/bangumi/index.dart';
import 'multi_source_playback_coordinator.dart';
import 'playback_orchestrator/playback_launch_intent.dart';
import 'playback_session.dart';
import 'stream_play/index.dart';
import 'stream_partition_binding.dart';

export 'stream_play/index.dart'
    show StreamAddressPolicy, StreamTransport, StreamRuleHttpClient,
        StreamOpenBudgetConfig, StreamOpenStats, StreamPlayLeaseFactory;
export 'multi_source_playback_coordinator.dart'
    show StreamIdentityResolver;
export 'stream_partition_binding.dart' show StreamPartitionBinding;
export 'stream_session_binding.dart' show StreamPlayIntent, StreamSessionResult;

mixin StreamControllerActions {
  PlaybackSession get streamPlaybackSession;

  Future<void> openRecentEntry(RecentWatchEntry entry) =>
      streamPlaybackSession.playbackQueueCoordinator.openRecentEntry(entry);

  Future<void> removeRecentEntry(String locator, {RecentWatchEntry? expected}) =>
      streamPlaybackSession.playbackQueueCoordinator.removeRecentEntry(locator, expected: expected);

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => streamPlaybackSession.launch(PlaybackLaunchIntent.media(
    item, preferredSlot: preferredSlot, showToast: showToast,
  ));

  Future<MultiSourcePlaybackResult> openSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    bool showToast = true,
  }) => streamPlaybackSession.launch(PlaybackLaunchIntent.series(
    seriesCanonicalId, isMovie: isMovie, showToast: showToast,
  ));

  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool lockSource = false,
    bool showToast = true,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
  }) => streamPlaybackSession.launch(PlaybackLaunchIntent.episode(
    episode,
    startPositionMs: startPositionMs,
    preferredSource: preferredSource,
    lockSource: lockSource,
    showToast: showToast,
    legacyBookmark: legacyBookmark,
    legacySourceKey: legacySourceKey,
  ));

  Future<StreamSessionResult> openStreamPlay(StreamPlayIntent intent) =>
      streamPlaybackSession.launch(intent);

  // The detail page only needs evidence from the selection and cached roads.
  StreamPlayIntent? get lastStreamIntent => streamPlaybackSession.streamSessionBinding.lastIntent;
  List<StreamRuleChapterRoad>? cachedStreamRoads(String id) =>
      streamPlaybackSession.streamSessionBinding.roads[id];

  Duration get streamConfigDuration =>
      streamPlaybackSession.streamSessionBinding.lastConfigDuration;

  Duration get streamSearchDuration =>
      streamPlaybackSession.streamSessionBinding.lastSearchDuration;

  StreamOpenStats? get streamLastStats =>
      streamPlaybackSession.streamSessionBinding.lastStats;

  Future<StreamSessionResult> retryStreamPlay() =>
      streamPlaybackSession.retryStreamPlay();

  void cancelPendingStreamPlay() => streamPlaybackSession.cancelPendingStreamPlay();

  StreamPartitionBinding get streamPartitionBinding =>
      streamPlaybackSession.streamPartitionBindingRef;

  Future<MultiSourcePlaybackResult> switchEpisodeSource(
    SourceItemRef source, {
    bool showToast = true,
  }) => streamPlaybackSession.multiSourcePlaybackCoordinator.switchActiveSource(
    source,
    showToast: showToast,
  );

  Future<void> playPreviousLocalEpisode() =>
      streamPlaybackSession.playbackQueueCoordinator.playPreviousLocalEpisode();

  Future<void> playNextLocalEpisode({
    bool silent = false,
    bool respectSkipNonMainFeature = false,
  }) => streamPlaybackSession.playbackQueueCoordinator.playNextLocalEpisode(
    silent: silent,
    respectSkipNonMainFeature: respectSkipNonMainFeature,
  );

  Future<void> playLocalQueueIndex(int index) =>
      streamPlaybackSession.playbackQueueCoordinator.playLocalQueueIndex(index);
}
