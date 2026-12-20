import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/local_file_media_source_provider.dart';
import '../../media/stream_rule_adapter.dart';
import '../stream_next_episode_prefetcher.dart' show StreamPlayChapter;
import '../stream_open_budget.dart';

enum StreamSessionOutcome { opened, failed, cancelled, superseded, selectionRequired }

@immutable
final class StreamSessionResult {
  const StreamSessionResult({required this.outcome, this.message, this.openedSource, this.stats});

  final StreamSessionOutcome outcome;
  final String? message;
  final SourceItemRef? openedSource;
  final StreamOpenStats? stats;

  bool get opened => outcome == StreamSessionOutcome.opened;
}

@immutable
final class StreamPlayIntent {
  StreamPlayIntent({
    required this.workId,
    required List<StreamPlayChapter> chapters,
    required this.selectedEpisode,
    required List<CompiledStreamRule> rules,
    this.autoSelectSource = true,
    this.manualRuleId,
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
  }) : chapters = List<StreamPlayChapter>.unmodifiable(chapters),
       rules = List<CompiledStreamRule>.unmodifiable(rules);

  final String workId;
  final List<StreamPlayChapter> chapters;
  final LogicalEpisodeKey selectedEpisode;
  final List<CompiledStreamRule> rules;
  final bool autoSelectSource;
  final String? manualRuleId;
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

const String kStreamRecentLocatorPrefix = 'vela-stream://';

bool isStreamRecentLocator(String locator) => locator.startsWith(kStreamRecentLocatorPrefix);

String encodeStreamRecentLocator(LogicalEpisodeKey episode) =>
    '$kStreamRecentLocatorPrefix'
    '${Uri.encodeComponent(episode.resolvedSeriesId)}/'
    '${Uri.encodeComponent(episode.episodeKey)}';

({String seriesId, String episodeKey})? parseStreamRecentLocator(String locator) {
  if (!isStreamRecentLocator(locator)) return null;
  final rest = locator.substring(kStreamRecentLocatorPrefix.length);
  if (rest.isEmpty || rest.contains('?') || rest.contains('#')) return null;
  final split = rest.indexOf('/');
  if (split <= 0 || split >= rest.length - 1) return null;
  if (rest.indexOf('/', split + 1) >= 0) return null;
  try {
    final seriesId = Uri.decodeComponent(rest.substring(0, split)).trim();
    final episodeKey = Uri.decodeComponent(rest.substring(split + 1)).trim();
    if (!LogicalEpisodeKey.isValid(seriesId, episodeKey)) return null;
    return (seriesId: seriesId, episodeKey: episodeKey);
  } catch (_) {
    return null;
  }
}

/// Stream history uses the existing JSON slots for work and episode.
/// A legacy displayTitle alone is never evidence of the work name.
extension StreamRecentTitles on RecentWatchEntry {
  StreamWatchTitles get streamTitles => StreamWatchTitles(
    seriesTitle: bangumiChineseTitle,
    episodeTitle: displayTitle,
  );

  String? get seriesTitle => streamTitles.seriesTitle;
  String get episodeTitle => streamTitles.episodeTitle;

  BangumiSubjectCandidate streamSubject(int subjectId, {String? coverUrl}) {
    final title = seriesTitle ?? '在线番剧';
    return BangumiSubjectCandidate(
      id: subjectId, name: title, nameCn: title, coverUrl: coverUrl,
    );
  }
}
