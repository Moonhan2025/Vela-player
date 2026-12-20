import 'package:vela_core/vela_core.dart';

import '../media/local_file_media_source_provider.dart';
import 'multi_source_playback_coordinator.dart';
import 'playback_session.dart';
import 'stream_open_budget.dart';
import 'stream_partition_binding.dart';
import 'stream_session_binding.dart';

export '../media/remote/auth/stream_transport.dart'
    show StreamAddressPolicy, StreamTransport;
export '../media/stream_rule_resolution.dart'
    show StreamRuleHttpClient;
export 'multi_source_playback_coordinator.dart'
    show StreamIdentityResolver;
export 'stream_open_budget.dart' show StreamOpenBudgetConfig, StreamOpenStats;
export 'stream_partition_binding.dart' show StreamPartitionBinding;
export 'stream_play_request.dart' show StreamPlayLeaseFactory;
export 'stream_session_binding.dart' show StreamPlayIntent, StreamSessionResult;

mixin StreamControllerActions {
  PlaybackSession get streamPlaybackSession;

  Future<void> openRecentEntry(RecentWatchEntry entry) =>
      streamPlaybackSession.playbackQueueCoordinator.openRecentEntry(entry);

  Future<void> removeRecentEntry(String locator) =>
      streamPlaybackSession.playbackQueueCoordinator.removeRecentEntry(locator);

  Future<void> openMediaItem(
    MediaItem item, {
    int? preferredSlot,
    bool showToast = true,
  }) => streamPlaybackSession.openMediaItem(
    item,
    preferredSlot: preferredSlot,
    showToast: showToast,
  );

  Future<MultiSourcePlaybackResult> openSeriesAction(
    String seriesCanonicalId, {
    bool? isMovie,
    bool showToast = true,
  }) => streamPlaybackSession.openSeriesAction(
    seriesCanonicalId,
    isMovie: isMovie,
    showToast: showToast,
  );

  Future<MultiSourcePlaybackResult> openLogicalEpisode(
    LogicalEpisodeKey episode, {
    int? startPositionMs,
    SourceItemRef? preferredSource,
    bool showToast = true,
    ({int positionMs, DateTime at})? legacyBookmark,
    SourceItemKey? legacySourceKey,
  }) => streamPlaybackSession.openLogicalEpisode(
    episode,
    startPositionMs: startPositionMs,
    preferredSource: preferredSource,
    showToast: showToast,
    legacyBookmark: legacyBookmark,
    legacySourceKey: legacySourceKey,
  );

  Future<StreamSessionResult> openStreamPlay(StreamPlayIntent intent) =>
      streamPlaybackSession.openStreamPlay(intent);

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
