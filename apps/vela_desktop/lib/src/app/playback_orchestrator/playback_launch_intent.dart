import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../config/index.dart' show VelaNetworkSettingsStore;
import '../../media/bangumi/index.dart';
import '../stream_play/index.dart';
import 'source_admission.dart' show MultiSourcePlaybackResult;

enum StreamSessionOutcome { opened, failed, cancelled, superseded, selectionRequired }

enum StreamSourceMode { localFirst, onlineOnly, localOnly }

@immutable
final class StreamSessionResult {
  const StreamSessionResult({required this.outcome, this.message, this.openedSource, this.stats});

  final StreamSessionOutcome outcome;
  final String? message;
  final SourceItemRef? openedSource;
  final StreamOpenStats? stats;

  bool get opened => outcome == StreamSessionOutcome.opened;
}

/// T is fixed by each variant. The online variant is the existing immutable
/// intent itself so that callbacks, scope and prefetch identity survive launch.
@immutable
sealed class PlaybackLaunchIntent<T> {
  const PlaybackLaunchIntent();

  static const media = MediaLaunch.new;
  static const series = SeriesLaunch.new;
  static const episode = EpisodeLaunch.new;
  static const online = StreamPlayIntent.new;
}

final class MediaLaunch extends PlaybackLaunchIntent<void> {
  const MediaLaunch(this.item, {this.preferredSlot, this.showToast = true, this.recent, this.localQueue});
  final MediaItem item;
  final RecentWatchEntry? recent;
  final PlaybackQueue? localQueue;
  final int? preferredSlot;
  final bool showToast;
}

final class SeriesLaunch extends PlaybackLaunchIntent<MultiSourcePlaybackResult> {
  const SeriesLaunch(this.id, {this.isMovie, this.showToast = true});
  final String id;
  final bool? isMovie;
  final bool showToast;
}

final class EpisodeLaunch extends PlaybackLaunchIntent<MultiSourcePlaybackResult> {
  const EpisodeLaunch(
    this.episode, {
    this.startPositionMs,
    this.preferredSource,
    this.lockSource = false,
    this.showToast = true,
    this.legacyBookmark,
    this.legacySourceKey,
    this.automatic = false,
  });
  final LogicalEpisodeKey episode;
  final int? startPositionMs;
  final SourceItemRef? preferredSource;
  final bool lockSource;
  final bool showToast;
  final ({int positionMs, DateTime at})? legacyBookmark;
  final SourceItemKey? legacySourceKey;
  final bool automatic;
}

@immutable
final class StreamPlayIntent extends PlaybackLaunchIntent<StreamSessionResult> {
  StreamPlayIntent({
    required this.workId,
    required List<StreamPlayChapter> chapters,
    required this.selectedEpisode,
    required List<CompiledStreamRule> rules,
    this.sourceMode = StreamSourceMode.onlineOnly,
    this.initialLocalTarget,
    this.autoSelectSource = true,
    this.manualRuleId,
    this.useSeasonNumbering,
    this.manualRoadName,
    this.manualRoadIndex,
    this.manualWorkKeyword,
    this.manualWorkIndex,
    this.manualWorkItem,
    this.explicitNearbyAttempt = false,
    this.automatic = false,
    this.isPlaying = false,
    this.startPositionMs,
    this.onVerifiedPlayback,
    this.recentResumeGuard,
    this.detailScope,
    this.readEnabledRules,
    int? ruleNetworkRevision,
  }) : ruleNetworkRevision = ruleNetworkRevision ?? VelaNetworkSettingsStore.instance.ruleNetworkRevision,
       chapters = List<StreamPlayChapter>.unmodifiable(chapters),
       rules = List<CompiledStreamRule>.unmodifiable(rules);

  // Only applies to the pending detail open. A confirmed playback owns its
  // own lifecycle, including subsequent queue navigation.
  final ({BangumiDiscoveryScope scope, Listenable changes, bool Function() isScopeStillValid})? detailScope;
  final int ruleNetworkRevision;
  final Future<List<CompiledStreamRule>?> Function()? readEnabledRules;

  final String workId;
  final List<StreamPlayChapter> chapters;
  final LogicalEpisodeKey selectedEpisode;
  final List<CompiledStreamRule> rules;
  final StreamSourceMode sourceMode;
  final ({LogicalEpisodeKey episode, SourceItemRef source})? initialLocalTarget;
  final bool autoSelectSource;
  final String? manualRuleId;
  final bool? useSeasonNumbering;
  final String? manualRoadName;
  final int? manualRoadIndex;
  final String? manualWorkKeyword;
  final int? manualWorkIndex;
  final StreamRuleSearchItem? manualWorkItem;
  final bool explicitNearbyAttempt;
  final bool automatic;
  final bool isPlaying;
  final int? startPositionMs;

  /// Called only after the backend reports real advancing output for the
  /// opened stream; never on open-request completion or handoff acceptance.
  final Future<void> Function(String ruleId, String ruleVersion, Uri outputUri)? onVerifiedPlayback;

  /// Optional recent-entry guard evaluated against the resolved stream
  /// identity before handoff. Returning a non-empty message aborts the open.
  final Future<String?> Function(StreamIdentity identity)? recentResumeGuard;
}
