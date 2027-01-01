import 'dart:async';

import '../../media/remote/auth/stream_transport.dart';
import '../../media/stream_episode_match.dart';
import '../../media/stream_rule_adapter.dart';
import '../../media/stream_rule_resolution.dart';
import '../stream_discovery/play_models.dart';
import '../stream_next_episode_prefetcher.dart';
import '../stream_open_budget.dart';
import 'play_models.dart';
import 'probe_coordinator.dart';
import 'race_scheduler.dart';
import 'rule_verification.dart';
import 'site_policy.dart';

// Carry the existing lease handoff, cancellation and evidence without copying them.
typedef StreamResolveRequest = StreamPlayRequest;
typedef StreamResolveResult = StreamOpenResult;

Future<StreamResolveResult> resolveStream(StreamResolveRequest request) async {
  final state = StreamRace(request, request.prefetcher?.take(request));
  try {
    final result = await state.open();
    final mapped = _mapResult(result, state.probes);
    final winner = state.probes.matches[result.openedSource?.key];
    if (mapped.opened && winner != null && (request.canConfirm?.call() ?? true)) {
      state.probes.catalog.remember(state.probes.workKey, (
        ruleId: winner.rule.document.id,
        revision: catalogRuleRevision(winner.rule),
        workUrl: winner.selectedItem.url,
        roadIndex: winner.chapterSelection.roadIndex,
      ));
      request.onWinner?.call(winner);
      request.prefetcher?.arm(request, winner.rule, selectedItem: winner.selectedItem);
    }
    return mapped;
  } finally {
    for (final b in state.probes.order) {
      b.tls.clear();
      if (b.watch.isRunning && !b.session.hasTransferredLease) state.probes.cancel(b);
    }
    await state.releaseUntransferred();
    state.closeUntransferredOwnedTransports();
    unawaited(state.probes.health.flush());
  }
}

StreamOpenResult _mapResult(StreamOpenResult result, StreamProbeCoordinator probes) {
  final opened = result.openedSource;
  if (result.outcome != StreamOpenOutcome.opened || opened == null) {
    return result;
  }
  final finalSource = probes.finalSourceFor(opened.key);
  if (finalSource == null || finalSource.key == opened.key) return result;
  return StreamOpenResult(
    outcome: result.outcome,
    stats: result.stats,
    openedSource: finalSource,
    businessFailures: result.businessFailures,
    shardFailures: result.shardFailures,
    failureHint: result.failureHint,
  );
}

bool requiresStreamSelection(StreamResolveResult result) =>
    result.outcome == StreamOpenOutcome.failed &&
    result.businessFailures.contains(StreamOpenBusinessFailure.selectionRequired) && result.shardFailures.isEmpty;

StreamEpisodeQuery confirmedStreamQuery(StreamEpisodeQuery query, int? number) =>
    StreamEpisodeQuery(
      aliases: query.aliases, seasonNumber: query.seasonNumber, kind: query.kind,
      partNumber: query.partNumber,
      primaryTitle: query.primaryTitle,
      singleFeature: query.singleFeature,
      confirmedSpecialSort: query.confirmedSpecialSort,
      mergedEpisodeNumber: query.mergedEpisodeNumber,
      numberingConfirmed: true,
      episodeNumber: number,
      episodeTitle: query.episodeTitle, episodeTitleAliases: query.episodeTitleAliases,
      segmentPart: query.segmentPart, segmentNumber: query.segmentNumber, year: query.year,
    );

/// Directory choices are per session. Never cache a resolved URL or a lease here.
final class StreamResolveCoordinator {
  StreamResolveCoordinator({
    required this.networkRevision,
    required this.verification,
    required this.prefetcher,
    required this.httpClient,
    required this.leaseFactory,
    required this.transport,
    required this.addressPolicy,
    required this.budgetConfig,
    required this.clock,
  });

  final int Function() networkRevision;
  final StreamRuleVerification verification;
  final StreamNextEpisodePrefetcher? prefetcher;
  final StreamRuleHttpClient? httpClient;
  final StreamPlayLeaseFactory? leaseFactory;
  final StreamTransport? transport;
  final StreamAddressPolicy addressPolicy;
  final StreamOpenBudgetConfig budgetConfig;
  final DateTime Function()? clock;
  ({
    String work, String rule, String version, int networkRevision,
    int? season, String keyword, int index, StreamRuleSearchItem item,
  })? _confirmed;
  final _keywords = <({String work, int? season, String rule}), ({String version, int network, String word})>{};
  final _roads = <String, List<StreamRuleChapterRoad>>{};
  Map<String, List<StreamRuleChapterRoad>> get roads => Map.unmodifiable(_roads);

  void invalidate() {
    _confirmed = null;
    _keywords.clear();
    clearRoads();
  }

  void clearRoads() => _roads.clear();

  ({List<CompiledStreamRule> rules, String? manualRuleId, bool requiresSelection, String? failureMessage})
  selectRules(List<CompiledStreamRule> snapshot, {required String? manualRuleId, required bool autoSelectSource}) {
    final manual = manualRuleId?.trim();
    final locked = manual != null && manual.isNotEmpty;
    if (!locked && !autoSelectSource) {
      return (
        rules: const <CompiledStreamRule>[],
        manualRuleId: null,
        requiresSelection: true,
        failureMessage: '请选择播放来源',
      );
    }
    // Only definition errors known before any network request count as
    // incompatible. A runtime rejection can also mean an empty HTML shell.
    final participating = snapshot.where((rule) {
      if (locked) return rule.document.id == manual;
      final route = StreamRuleRoute(rule);
      return joinsAutomaticRace(rule, verified: route.verified, restriction: StreamRuleRoute.restricted[route.id]);
    });
    final available = participating.where(canPlayRule).toList();
    if (available.isEmpty) {
      return (
        rules: available,
        manualRuleId: null,
        requiresSelection: false,
        failureMessage: participating.isNotEmpty
            ? '播放规则不可用或版本不兼容'
            : locked ? '手选的播放来源不可用，请重新选择' : '没有可用的在线播放来源，请先在播放来源设置中启用规则',
      );
    }
    return (rules: available, manualRuleId: locked ? manual : null, requiresSelection: false, failureMessage: null);
  }

  // Freeze the directory choice before starting the search clock. Constructing
  // the request itself stays inside the guarded resolution step.
  StreamResolveRequest Function(Duration) prepare({
    required String workId,
    required int ruleNetworkRevision,
    required List<CompiledStreamRule> snapshot,
    required List<CompiledStreamRule> rules,
    required StreamPlayChapter chapter,
    required StreamPlayChapter? following,
    required bool? useSeasonNumbering,
    required String? manualRuleId,
    required String? manualRoadName,
    required int? manualRoadIndex,
    required String? manualWorkKeyword,
    required int? manualWorkIndex,
    required StreamRuleSearchItem? manualWorkItem,
    required bool automatic,
    required bool isPlaying,
    required String? preferred,
    required int attempt,
    required bool Function() current,
    required StreamOpenLifecycle lifecycle,
    required StreamPlayOpenCallback open,
    required void Function(String, int, int) onSourceAttempt,
    required StreamFeedbackCallback onFeedback,
    required StreamUnloadBarrierCallback awaitUnloadBarrier,
    required StreamPlayCancelCallback onCancel,
    required StreamStartupTimingCallback onStartupTiming,
  }) {
    bool canConfirm() => current() && ruleNetworkRevision == networkRevision();
    final season = chapter.query.seasonNumber;
    final saved = _confirmed;
    final reuse =
        saved != null &&
        saved.networkRevision == ruleNetworkRevision && ruleNetworkRevision == networkRevision() &&
        saved.work == workId &&
        saved.season == chapter.query.seasonNumber &&
        manualWorkItem == null &&
        (manualWorkIndex == null || (manualWorkIndex == saved.index && manualWorkKeyword == saved.keyword)) &&
        (manualRuleId == null || manualRuleId == saved.rule) &&
        rules.any((r) => r.document.id == saved.rule && catalogRuleRevision(r) == saved.version);
    StreamEpisodeQuery queryFor(StreamPlayChapter target) {
      final query = target.query;
      final relative = query.seasonEpisodeNumber;
      final choice = useSeasonNumbering;
      if (choice == null || relative == null || manualRuleId == null ||
          query.seasonNumber != chapter.query.seasonNumber) {
        return query;
      }
      return confirmedStreamQuery(query, choice ? relative : query.episodeNumber);
    }

    // A race can include multiple rules. Never put a learned term in shared aliases.
    final words = <CompiledStreamRule, String>{};
    if (manualWorkItem == null && ruleNetworkRevision == networkRevision()) {
      for (final rule in rules) {
        final key = (work: workId, season: season, rule: rule.document.id);
        final entry = _keywords[key];
        if (entry == null) continue;
        if (entry.network != ruleNetworkRevision || entry.version != catalogRuleRevision(rule)) {
          _keywords.remove(key);
        } else {
          words[rule] = entry.word;
        }
      }
    }
    final browser = verification.prepareBrowser();
    return (elapsed) => StreamPlayRequest(
      canConfirm: canConfirm,
      ruleKeywords: words,
      confirmedRuleId: reuse && manualRuleId == null ? saved.rule : null,
      onWinner: (winner) {
        if (!canConfirm()) return;
        _roads[winner.rule.document.id] = StreamRuleAdapter.indexedRoads(winner.chapterRoads);
        if (manualRuleId == winner.rule.document.id && manualRuleId != null && manualWorkIndex != null) {
          final version = catalogRuleRevision(winner.rule);
          final word = manualWorkKeyword?.trim();
          if (manualWorkItem != null && word != null && word.isNotEmpty) {
            _keywords[(work: workId, season: season, rule: manualRuleId)] =
                (version: version, network: ruleNetworkRevision, word: word);
          }
          _confirmed = (
            work: workId,
            rule: manualRuleId,
            version: version,
            networkRevision: ruleNetworkRevision,
            season: chapter.query.seasonNumber,
            keyword: winner.keyword,
            index: winner.workIndex,
            item: winner.selectedItem,
          );
        }
      },
      preferredRuleId: preferred,
      deferPlayerAttempt: true,
      onRoads: (id, roads) {
        if (current() && ruleNetworkRevision == networkRevision()) {
          _roads[id] = StreamRuleAdapter.indexedRoads(roads);
        }
      },
      prefetcher: prefetcher,
      next: following == null ? null : (episode: following.episode, work: queryFor(following)),
      lifecycle: lifecycle,
      rules: rules,
      work: queryFor(chapter),
      episode: chapter.episode,
      open: open,
      manualRuleId: manualRuleId,
      manualRoadName: manualRoadName,
      manualRoadIndex: manualRoadIndex,
      manualWorkKeyword: reuse ? saved.keyword : manualWorkKeyword,
      manualWorkIndex: reuse ? saved.index : manualWorkIndex,
      manualWorkItem: reuse ? saved.item : manualWorkItem,
      automatic: automatic,
      isPlaying: isPlaying,
      httpClient: httpClient,
      transport: transport,
      addressPolicy: addressPolicy.forRace(const [],
        interactive: manualRuleId != null || snapshot.length == 1,
        verify: manualRuleId != null && !automatic
            ? (route) => verification.offer(attempt, route) : null,
      ),
      leaseFactory: leaseFactory,
      onSourceAttempt: onSourceAttempt,
      onFeedback: onFeedback,
      awaitUnloadBarrier: awaitUnloadBarrier,
      onCancel: onCancel,
      budgetConfig: budgetConfig,
      elapsedBeforeOpen: elapsed,
      ruleSetRevision: catalogRulesRevision(snapshot),
      clock: clock,
      webViewSniffer: browser,
      onWebViewSessionEnded: verification.sessionEnded,
      webViewTimeout: verification.timeout,
      httpRequestTimeout: budgetConfig.resolveTimeout,
      onStartupTiming: onStartupTiming,
      onWebViewChallengeRequired: (event) => verification.handleChallenge(attempt, event),
    );
  }
}
