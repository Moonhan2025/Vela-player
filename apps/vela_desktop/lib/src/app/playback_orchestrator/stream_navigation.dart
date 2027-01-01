import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../stream_discovery/session_models.dart';
import '../stream_play/index.dart';
import '../vela_player_controller.dart' show VelaPlayerController;

/// Keep retries and the confirmed queue separate from the pending selection.
final class StreamNavigation {
  StreamPlayIntent? _lastIntent;
  StreamPlayIntent? _lastConfirmedIntent;
  StreamPlayIntent? _recoveryIntent;
  String? _currentRuleId;
  final navigationResult = ValueNotifier<StreamSessionResult?>(null);
  StreamPlayIntent? get lastIntent => _recoveryIntent ?? _lastIntent;
  StreamPlayIntent? get confirmedIntent => _lastConfirmedIntent;
  String? get currentRuleId => _currentRuleId;
  StreamPlayIntent? get requested => _lastIntent;

  void select(StreamPlayIntent intent) => _lastIntent = intent;

  void reject(StreamPlayIntent intent, StreamSessionResult result) {
    _recoveryIntent = intent;
    navigationResult.value = result;
  }

  void dismissNavigationResult() {
    _recoveryIntent = null;
    navigationResult.value = null;
  }

  void confirmLocal(StreamPlayIntent intent, {required bool navigating}) {
    if (!navigating) _currentRuleId = null;
    _lastConfirmedIntent = intent;
  }

  void confirmOnline(StreamPlayIntent intent, List<CompiledStreamRule> rules, StreamSessionResult result) {
    _lastConfirmedIntent = intent;
    _currentRuleId = ruleForSource(rules, result.openedSource!)?.document.id;
  }

  void clearSelection() {
    navigationResult.value = null;
    _currentRuleId = null;
  }

  void forgetConfirmed() {
    _lastConfirmedIntent = null;
    _recoveryIntent = null;
  }

  void forgetAll() {
    forgetConfirmed();
    _lastIntent = null;
  }
}

StreamPlayIntent withLatestRules(StreamPlayIntent previous, List<CompiledStreamRule> latest) {
  // Preserve object identity for a still-valid single-use prefetch.
  final old = {for (final rule in previous.rules) catalogRuleRevision(rule): rule};
  final current = latest.map(catalogRuleRevision).toSet();
  for (final entry in old.entries) {
    if (!current.contains(entry.key)) StreamRuleRoute.invalidate(entry.value.document.id);
  }
  final rules = [for (final rule in latest) old[catalogRuleRevision(rule)] ?? rule];
  final unchanged = rules.any((r) => r.document.id == previous.manualRuleId && previous.rules.contains(r));
  return StreamPlayIntent(
    readEnabledRules: previous.readEnabledRules,
    detailScope: previous.detailScope, ruleNetworkRevision: previous.ruleNetworkRevision,
    workId: previous.workId, chapters: previous.chapters, selectedEpisode: previous.selectedEpisode,
    rules: rules, sourceMode: previous.sourceMode, initialLocalTarget: previous.initialLocalTarget,
    autoSelectSource: previous.autoSelectSource, manualRuleId: unchanged ? previous.manualRuleId : null,
    manualRoadName: unchanged ? previous.manualRoadName : null,
    manualRoadIndex: unchanged ? previous.manualRoadIndex : null,
    manualWorkKeyword: unchanged ? previous.manualWorkKeyword : null,
    manualWorkIndex: unchanged ? previous.manualWorkIndex : null,
    manualWorkItem: unchanged ? previous.manualWorkItem : null,
    useSeasonNumbering: unchanged ? previous.useSeasonNumbering : null,
    explicitNearbyAttempt: previous.explicitNearbyAttempt, automatic: previous.automatic,
    isPlaying: previous.isPlaying, startPositionMs: previous.startPositionMs,
    onVerifiedPlayback: previous.onVerifiedPlayback, recentResumeGuard: previous.recentResumeGuard,
  );
}

StreamPlayIntent nextStreamIntent(StreamPlayIntent context, LogicalEpisodeKey episode,
    StreamPlayChapter chapter, {required bool automatic}) {
  final sameSeason = chapterFor(context, context.selectedEpisode)?.query.seasonNumber == chapter.query.seasonNumber;
  final locked = !context.autoSelectSource;
  final confirmedOnly = sameSeason && context.manualWorkItem != null && context.rules.length == 1 &&
      context.manualRoadName == null && context.manualRoadIndex == null;
  final keepWork = sameSeason && (locked || confirmedOnly);
  return StreamPlayIntent(
    workId: context.workId,
    sourceMode: context.sourceMode,
    chapters: context.chapters,
    selectedEpisode: episode,
    rules: context.rules,
    autoSelectSource: context.autoSelectSource,
    manualRuleId: locked || confirmedOnly ? context.manualRuleId : null,
    useSeasonNumbering: sameSeason ? context.useSeasonNumbering : null,
    manualRoadName: locked && sameSeason ? context.manualRoadName : null,
    manualRoadIndex: locked && sameSeason ? context.manualRoadIndex : null,
    manualWorkKeyword: keepWork ? context.manualWorkKeyword : null,
    manualWorkIndex: keepWork ? context.manualWorkIndex : null,
    readEnabledRules: context.readEnabledRules,
    ruleNetworkRevision: keepWork ? context.ruleNetworkRevision : null,
    manualWorkItem: keepWork ? context.manualWorkItem : null,
    explicitNearbyAttempt: false,
    automatic: automatic,
    isPlaying: false,
    startPositionMs: null,
    onVerifiedPlayback: context.onVerifiedPlayback,
    recentResumeGuard: context.recentResumeGuard,
  );
}

int? streamChapterSubjectId(StreamPlayChapter chapter, String workId) {
  final explicit = chapter.subjectId;
  if (explicit != null && explicit > 0) return explicit;
  for (final raw in [chapter.episode.resolvedSeriesId, workId]) {
    final digits = RegExp(r'^(?:bangumi:)?([0-9]+)$').firstMatch(raw.trim());
    final id = int.tryParse(digits?[1] ?? '');
    if (id != null && id > 0) return id;
  }
  return null;
}

StreamPlayChapter? chapterFor(StreamPlayIntent intent, LogicalEpisodeKey episode) =>
    intent.chapters.where((chapter) => chapter.episode == episode).firstOrNull;

CompiledStreamRule? ruleForSource(List<CompiledStreamRule> rules, SourceItemRef source) =>
    rules.where((rule) => 'stream-rule:${rule.document.id}' == source.endpointId).firstOrNull;

int mainFeatureCount(StreamPlayIntent intent) => intent.chapters.where((c) =>
    c.query.kind == StreamEpisodeKind.movie ||
    (!c.isNonMainFeature && c.query.kind == StreamEpisodeKind.episode)).length;

List<PlaybackQueueEntry> buildStreamQueue(
  StreamPlayIntent intent,
  StreamPlayChapter selected,
  SourceItemRef source,
  LogicalEpisodeKey? local,
) {
  final count = mainFeatureCount(intent);
  return List<PlaybackQueueEntry>.unmodifiable([
    for (final chapter in intent.chapters)
      if (chapter.episode == selected.episode)
        streamQueueEntry(chapter, intent.workId, mainCount: count, source: source, local: local)
      else
        streamQueueEntry(chapter, intent.workId, mainCount: count),
  ]);
}

PlaybackQueueEntry streamQueueEntry(StreamPlayChapter target, String workId, {required int mainCount, SourceItemRef? source, LogicalEpisodeKey? local}) {
  final authoritative = target.subjectEpisodeCount;
  if (authoritative != null && authoritative > 1) mainCount = authoritative;
  final seriesId = target.episode.resolvedSeriesId;
  final subjectId = streamChapterSubjectId(target, workId);
  final structured = RegExp(r'^s([0-9]+)e([0-9]+)$', caseSensitive: false).firstMatch(target.episode.episodeKey);
  final season = target.seasonNumber ?? target.query.seasonNumber ?? int.tryParse(structured?[1] ?? '');
  final number = target.episodeNumber ?? target.query.episodeNumber ?? int.tryParse(structured?[2] ?? '');
  final seriesTitle = streamWorkTitle(target.seriesTitle) ??
      streamWorkTitle(target.originalTitle) ?? '';
  final episodeTitle = target.query.episodeTitle?.trim();
  final label = target.displayTitle.trim();
  final title = episodeTitle == null || episodeTitle.isEmpty
      ? (label.isEmpty ? target.episode.episodeKey : label)
      : episodeTitle;
  final item = MediaItem(
    id: source?.providerItemId ?? target.episode.episodeKey,
    providerId: source?.endpointId ?? 'stream-rule:queue',
    kind: MediaSourceKind.communityExtension,
    displayTitle: title,
    locator: encodeStreamRecentLocator(target.episode),
    metadata: Map.unmodifiable({
      'aliases': jsonEncode(target.query.aliases.map(streamWorkTitle).whereType<String>().toList()),
      'catalogComplete': target.catalogComplete.toString(),
      ...streamFeatureMetadata(
        movie: target.query.kind == StreamEpisodeKind.movie,
        special: target.query.kind == StreamEpisodeKind.special,
        single: mainCount <= 1 && target.query.singleFeature,
        mainCount: target.catalogComplete || mainCount > 1 || target.query.singleFeature ? mainCount : null,
      ),
      if (target.year case final year? when RegExp(r'^[1-9]\d{3}$').hasMatch(year)) 'year': year
      else if (target.subjectYear case final cached? when cached >= 1000 && cached <= 9999)
        'year': cached.toString(),
      'originalTitle': ?streamWorkTitle(target.originalTitle),
      if (season != null && season > 0) 'seasonNumber': '$season',
      if (target.seasonEpisodeNumber ?? target.query.seasonEpisodeNumber case final ordinal? when ordinal > 0)
        'seasonEpisodeNumber': '$ordinal',
      if (target.absoluteEpisodeNumber case final absolute? when absolute > 0) 'absoluteEpisodeNumber': '$absolute',
      if (target.query.kind != StreamEpisodeKind.episode || target.isNonMainFeature) 'nonMain': 'true',
      if (local != null) 'danmakuEpisodeKey': local.episodeKey,
    }),
    duration: target.duration,
    episodeIdentity: MediaEpisodeIdentity(
      episodeKey: target.episode.episodeKey,
      series: MediaIdentity(
        canonicalId: seriesId,
        title: seriesTitle,
        librarySeriesId: local?.resolvedSeriesId,
        bangumiId: subjectId,
        externalIds: Map.unmodifiable({if (subjectId != null) 'bangumi': '$subjectId'}),
      ),
      episodeIndex: number ?? 1,
      episodeNumber: number,
      episodeTitle: title,
    ),
  );
  return PlaybackQueueEntry(
    item: item,
    duration: target.duration,
    isNonMainFeatureOverride: target.isNonMainFeature,
    logicalEpisodeKey: target.episode,
    seasonNumber: season,
    episodeNumber: number,
    seriesDisplayTitle: seriesTitle,
    episodeDisplayTitle: title,
  );
}

Map<String, String> streamFeatureMetadata({
  required bool movie, required bool single, required int? mainCount, required bool special,
}) => {
  'isMovie': movie.toString(),
  'singleFeature': single.toString(),
  if (mainCount != null) 'mainEpisodeCount': mainCount.toString(),
  'isSpecial': special.toString(),
};

void bindDetailRuleReader(VelaPlayerController controller,
    Future<List<CompiledStreamRule>?> Function() read) {
  controller.streamPlaybackSession.streamSessionBinding.readEnabledRules = read;
}

/// Reserve the new owner only after the UI cancels its previous operation.
({
  VoidCallback cancel,
  Future<bool> Function(StreamEpisodeProbeInput, StreamEpisodeProbeMatch) current,
}) Function()? detailPreheat(VelaPlayerController? controller) {
  final prefetcher = controller?.streamPlaybackSession.streamSessionBinding.prefetcher;
  if (prefetcher == null) return null;
  return () {
    final owner = prefetcher.beginDetail();
    return (
      cancel: () => prefetcher.cancelDetail(owner),
      current: (input, match) => prefetcher.warmCurrent(input, match, owner: owner),
    );
  };
}
