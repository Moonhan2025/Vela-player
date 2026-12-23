import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../../media/bangumi_search_client.dart' show BangumiDiscoveryScope;
import '../../media/local_file_media_source_provider.dart';
import '../../media/stream_rule_adapter.dart';
import '../../quality/network_settings.dart';
import '../stream_next_episode_prefetcher.dart' show StreamPlayChapter;
import '../stream_open_budget.dart';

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

@immutable
final class StreamPlayIntent {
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

/// A complete alignment supplies the season ordinal for cumulative numbering.
/// An unknown season cannot be used to infer an offset.
int? provisionalResumeNumber(int? season, int? number, int? absolute, int? ordinal) {
  if (number == null || number <= 0 || (absolute ?? number) != number) return null;
  if (ordinal == null || ordinal == number) return number;
  if (season == null || season < 2 || absolute == null || ordinal <= 0 || ordinal > number) return null;
  return ordinal;
}

String provisionalEpisodeKey(String workId, int? season, int episode, {bool movie = false}) {
  final subject = streamWorkSubjectId(workId);
  if (episode <= 0 || movie && episode != 1 ||
      (season != null && season <= 0) ||
      (subject == null && !RegExp(r'^stream:v1:[a-f0-9]{24}$').hasMatch(workId))) {
    throw ArgumentError('Invalid provisional episode');
  }
  final work = subject != null ? 'b$subject' : 'w${workId.substring('stream:v1:'.length)}';
  return 'provisional:v1:$work:s${season ?? 'u'}:${movie ? 'movie' : 'main'}:$episode';
}

({int? season, int number, bool movie})? provisionalEpisode(String series, String key) {
  final match = RegExp(r'^provisional:v1:(b[1-9]\d*|w[0-9a-f]{24}):s(u|[1-9]\d*):(main|movie):([1-9]\d*)$')
      .firstMatch(key);
  if (match == null) return null;
  final owner = match[1]!;
  final expected = owner.startsWith('b')
      ? 'bangumi:${owner.substring(1)}'
      : 'stream:v1:${owner.substring(1)}';
  final movie = match[3] == 'movie';
  final n = int.tryParse(match[4]!);
  if (movie && n != 1) return null;
  final season = int.tryParse(match[2]!);
  if (series != expected || n == null || (season == null && match[2] != 'u')) return null;
  return (season: season, number: n, movie: movie);
}

int? streamWorkSubjectId(String workId) {
  final match = RegExp(r'^bangumi:([1-9]\d*)$').firstMatch(workId);
  return int.tryParse(match?[1] ?? '');
}

String? streamWorkTitle(Object? value) {
  if (value is! String) return null;
  final name = value.trim();
  if (name.isEmpty || name == '在线番剧' || name == '未命名作品' ||
      RegExp(r'^Bangumi #\d+$').hasMatch(name)) {
    return null;
  }
  return name;
}

String? streamSubjectTitle(BangumiSubjectCandidate subject) =>
    streamWorkTitle(subject.nameCn) ?? streamWorkTitle(subject.name);

/// Stream history uses the existing JSON slots for work and episode.
/// A legacy displayTitle alone is never evidence of the work name.
extension StreamRecentTitles on RecentWatchEntry {
  /// Require independent work and chapter keys before automatic repair.
  int? get streamSubjectId {
    final parsed = parseStreamRecentLocator(locator);
    if (parsed == null || parsed.episodeKey != episodeKey) return null;
    final id = streamWorkSubjectId(parsed.seriesId);
    if (id == null || (bangumiSubjectId != null && bangumiSubjectId != id)) return null;
    final chapter = RegExp(r'^bangumi:([1-9]\d*):ep:([1-9]\d*)$').firstMatch(episodeKey);
    if (chapter == null || chapter[1] != '$id' || int.tryParse(chapter[2]!) == null) return null;
    final key = seriesKey?.trim() ?? '';
    if (key.startsWith('bangumi:') && key != parsed.seriesId) return null;
    if (int.tryParse(key) != null && key != '$id') return null;
    return id;
  }

  // Older routes used opaque chapter keys. They can be opened as saved,
  // but never establish a Bangumi identity for metadata recovery.
  bool get hasStreamIdentityConflict {
    final parsed = parseStreamRecentLocator(locator);
    if (parsed == null || parsed.episodeKey != episodeKey) return true;
    if (episodeKey.startsWith('provisional:')) {
      final ep = provisionalEpisode(parsed.seriesId, episodeKey);
      if (ep == null ||
          (episodeNumber != null && episodeNumber != ep.number) ||
          (bangumiSubjectId != null && streamWorkSubjectId(parsed.seriesId) != bangumiSubjectId)) {
        return true;
      }
    }
    if (episodeKey.startsWith('bangumi:')) return streamSubjectId == null;
    final id = streamWorkSubjectId(parsed.seriesId);
    return id != null && bangumiSubjectId != null && bangumiSubjectId != id;
  }

  bool get hasSweepRejection => rejectedBangumiSubjectId != null &&
      rejectedBangumiSubjectId == streamSubjectId &&
      failureReason == 'no_confident_bangumi_match';

  StreamWatchTitles get streamTitles => StreamWatchTitles(
    seriesTitle: streamWorkTitle(bangumiChineseTitle),
    episodeTitle: displayTitle,
  );

  String? get seriesTitle => streamTitles.seriesTitle;
  String get episodeTitle => streamTitles.episodeTitle;

  BangumiSubjectCandidate streamSubject(int subjectId, {String? coverUrl}) {
    final title = seriesTitle ?? '';
    return BangumiSubjectCandidate(
      id: subjectId, name: title, nameCn: title, coverUrl: coverUrl,
    );
  }
}
