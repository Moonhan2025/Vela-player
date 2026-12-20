import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_media_lease.dart';
import '../media/remote/auth/stream_range_lease.dart';
import '../media/remote/auth/stream_transport.dart';
import '../quality/windows_proxy_resolver.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import 'stream_open_budget.dart';

typedef StreamPlayRelease = Future<void> Function();

typedef StreamPlayCancelCallback = void Function(SourceItemRef candidate);

typedef StreamPlayOpenCallback =
    Future<bool> Function(StreamPlayOpenHandoff handoff);

typedef StreamPlayLeaseFactory =
    Future<StreamPlayIssuedLease> Function(
      StreamMediaLeaseGrant grant, {
      required StreamTransport transport,
      required StreamAddressPolicy addressPolicy,
      required StreamRequestCancellation cancellation,
    });

@immutable
final class StreamPlayAssetEvidence {
  const StreamPlayAssetEvidence({
    this.strongEtag,
    this.etagOrigin,
    this.etagResourcePath,
    this.sourceRevision,
    this.confirmedBindingRevision,
    this.revoked = false,
    this.conflicted = false,
  });

  final String? strongEtag;
  final String? etagOrigin;
  final String? etagResourcePath;
  final String? sourceRevision;
  final String? confirmedBindingRevision;
  final bool revoked;
  final bool conflicted;
}

@immutable
final class StreamPlayEvidenceContext {
  const StreamPlayEvidenceContext({
    required this.episode,
    required this.source,
    required this.mediaUri,
    required this.mediaKind,
    required this.ruleId,
    required this.workName,
    required this.roadName,
    required this.chapterName,
    required this.cancellation,
  });

  final LogicalEpisodeKey episode;
  final SourceItemRef source;
  final Uri mediaUri;
  final StreamMediaKind mediaKind;
  final String ruleId;
  final String workName;
  final String roadName;
  final String chapterName;
  final StreamRequestCancellation cancellation;

  @override
  String toString() =>
      'StreamPlayEvidenceContext(source: ${source.key}, '
      'kind: ${mediaKind.name})';
}

typedef StreamPlayEvidenceCallback =
    Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

typedef StreamPlayConfirmCallback =
    Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

typedef StreamPlayRecoveryCallback =
    Future<StreamPlayAssetEvidence?> Function(StreamPlayEvidenceContext context);

@immutable
final class StreamPlayIssuedLease {
  const StreamPlayIssuedLease({
    required this.uri,
    required this.release,
    this.evidence,
  });

  final Uri uri;
  final StreamPlayRelease release;
  final StreamPlayAssetEvidence? evidence;
}

@immutable
final class StreamPlayOpenHandoff {
  const StreamPlayOpenHandoff({
    required this.identity,
    required this.source,
    required this.request,
    required this.release,
  });

  final StreamIdentity identity;
  final SourceItemRef source;
  final MediaOpenRequest request;
  final StreamPlayRelease release;

  @override
  String toString() => 'StreamPlayOpenHandoff(source: ${source.key})';
}

@immutable
final class StreamStartupTimingRecord {
  const StreamStartupTimingRecord({
    required this.ruleId,
    required this.preloadedHit,
    required this.chapterMs,
    required this.sniffMs,
    required this.leaseMs,
    required this.totalMs,
    required this.succeeded,
    this.sniffCode,
    this.failureCode,
  });

  final String ruleId;
  final bool preloadedHit;
  final int chapterMs;
  final int sniffMs;
  final int leaseMs;
  final int totalMs;
  final bool succeeded;
  final String? sniffCode;
  final String? failureCode;

  @override
  String toString() =>
      'StreamStartupTimingRecord(ruleId: $ruleId, preloadedHit: $preloadedHit, '
      'chapterMs: $chapterMs, sniffMs: $sniffMs, leaseMs: $leaseMs, '
      'totalMs: $totalMs, succeeded: $succeeded, '
      'sniffCode: $sniffCode, failureCode: $failureCode)';
}

typedef StreamStartupTimingCallback =
    void Function(StreamStartupTimingRecord record);

@immutable
final class StreamPlayRequest {
  StreamPlayRequest({
    required this.lifecycle,
    required Iterable<CompiledStreamRule> rules,
    required this.work,
    required this.episode,
    required this.open,
    this.manualRuleId,
    this.manualRoadName,
    this.manualRoadIndex,
    this.manualWorkKeyword,
    this.manualWorkIndex,
    this.manualWorkItem,
    this.automatic = false,
    this.isPlaying = false,
    this.httpClient,
    this.transport,
    this.addressPolicy = const StreamAddressPolicy.desktop(),
    this.resolveProxyForTesting,
    this.leaseFactory,
    this.evidence,
    this.recovery,
    this.confirmation,
    this.onFeedback,
    this.awaitUnloadBarrier,
    this.onCancel,
    this.budgetConfig = const StreamOpenBudgetConfig(),
    this.clock,
    this.webViewSniffer,
    this.webViewTimeout = const Duration(seconds: 90),
    this.onWebViewChallengeRequired,
    this.httpRequestTimeout,
    this.onStartupTiming,
  }) : rules = List<CompiledStreamRule>.unmodifiable(rules);

  final StreamOpenLifecycle lifecycle;
  final List<CompiledStreamRule> rules;
  final StreamEpisodeQuery work;
  final LogicalEpisodeKey episode;
  final StreamPlayOpenCallback open;
  final String? manualRuleId;
  final String? manualRoadName;
  final int? manualRoadIndex;
  final String? manualWorkKeyword;
  final int? manualWorkIndex;
  final StreamRuleSearchItem? manualWorkItem;
  final bool automatic;
  final bool isPlaying;
  final StreamRuleHttpClient? httpClient;
  final StreamTransport? transport;
  final StreamAddressPolicy addressPolicy;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  final StreamPlayLeaseFactory? leaseFactory;
  final StreamPlayEvidenceCallback? evidence;
  final StreamPlayRecoveryCallback? recovery;
  final StreamPlayConfirmCallback? confirmation;
  final StreamFeedbackCallback? onFeedback;
  final StreamUnloadBarrierCallback? awaitUnloadBarrier;
  final StreamPlayCancelCallback? onCancel;
  final StreamOpenBudgetConfig budgetConfig;
  final DateTime Function()? clock;
  final StreamWebViewSniffer? webViewSniffer;
  final Duration webViewTimeout;
  final WebViewChallengeCallback? onWebViewChallengeRequired;
  final Duration? httpRequestTimeout;
  final StreamStartupTimingCallback? onStartupTiming;
}

Future<StreamOpenResult> openStreamPlayRequest(StreamPlayRequest request) async {
  final state = _OpenState(request);
  StreamOpenResult? result;
  try {
    result = await state.open();
    return state.mapResult(result);
  } finally {
    if (result?.outcome != StreamOpenOutcome.opened) {
      await state.releaseUntransferred();
      state.closeAllOwnedTransports();
    } else {
      state.closeUntransferredOwnedTransports();
    }
  }
}

final class _OpenState {
  _OpenState(this.request) {
    for (final rule in request.rules) {
      final approvedHosts = _ruleApprovedHosts(rule);
      final initial = SourceItemRef(
        endpointId: 'stream-rule:${rule.document.id}',
        providerItemId:
            'pending:${_digest('v1|${rule.document.id}|'
                '${request.episode.resolvedSeriesId}|'
                '${request.episode.episodeKey}')}',
        kind: MediaSourceKind.communityExtension,
        seriesCanonicalId: request.episode.resolvedSeriesId,
        episodeKey: request.episode.episodeKey,
      );
      if (_bindings.containsKey(initial.key)) continue;
      final owned = request.transport == null;
      final transport = request.transport ??
          StreamTransport(
            allowedHosts: approvedHosts,
            addressPolicy: request.addressPolicy,
            resolveProxyForTesting: request.resolveProxyForTesting,
          );
      final baseClient =
          request.httpClient ?? StreamTransportRuleHttpClient(transport);
      final binding = _RuleCandidate(
        rule: rule,
        candidate: initial,
        approvedHosts: approvedHosts,
        session: _RuleHttpSession(
          approvedHosts: approvedHosts,
          client: _RuleScopedHttpClient(baseClient, approvedHosts),
          transport: transport,
          ownsTransport: owned,
        ),
      );
      _bindings[initial.key] = binding;
      _order.add(binding);
    }
  }

  final StreamPlayRequest request;
  final Stopwatch _totalWatch = Stopwatch()..start();
  final Map<SourceItemKey, _RuleCandidate> _bindings =
      <SourceItemKey, _RuleCandidate>{};
  final List<_RuleCandidate> _order = <_RuleCandidate>[];
  final Map<SourceItemKey, _ProbedMatch> _matches =
      <SourceItemKey, _ProbedMatch>{};
  final List<_LeaseOwnership> _leases = <_LeaseOwnership>[];
  final Set<SourceItemKey> _cancelledKeys = <SourceItemKey>{};

  SourceItemRef? finalSourceFor(SourceItemKey initialKey) =>
      _matches[initialKey]?.sourceRef;

  Future<StreamOpenResult> open() async {
    final candidates = <SourceItemRef>[
      for (final binding in _order) binding.candidate,
    ];
    SourceItemKey? manualSource;
    final manualRuleId = request.manualRuleId?.trim();
    if (manualRuleId != null && manualRuleId.isNotEmpty) {
      for (final binding in _order) {
        if (binding.rule.document.id == manualRuleId) {
          manualSource = binding.candidate.key;
          break;
        }
      }
    }
    final selection = SourceSelectionPolicy(
      identity: IdentityResolutionEngine(const <IdentityOverride>[]),
      manualSource: manualSource,
    );
    final unloadBarrier = request.awaitUnloadBarrier;
    return openStreamWithBudget(
      lifecycle: request.lifecycle,
      intent: StreamOpenIntent(
        episode: request.episode,
        candidates: candidates,
        selection: selection,
        automatic: request.automatic,
        isPlaying: request.isPlaying,
      ),
      callbacks: StreamOpenCallbacks(
        probe: _probe,
        resolve: _resolve,
        open: _open,
        onFeedback: request.onFeedback,
        awaitUnloadBarrier: unloadBarrier == null
            ? null
            : (candidate) async {
                await unloadBarrier(finalSourceFor(candidate.key) ?? candidate);
              },
      ),
      config: request.budgetConfig,
    );
  }

  StreamOpenResult mapResult(StreamOpenResult result) {
    final opened = result.openedSource;
    if (result.outcome != StreamOpenOutcome.opened || opened == null) {
      return result;
    }
    final finalSource = finalSourceFor(opened.key);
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

  Future<StreamProbeResult> _probe(
    SourceItemRef candidate,
    StreamOpenTaskControl control,
  ) async {
    final binding = _bindings[candidate.key];
    if (binding == null) {
      return StreamProbeResult.business(StreamOpenBusinessFailure.rejected);
    }
    final cancellation = StreamRequestCancellation();
    control.registerClose(() async {
      cancellation.cancel();
      _notifyCancelled(binding);
    });
    if (control.cancelled) {
      cancellation.cancel();
      _notifyCancelled(binding);
    }
    final outcome = await _runProbe(binding, cancellation);
    if (outcome.match != null) {
      _matches[candidate.key] = outcome.match!;
    }
    return outcome.probe;
  }

  Future<_ProbeOutcome> _runProbe(
    _RuleCandidate binding,
    StreamRequestCancellation cancellation,
  ) async {
    final rule = binding.rule;
    if (!rule.compatible ||
        (!rule.playReady && !rule.requiresWebview) ||
        !rule.stages.containsKey(StreamRuleStageKind.search) ||
        !rule.stages.containsKey(StreamRuleStageKind.chapter) ||
        binding.approvedHosts.isEmpty) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(StreamOpenBusinessFailure.rejected),
      );
    }
    final lockedKeyword = request.manualWorkKeyword?.trim();
    final lockedWorkIndex = request.manualWorkIndex;
    final hasLockedWork =
        lockedKeyword != null &&
        lockedKeyword.isNotEmpty &&
        lockedWorkIndex != null &&
        lockedWorkIndex >= 0 &&
        rule.document.id == request.manualRuleId;
    final aliases = hasLockedWork
        ? <String>[lockedKeyword]
        : <String>[
            for (final alias in request.work.aliases)
              if (alias.trim().isNotEmpty) alias.trim(),
          ];
    if (aliases.isEmpty) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(StreamOpenBusinessFailure.rejected),
      );
    }
    final adapter = const StreamRuleAdapter();
    final timeout =
        request.httpRequestTimeout ?? request.budgetConfig.queryTimeout;
    var webViewCapturesUsed = 0;
    StreamOpenBusinessFailure? searchFailure;
    _SelectedWorkMatch? workMatch;
    var preloadedHit = false;
    final preloadedWork = hasLockedWork ? request.manualWorkItem : null;
    if (hasLockedWork &&
        preloadedWork != null &&
        (((preloadedWork.source ?? '').trim().isNotEmpty) ||
            preloadedWork.url != null)) {
      preloadedHit = true;
      workMatch = _SelectedWorkMatch(
        keyword: lockedKeyword,
        index: lockedWorkIndex,
        item: preloadedWork,
        confirmedSeasonNumber: _confirmedLockedWorkSeason(
          preloadedWork,
          request.work,
        ),
      );
    }

    for (final alias in workMatch != null ? const <String>[] : aliases) {
      if (cancellation.isCancelled) {
        return _ProbeOutcome.failure(
          const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
        );
      }
      final StreamRuleTransportRequest searchRequest;
      try {
        searchRequest = adapter.buildSearchRequest(rule, keyword: alias);
      } on StreamRuleFormatException {
        return _ProbeOutcome.failure(
          StreamProbeResult.business(StreamOpenBusinessFailure.rejected),
        );
      } catch (_) {
        return _ProbeOutcome.failure(
          const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
        );
      }
      final searchStage = await _fetchForProbeStage(
        binding,
        searchRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.search]?.responseFormat ??
            StreamRuleResponseFormat.xpath,
        allowWebViewCapture: webViewCapturesUsed < 1,
      );
      if (searchStage.usedWebView) webViewCapturesUsed++;
      final searchOutcome = searchStage.result;
      if (!searchOutcome.ok || searchOutcome.response == null) {
        return _ProbeOutcome.failure(_probeFetchFailure(searchOutcome.status));
      }
      final searchResponse = searchOutcome.response!;
      if (searchResponse.statusCode < 200 || searchResponse.statusCode >= 300) {
        return _ProbeOutcome.failure(
          StreamProbeResult.business(StreamOpenBusinessFailure.unavailable),
        );
      }
      var items = <StreamRuleSearchItem>[];
      try {
        items = adapter.parseSearchResponse(rule, searchResponse);
      } on StreamRuleFormatException catch (error) {
        return _ProbeOutcome.failure(
          error.code == 'challenge_detected'
              ? StreamProbeResult.business(
                  StreamOpenBusinessFailure.unavailable,
                )
              : const StreamProbeResult.shard(
                  StreamOpenShardFailure.probeTransport,
                ),
        );
      } catch (_) {
        return _ProbeOutcome.failure(
          const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
        );
      }
      if (items.isEmpty &&
          rule.requiresWebview &&
          !searchStage.usedWebView &&
          webViewCapturesUsed < 1) {
        webViewCapturesUsed++;
        final captured = await _captureForProbeStage(
          binding,
          searchRequest,
          cancellation,
          timeout,
          rule.stages[StreamRuleStageKind.search]?.responseFormat ??
              StreamRuleResponseFormat.xpath,
        );
        final capturedResponse = captured.response;
        if (captured.ok &&
            capturedResponse != null &&
            capturedResponse.statusCode >= 200 &&
            capturedResponse.statusCode < 300) {
          try {
            final reparsed = adapter.parseSearchResponse(
              rule,
              capturedResponse,
            );
            if (reparsed.isNotEmpty) items = reparsed;
          } catch (_) {}
        }
      }
      if (items.isEmpty) {
        searchFailure ??= StreamOpenBusinessFailure.wrongWork;
        continue;
      }
      if (hasLockedWork) {
        if (lockedWorkIndex < items.length) {
          final lockedItem = items[lockedWorkIndex];
          workMatch = _SelectedWorkMatch(
            keyword: alias,
            index: lockedWorkIndex,
            item: lockedItem,
            confirmedSeasonNumber: _confirmedLockedWorkSeason(
              lockedItem,
              request.work,
            ),
          );
          break;
        }
        searchFailure = StreamOpenBusinessFailure.wrongWork;
        break;
      }
      final matchResult = matchStreamSearchResults(
        work: request.work,
        candidates: <StreamSearchCandidate>[
          for (final item in items)
            StreamSearchCandidate(
              title: item.name,
              alternateTitles: _alternateTitles(item),
              year: _candidateYear(item),
            ),
        ],
      );
      final index = matchResult.uniqueAllowedIndex;
      if (matchResult.tier == StreamMatchTier.exactAllowed && index != null) {
        workMatch = _SelectedWorkMatch(
          keyword: alias,
          index: index,
          item: items[index],
          confirmedSeasonNumber: _confirmedSearchSeason(
            matchResult.matches[index],
            request.work,
          ),
        );
        break;
      }
      final failure = _classifySearchFailure(matchResult);
      if (searchFailure == null ||
          (searchFailure == StreamOpenBusinessFailure.wrongWork &&
              failure != StreamOpenBusinessFailure.wrongWork)) {
        searchFailure = failure;
      }
    }
    if (workMatch == null) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(
          searchFailure ?? StreamOpenBusinessFailure.wrongWork,
        ),
      );
    }

    final selected = workMatch.item;
    final chapterWatch = Stopwatch()..start();
    final StreamRuleTransportRequest chapterRequest;
    try {
      chapterRequest = adapter.buildChapterRequest(
        rule,
        source: selected.source,
        detailUrl: selected.url,
        keyword: workMatch.keyword,
      );
    } on StreamRuleFormatException {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(StreamOpenBusinessFailure.rejected),
      );
    } catch (_) {
      return _ProbeOutcome.failure(
        const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
      );
    }
    final chapterStage = await _fetchForProbeStage(
      binding,
      chapterRequest,
      cancellation,
      timeout,
      rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
          StreamRuleResponseFormat.xpath,
      allowWebViewCapture: true,
    );
    final chapterOutcome = chapterStage.result;
    if (!chapterOutcome.ok || chapterOutcome.response == null) {
      return _ProbeOutcome.failure(
        _probeFetchFailure(chapterOutcome.status),
      );
    }
    final chapterResponse = chapterOutcome.response!;
    if (chapterResponse.statusCode < 200 || chapterResponse.statusCode >= 300) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(StreamOpenBusinessFailure.unavailable),
      );
    }
    var roads = <StreamRuleChapterRoad>[];
    try {
      roads = adapter.parseChapterRoadsResponse(rule, chapterResponse);
    } on StreamRuleFormatException catch (error) {
      return _ProbeOutcome.failure(
        error.code == 'challenge_detected'
            ? StreamProbeResult.business(StreamOpenBusinessFailure.unavailable)
            : const StreamProbeResult.shard(
                StreamOpenShardFailure.probeTransport,
              ),
      );
    } catch (_) {
      return _ProbeOutcome.failure(
        const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
      );
    }
    if (roads.isEmpty && rule.requiresWebview && !chapterStage.usedWebView) {
      final captured = await _captureForProbeStage(
        binding,
        chapterRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.chapter]?.responseFormat ??
            StreamRuleResponseFormat.xpath,
      );
      final capturedResponse = captured.response;
      if (captured.ok &&
          capturedResponse != null &&
          capturedResponse.statusCode >= 200 &&
          capturedResponse.statusCode < 300) {
        try {
          final reparsed = adapter.parseChapterRoadsResponse(
            rule,
            capturedResponse,
          );
          if (reparsed.isNotEmpty) roads = reparsed;
        } catch (_) {}
      }
    }
    chapterWatch.stop();
    final chapterMs = chapterWatch.elapsedMilliseconds;
    if (roads.isEmpty) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode),
      );
    }
    final chapterRoads = <StreamChapterRoad>[
      for (var i = 0; i < roads.length; i++)
        StreamChapterRoad(
          roadIndex: i,
          roadNumber: roads[i].number,
          roadName: roads[i].name,
          chapterNames: <String>[
            for (final episode in roads[i].episodes) episode.name,
          ],
        ),
    ];
    final roadMatches = matchStreamChapterRoads(
      work: request.work,
      roads: chapterRoads,
      confirmedSeasonNumber: workMatch.confirmedSeasonNumber,
    );
    final qualifying = <({int roadIndex, int episodeIndex})>[];
    for (final result in roadMatches) {
      if (result.tier == StreamMatchTier.exactAllowed) {
        final episodeIndex = result.uniqueAllowedChapterIndex;
        if (episodeIndex != null) {
          qualifying.add(
            (roadIndex: result.roadIndex, episodeIndex: episodeIndex),
          );
        }
      }
    }
    ({int roadIndex, int episodeIndex})? selectedChapter;
    final manualIndex = request.manualRoadIndex;
    final manualName = request.manualRoadName?.trim();
    if (manualIndex != null) {
      final index = qualifying.indexWhere(
        (entry) => entry.roadIndex == manualIndex,
      );
      if (index < 0) {
        return _ProbeOutcome.failure(
          StreamProbeResult.business(_classifyChapterFailure(roadMatches)),
        );
      }
      selectedChapter = qualifying[index];
    } else if (manualName != null && manualName.isNotEmpty) {
      final wanted = manualName.toLowerCase();
      final names = <int>[];
      for (var i = 0; i < roads.length; i++) {
        if (roads[i].name.trim().toLowerCase() == wanted) names.add(i);
      }
      if (names.length != 1) {
        return _ProbeOutcome.failure(
          StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode),
        );
      }
      final index = qualifying.indexWhere(
        (entry) => entry.roadIndex == names.single,
      );
      if (index < 0) {
        return _ProbeOutcome.failure(
          StreamProbeResult.business(_classifyChapterFailure(roadMatches)),
        );
      }
      selectedChapter = qualifying[index];
    } else if (qualifying.isNotEmpty) {
      selectedChapter = qualifying.first;
    }
    if (selectedChapter == null) {
      return _ProbeOutcome.failure(
        StreamProbeResult.business(_classifyChapterFailure(roadMatches)),
      );
    }
    final isManualRoad =
        manualIndex != null || (manualName != null && manualName.isNotEmpty);
    final fallbackChapterSelections = isManualRoad
        ? const <StreamRuleChapterSelection>[]
        : qualifying
              .skip(1)
              .take(2)
              .map(
                (entry) => StreamRuleChapterSelection(
                  roadIndex: entry.roadIndex,
                  episodeIndex: entry.episodeIndex,
                ),
              )
              .toList(growable: false);
    final selectedRoad = roads[selectedChapter.roadIndex];
    final selectedEpisode =
        selectedRoad.episodes[selectedChapter.episodeIndex];
    final sourceRef = _buildSourceRef(
      rule: rule,
      selected: selected,
      road: selectedRoad,
      roadIndex: selectedChapter.roadIndex,
      chapter: selectedEpisode,
      chapterIndex: selectedChapter.episodeIndex,
    );
    return _ProbeOutcome.matched(
      _ProbedMatch(
        rule: rule,
        keyword: workMatch.keyword,
        workIndex: workMatch.index,
        selectedItem: selected,
        chapterRoads: List<StreamRuleChapterRoad>.unmodifiable(roads),
        chapterSelection: StreamRuleChapterSelection(
          roadIndex: selectedChapter.roadIndex,
          episodeIndex: selectedChapter.episodeIndex,
        ),
        sourceRef: sourceRef,
        fallbackChapterSelections: fallbackChapterSelections,
        preloadedHit: preloadedHit,
        chapterMs: chapterMs,
      ),
    );
  }

  SourceItemRef _buildSourceRef({
    required CompiledStreamRule rule,
    required StreamRuleSearchItem selected,
    required StreamRuleChapterRoad road,
    required int roadIndex,
    required StreamRuleChapter chapter,
    required int chapterIndex,
  }) {
    final workIdentity = _stableWorkIdentity(selected);
    final sourceItemId = (selected.source ?? selected.id ?? '').trim();
    final roadIdentity = _stableRoadIdentity(road, roadIndex);
    final chapterIdentity = _stableChapterIdentity(chapter, chapterIndex);
    final seed = <String>[
      'v1',
      rule.document.id,
      workIdentity,
      sourceItemId,
      roadIdentity,
      chapterIdentity,
    ].join('\u0000');
    return SourceItemRef(
      endpointId: 'stream-rule:${rule.document.id}',
      providerItemId: 'stream:${_digest(seed)}',
      kind: MediaSourceKind.communityExtension,
      locator: null,
      seriesCanonicalId: request.episode.resolvedSeriesId,
      episodeKey: request.episode.episodeKey,
    );
  }

  Future<StreamResolvedRequest> _resolve(
    SourceItemRef candidate,
    StreamOpenTaskControl control,
  ) async {
    final binding = _bindings[candidate.key];
    final match = _matches[candidate.key];
    if (binding == null || match == null) {
      throw const _ResolveFailure(StreamRuleResolutionStatus.invalidSelection);
    }
    final cancellation = StreamRequestCancellation();
    control.registerClose(() async {
      cancellation.cancel();
      _notifyCancelled(binding);
    });
    final resolver = StreamRuleResolver(
      transport: binding.session.client,
      approvedHosts: binding.session.approvedHosts,
      requestTimeout:
          request.httpRequestTimeout ?? request.budgetConfig.resolveTimeout,
      clock: request.clock,
      webViewSniffer: request.webViewSniffer,
      webViewTimeout: request.webViewTimeout,
      onWebViewChallengeRequired: request.onWebViewChallengeRequired,
    );
    Future<StreamRuleResolutionResult> runResolve(
      StreamRuleChapterSelection selection,
      bool forceWebViewSniff,
    ) => resolver.resolve(
      rule: match.rule,
      keyword: match.keyword,
      workMatchIndex: StreamRuleCallbackWorkMatchIndex((items) {
        if (match.workIndex < 0 || match.workIndex >= items.length) {
          return null;
        }
        return match.workIndex;
      }),
      chapterSelection: selection,
      cancellation: cancellation,
      forceWebViewSniff: forceWebViewSniff,
      preloadedWorkItem: match.selectedItem,
      preloadedChapterRoads: match.chapterRoads,
    );
    Future<StreamPlayIssuedLease> issueLease(
      StreamMediaLeaseGrant grant,
    ) async {
      final factory = request.leaseFactory;
      if (factory != null) {
        return factory(
          grant,
          transport: binding.session.transport,
          addressPolicy: request.addressPolicy,
          cancellation: cancellation,
        );
      }
      return _defaultLeaseFactory(
        grant,
        transport: binding.session.transport,
        addressPolicy: request.addressPolicy,
        cancellation: cancellation,
        resolveProxyForTesting: request.resolveProxyForTesting,
      );
    }
    var sniffMs = 0;
    var leaseMs = 0;
    String? lastSniffCode;
    String? lastFailureCode;
    void emitTiming({required bool succeeded, String? failureCode}) {
      request.onStartupTiming?.call(
        StreamStartupTimingRecord(
          ruleId: match.rule.document.id,
          preloadedHit: match.preloadedHit,
          chapterMs: match.chapterMs,
          sniffMs: sniffMs,
          leaseMs: leaseMs,
          totalMs: _totalWatch.elapsedMilliseconds,
          succeeded: succeeded,
          sniffCode: lastSniffCode,
          failureCode: failureCode,
        ),
      );
    }

    Future<({StreamMediaLeaseGrant grant, StreamPlayIssuedLease issued})>
    resolveSelection(StreamRuleChapterSelection selection) async {
      final sniffWatch = Stopwatch()..start();
      final result = await runResolve(selection, false);
      sniffWatch.stop();
      sniffMs += sniffWatch.elapsedMilliseconds;
      if (result.diagnosticCode != null) {
        lastSniffCode = result.diagnosticCode;
      }
      if (!result.ok || result.lease == null) {
        if (!cancellation.isCancelled &&
            result.diagnosticCode == 'challenge_window_closed') {
          lastFailureCode = 'challenge_window_closed';
          throw _ResolveFailure(
            StreamRuleResolutionStatus.challengeDetected,
            hint: _resolutionFailureHint(
              StreamRuleResolutionStatus.challengeDetected,
              diagnosticCode: result.diagnosticCode,
              episodeNumber: request.work.episodeNumber,
            ),
          );
        }
        if (cancellation.isCancelled ||
            result.status == StreamRuleResolutionStatus.cancelled) {
          throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
        }
        lastFailureCode = result.diagnosticCode ?? result.status.name;
        throw _ResolveFailure(
          result.status,
          hint: _resolutionFailureHint(
            result.status,
            diagnosticCode: result.diagnosticCode,
            episodeNumber: request.work.episodeNumber,
          ),
        );
      }
      final consumption = result.lease!.consume();
      var grant = consumption.grant;
      if (!consumption.granted || grant == null) {
        lastFailureCode = StreamRuleResolutionStatus.parseFailed.name;
        throw const _ResolveFailure(StreamRuleResolutionStatus.parseFailed);
      }
      StreamPlayIssuedLease issued;
      final leaseWatch = Stopwatch()..start();
      try {
        issued = await issueLease(grant);
      } catch (error) {
        leaseWatch.stop();
        leaseMs += leaseWatch.elapsedMilliseconds;
        if (!match.rule.requiresWebview) {
          lastFailureCode = _leaseFailureCode(error);
          throw _ResolveFailure(
            StreamRuleResolutionStatus.transportFailure,
            hint: _leaseFailureHint(error),
          );
        }
        if (cancellation.isCancelled) {
          throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
        }
        final retrySniffWatch = Stopwatch()..start();
        final retry = await runResolve(selection, true);
        retrySniffWatch.stop();
        sniffMs += retrySniffWatch.elapsedMilliseconds;
        if (retry.diagnosticCode != null) {
          lastSniffCode = retry.diagnosticCode;
        }
        if (!retry.ok || retry.lease == null) {
          if (!cancellation.isCancelled &&
              retry.diagnosticCode == 'challenge_window_closed') {
            lastFailureCode = 'challenge_window_closed';
            throw _ResolveFailure(
              StreamRuleResolutionStatus.challengeDetected,
              hint: _resolutionFailureHint(
                StreamRuleResolutionStatus.challengeDetected,
                diagnosticCode: retry.diagnosticCode,
                episodeNumber: request.work.episodeNumber,
              ),
            );
          }
          if (cancellation.isCancelled ||
              retry.status == StreamRuleResolutionStatus.cancelled) {
            throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
          }
          lastFailureCode = retry.diagnosticCode ?? retry.status.name;
          throw _ResolveFailure(
            retry.status,
            hint: _resolutionFailureHint(
              retry.status,
              diagnosticCode: retry.diagnosticCode,
              episodeNumber: request.work.episodeNumber,
            ),
          );
        }
        final retryConsumption = retry.lease!.consume();
        final retryGrant = retryConsumption.grant;
        if (!retryConsumption.granted || retryGrant == null) {
          lastFailureCode = StreamRuleResolutionStatus.parseFailed.name;
          throw const _ResolveFailure(StreamRuleResolutionStatus.parseFailed);
        }
        final retryLeaseWatch = Stopwatch()..start();
        try {
          issued = await issueLease(retryGrant);
        } catch (retryError) {
          retryLeaseWatch.stop();
          leaseMs += retryLeaseWatch.elapsedMilliseconds;
          lastFailureCode = _leaseFailureCode(retryError);
          throw _ResolveFailure(
            StreamRuleResolutionStatus.transportFailure,
            hint: _leaseFailureHint(retryError),
          );
        }
        retryLeaseWatch.stop();
        leaseMs += retryLeaseWatch.elapsedMilliseconds;
        grant = retryGrant;
      }
      if (leaseWatch.isRunning) {
        leaseWatch.stop();
        leaseMs += leaseWatch.elapsedMilliseconds;
      }
      return (grant: grant, issued: issued);
    }

    final selections = <StreamRuleChapterSelection>[
      match.chapterSelection,
      ...match.fallbackChapterSelections,
    ];
    StreamMediaLeaseGrant? resolvedGrant;
    StreamPlayIssuedLease? resolvedIssued;
    _ResolveFailure? firstHintedFailure;
    _ResolveFailure? lastFailure;
    for (final selection in selections) {
      if (cancellation.isCancelled) {
        throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
      }
      try {
        final resolved = await resolveSelection(selection);
        resolvedGrant = resolved.grant;
        resolvedIssued = resolved.issued;
        break;
      } on _ResolveFailure catch (failure) {
        if (failure.status == StreamRuleResolutionStatus.cancelled ||
            cancellation.isCancelled) {
          rethrow;
        }
        lastFailure = failure;
        if (firstHintedFailure == null &&
            failure.hint != null &&
            failure.hint!.trim().isNotEmpty) {
          firstHintedFailure = failure;
        }
      }
    }
    if (resolvedGrant == null || resolvedIssued == null) {
      final chosen =
          firstHintedFailure ??
          lastFailure ??
          const _ResolveFailure(StreamRuleResolutionStatus.transportFailure);
      emitTiming(
        succeeded: false,
        failureCode: lastFailureCode ?? chosen.status.name,
      );
      throw chosen;
    }
    emitTiming(succeeded: true);
    final grant = resolvedGrant;
    final issued = resolvedIssued;
    if (cancellation.isCancelled) {
      try {
        await issued.release();
      } catch (_) {}
      throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    final evidenceContext = StreamPlayEvidenceContext(
      episode: request.episode,
      source: match.sourceRef,
      mediaUri: grant.mediaUri,
      mediaKind: grant.kind,
      ruleId: match.rule.document.id,
      workName: grant.workName,
      roadName: grant.roadName,
      chapterName: grant.chapterName,
      cancellation: cancellation,
    );
    var evidence = issued.evidence;
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence =
          await _resolveEvidence(request.evidence, evidenceContext) ?? evidence;
    }
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence =
          await _resolveEvidence(request.recovery, evidenceContext) ?? evidence;
    }
    if (!_hasUsableEvidence(evidence, grant, match.sourceRef)) {
      evidence =
          await _resolveEvidence(request.confirmation, evidenceContext) ??
          evidence;
    }
    if (cancellation.isCancelled) {
      try {
        await issued.release();
      } catch (_) {}
      throw const _ResolveFailure(StreamRuleResolutionStatus.cancelled);
    }
    final identity = _buildIdentity(
      sourceRef: match.sourceRef,
      grant: grant,
      evidence: evidence,
    );
    final ownership = _LeaseOwnership(
      issued,
      onTransferredReleased: binding.session.closeOwnedOnce,
    );
    _leases.add(ownership);
    control.registerClose(() async {
      if (!ownership.transferred) await ownership.release();
    });
    final mediaRequest = MediaOpenRequest(uri: issued.uri.toString());
    return StreamResolvedRequest(
      sourceKey: candidate.key,
      payload: _ResolvedStreamPlay(
        initialKey: candidate.key,
        candidate: match.sourceRef,
        binding: binding,
        identity: identity,
        mediaRequest: mediaRequest,
        ownership: ownership,
      ),
    );
  }

  Future<StreamPlayAssetEvidence?> _resolveEvidence(
    StreamPlayEvidenceCallback? callback,
    StreamPlayEvidenceContext context,
  ) async {
    if (callback == null || context.cancellation.isCancelled) return null;
    try {
      return await callback(context);
    } catch (_) {
      return null;
    }
  }

  Future<StreamOpenAttemptResult> _open(
    SourceItemRef candidate,
    StreamResolvedRequest resolved,
    StreamOpenTaskControl control,
  ) async {
    final payload = resolved.payload;
    if (payload is! _ResolvedStreamPlay ||
        resolved.sourceKey != candidate.key ||
        payload.initialKey != candidate.key ||
        payload.candidate.key != payload.identity.sourceKey ||
        payload.candidate.kind != MediaSourceKind.communityExtension) {
      if (payload is _ResolvedStreamPlay) {
        await payload.ownership.release();
      }
      return const StreamOpenAttemptResult.shard(
        StreamOpenShardFailure.outputInvalid,
      );
    }
    final ownership = payload.ownership;
    final binding = payload.binding;
    control.registerClose(() async {
      if (!ownership.transferred) await ownership.release();
      _notifyCancelled(binding);
    });
    if (control.cancelled) {
      await ownership.release();
      _notifyCancelled(binding);
      return const StreamOpenAttemptResult.shard(
        StreamOpenShardFailure.outputInvalid,
      );
    }
    final handoff = StreamPlayOpenHandoff(
      identity: payload.identity,
      source: payload.candidate,
      request: payload.mediaRequest,
      release: ownership.release,
    );
    bool accepted;
    try {
      accepted = await request.open(handoff);
    } catch (_) {
      await ownership.release();
      return const StreamOpenAttemptResult.shard(
        StreamOpenShardFailure.unexpected,
      );
    }
    if (!accepted || control.cancelled) {
      await ownership.release();
      return const StreamOpenAttemptResult.shard(
        StreamOpenShardFailure.outputInvalid,
      );
    }
    ownership.transfer();
    binding.session.markLeaseTransferred();
    _leases.remove(ownership);
    return const StreamOpenAttemptResult.opened();
  }

  StreamIdentity _buildIdentity({
    required SourceItemRef sourceRef,
    required StreamMediaLeaseGrant grant,
    required StreamPlayAssetEvidence? evidence,
  }) {
    final assetRevision =
        _strongEtagRevision(evidence, grant, sourceRef) ??
        _sourceRevision(evidence, sourceRef);
    final baseBinding = 'bind:${_digest('v1\u0000${_sourceSeed(sourceRef)}')}';
    final confirmed = evidence?.confirmedBindingRevision?.trim();
    final bindingRevision = confirmed == null || confirmed.isEmpty
        ? baseBinding
        : 'bind:${_digest('v1\u0000${_sourceSeed(sourceRef)}'
              '\u0000confirmed\u0000$confirmed')}';
    final part =
        request.work.segmentPart != StreamSegmentPart.none ||
            request.work.segmentNumber != null
        ? 'segment:${request.work.segmentPart.name}:'
              '${request.work.segmentNumber ?? ''}'
        : null;
    return StreamIdentity(
      episode: request.episode,
      sourceKey: sourceRef.key,
      assetRevision: assetRevision,
      bindingRevision: bindingRevision,
      part: part,
      conflicted: evidence?.conflicted ?? false,
      revoked: evidence?.revoked ?? false,
    );
  }

  Future<StreamRuleHttpResult> _fetchForProbe(
    _RuleCandidate binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
  ) {
    final blocked = binding.session.client.validateOutbound(request);
    if (blocked != null) {
      return Future<StreamRuleHttpResult>.value(
        StreamRuleHttpResult.failure(blocked),
      );
    }
    if (cancellation.isCancelled) {
      return Future<StreamRuleHttpResult>.value(
        const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
      );
    }
    final local = StreamRequestCancellation();
    unawaited(cancellation.whenCancelled.then((_) => local.cancel()));
    final completer = Completer<StreamRuleHttpResult>();
    final timer = Timer(timeout, () {
      if (completer.isCompleted) return;
      local.cancel();
      completer.complete(
        const StreamRuleHttpResult.failure(StreamFetchStatus.timeout),
      );
    });
    unawaited(
      cancellation.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
        );
      }),
    );
    Future<StreamRuleHttpResult>.sync(
      () => binding.session.client.send(request, cancellation: local),
    ).then(
      (result) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(result);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError),
        );
      },
    );
    return completer.future;
  }

  Future<_ProbeStageFetchResult> _fetchForProbeStage(
    _RuleCandidate binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat, {
    required bool allowWebViewCapture,
  }) async {
    final initial = await _fetchForProbe(
      binding,
      request,
      cancellation,
      timeout,
    );
    final canUseWebView =
        binding.rule.requiresWebview || this.request.webViewSniffer != null;
    if (!canUseWebView ||
        !allowWebViewCapture ||
        !_probeBlocked(initial, request)) {
      return _ProbeStageFetchResult(initial);
    }
    final captured = await _captureForProbeStage(
      binding,
      request,
      cancellation,
      timeout,
      responseFormat,
    );
    return _ProbeStageFetchResult(captured, usedWebView: true);
  }

  Future<StreamRuleHttpResult> _captureForProbeStage(
    _RuleCandidate binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat,
  ) async {
    final capture = await captureStreamRulePage(
      sniffer: this.request.webViewSniffer,
      url: request.uri,
      approvedHosts: binding.approvedHosts,
      preferText: responseFormat == StreamRuleResponseFormat.api,
      headers: request.headers,
      timeout: this.request.webViewTimeout,
      cancel: cancellation,
      sessionId: nextPageCaptureSessionId(binding.rule),
      onChallengeRequired: this.request.onWebViewChallengeRequired,
    );
    if (capture.ok) return StreamRuleHttpResult.success(capture.response!);
    final status = capture.status;
    if (status == StreamRuleResolutionStatus.timeout) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.timeout);
    }
    if (status == StreamRuleResolutionStatus.cancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    }
    if (status == StreamRuleResolutionStatus.challengeDetected ||
        status == StreamRuleResolutionStatus.siteBlocked) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError);
    }
    return const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError);
  }

  bool _probeBlocked(
    StreamRuleHttpResult result,
    StreamRuleTransportRequest request,
  ) {
    if (request.method.toUpperCase() != 'GET') return false;
    if (result.ok && result.response != null) {
      final response = result.response!;
      if (_isWebViewFallbackHttpStatus(response.statusCode)) {
        return true;
      }
      return streamRuleLooksLikeChallenge(response.headers, response.bodyText);
    }
    final statusCode = result.statusCode;
    if (statusCode != null && _isWebViewFallbackHttpStatus(statusCode)) {
      return true;
    }
    return result.status == StreamFetchStatus.tlsError ||
        result.status == StreamFetchStatus.unreachable ||
        result.status == StreamFetchStatus.protocolError;
  }

  static bool _isWebViewFallbackHttpStatus(int statusCode) =>
      statusCode == 403 ||
      statusCode == 429 ||
      statusCode == 503 ||
      statusCode == 520 ||
      statusCode == 521 ||
      statusCode == 522 ||
      statusCode == 525;

  void _notifyCancelled(_RuleCandidate binding) {
    if (!_cancelledKeys.add(binding.candidate.key)) return;
    final source = finalSourceFor(binding.candidate.key) ?? binding.candidate;
    request.onCancel?.call(source);
  }

  Future<void> releaseUntransferred() async {
    final pending = _leases
        .where((ownership) => !ownership.transferred)
        .toList(growable: false);
    for (final ownership in pending) {
      await ownership.release();
    }
    _leases.clear();
  }

  void closeAllOwnedTransports() {
    for (final binding in _order) {
      binding.session.closeOwnedOnce();
    }
  }

  void closeUntransferredOwnedTransports() {
    for (final binding in _order) {
      if (!binding.session.hasTransferredLease) {
        binding.session.closeOwnedOnce();
      }
    }
  }
}

final class _RuleCandidate {
  const _RuleCandidate({
    required this.rule,
    required this.candidate,
    required this.approvedHosts,
    required this.session,
  });

  final CompiledStreamRule rule;
  final SourceItemRef candidate;
  final Set<String> approvedHosts;
  final _RuleHttpSession session;
}

final class _RuleHttpSession {
  _RuleHttpSession({
    required this.approvedHosts,
    required this.client,
    required this.transport,
    required this.ownsTransport,
  });

  final Set<String> approvedHosts;
  final _RuleScopedHttpClient client;
  final StreamTransport transport;
  final bool ownsTransport;
  bool _leaseTransferred = false;
  bool _closed = false;

  bool get hasTransferredLease => _leaseTransferred;

  void markLeaseTransferred() {
    _leaseTransferred = true;
  }

  void closeOwnedOnce() {
    if (_closed) return;
    _closed = true;
    if (ownsTransport) transport.close();
  }
}

final class _RuleScopedHttpClient implements StreamRuleHttpClient {
  _RuleScopedHttpClient(this._inner, this._approvedHosts);

  final StreamRuleHttpClient _inner;
  final Set<String> _approvedHosts;
  final Map<String, StreamRuleHttpResult> _cache =
      <String, StreamRuleHttpResult>{};

  StreamFetchStatus? validateOutbound(StreamRuleTransportRequest request) {
    if (request.method != 'GET' && request.method != 'POST') {
      return StreamFetchStatus.invalidRequest;
    }
    final uri = request.uri;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return StreamFetchStatus.schemeNotAllowed;
    }
    if (uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        !StreamRuleUrlGuard.isSafeUri(uri)) {
      return StreamFetchStatus.invalidRequest;
    }
    final host = uri.host.toLowerCase();
    if (host.endsWith('.') || !_approvedHosts.contains(host)) {
      return StreamFetchStatus.hostNotAllowed;
    }
    for (final entry in request.headers.entries) {
      try {
        StreamRuleSafety.validateHeader(entry.key, entry.value);
      } on StreamRuleFormatException {
        return StreamFetchStatus.blockedHeader;
      }
    }
    return null;
  }

  @override
  Future<StreamRuleHttpResult> send(
    StreamRuleTransportRequest request, {
    required StreamRequestCancellation cancellation,
  }) {
    if (cancellation.isCancelled) {
      return Future<StreamRuleHttpResult>.value(
        const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
      );
    }
    final invalid = validateOutbound(request);
    if (invalid != null) {
      return Future<StreamRuleHttpResult>.value(
        StreamRuleHttpResult.failure(invalid),
      );
    }
    final cacheable =
        request.stage == StreamRuleStageKind.search ||
        request.stage == StreamRuleStageKind.chapter;
    final key = cacheable ? _requestKey(request) : null;
    if (key != null) {
      final cached = _cache[key];
      if (cached != null) {
        return Future<StreamRuleHttpResult>.value(cached);
      }
    }
    return Future<StreamRuleHttpResult>.sync(
      () => _inner.send(request, cancellation: cancellation),
    ).then(
      (result) {
        final checked = _checkFinalAuthority(request, result);
        if (key != null && checked.ok) _cache[key] = checked;
        return checked;
      },
      onError: (Object error, StackTrace stackTrace) =>
          const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError),
    );
  }

  StreamRuleHttpResult _checkFinalAuthority(
    StreamRuleTransportRequest request,
    StreamRuleHttpResult result,
  ) {
    if (!result.ok || result.response == null) return result;
    final response = result.response!;
    final finalUri = response.finalUri ?? request.uri;
    final finalScheme = finalUri.scheme.toLowerCase();
    if ((finalScheme != 'http' && finalScheme != 'https') ||
        finalUri.userInfo.isNotEmpty ||
        finalUri.hasFragment) {
      return const StreamRuleHttpResult.failure(
        StreamFetchStatus.blockedRedirect,
      );
    }
    final host = finalUri.host.toLowerCase();
    if (host.endsWith('.') || !_approvedHosts.contains(host)) {
      return const StreamRuleHttpResult.failure(
        StreamFetchStatus.blockedRedirect,
      );
    }
    return result;
  }

  static String _requestKey(StreamRuleTransportRequest request) {
    final headers = request.headers.entries
        .map((entry) => '${entry.key.toLowerCase()}:${entry.value}')
        .toList(growable: false)
      ..sort();
    return <String>[
      request.stage.name,
      request.format.name,
      request.method,
      request.uri.toString(),
      headers.join(';'),
      request.bodyText ?? '',
    ].join('\u0000');
  }
}

final class _ProbeStageFetchResult {
  const _ProbeStageFetchResult(this.result, {this.usedWebView = false});

  final StreamRuleHttpResult result;
  final bool usedWebView;
}

final class _ProbedMatch {
  const _ProbedMatch({
    required this.rule,
    required this.keyword,
    required this.workIndex,
    required this.selectedItem,
    required this.chapterRoads,
    required this.chapterSelection,
    required this.sourceRef,
    this.fallbackChapterSelections = const <StreamRuleChapterSelection>[],
    this.preloadedHit = false,
    this.chapterMs = 0,
  });

  final CompiledStreamRule rule;
  final String keyword;
  final int workIndex;
  final StreamRuleSearchItem selectedItem;
  final List<StreamRuleChapterRoad> chapterRoads;
  final StreamRuleChapterSelection chapterSelection;
  final SourceItemRef sourceRef;
  final List<StreamRuleChapterSelection> fallbackChapterSelections;
  final bool preloadedHit;
  final int chapterMs;
}

final class _SelectedWorkMatch {
  const _SelectedWorkMatch({
    required this.keyword,
    required this.index,
    required this.item,
    required this.confirmedSeasonNumber,
  });

  final String keyword;
  final int index;
  final StreamRuleSearchItem item;
  final int? confirmedSeasonNumber;
}

final class _ProbeOutcome {
  const _ProbeOutcome._(this.probe, this.match);

  const _ProbeOutcome.failure(StreamProbeResult result) : this._(result, null);
  const _ProbeOutcome.matched(_ProbedMatch match)
    : this._(const StreamProbeResult.matched(), match);

  final StreamProbeResult probe;
  final _ProbedMatch? match;
}

final class _ResolvedStreamPlay {
  const _ResolvedStreamPlay({
    required this.initialKey,
    required this.candidate,
    required this.binding,
    required this.identity,
    required this.mediaRequest,
    required this.ownership,
  });

  final SourceItemKey initialKey;
  final SourceItemRef candidate;
  final _RuleCandidate binding;
  final StreamIdentity identity;
  final MediaOpenRequest mediaRequest;
  final _LeaseOwnership ownership;
}

final class _LeaseOwnership {
  _LeaseOwnership(this._lease, {required this.onTransferredReleased});

  final StreamPlayIssuedLease _lease;
  final void Function()? onTransferredReleased;
  bool _transferred = false;
  bool _released = false;
  bool _hookCalled = false;
  Future<void>? _releaseFuture;

  bool get transferred => _transferred;

  Future<void> release() {
    final existing = _releaseFuture;
    if (existing != null) return existing;
    final future = _release();
    _releaseFuture = future;
    return future;
  }

  Future<void> _release() async {
    _released = true;
    try {
      await _lease.release();
    } catch (_) {}
    _fireHookIfNeeded();
  }

  void transfer() {
    _transferred = true;
    if (_released) _fireHookIfNeeded();
  }

  void _fireHookIfNeeded() {
    if (!_transferred || _hookCalled) return;
    _hookCalled = true;
    onTransferredReleased?.call();
  }
}

final class _ResolveFailure implements Exception, StreamOpenFailureHint {
  const _ResolveFailure(this.status, {this.hint});

  final StreamRuleResolutionStatus status;
  final String? hint;

  @override
  String get userHint => hint ?? '';

  @override
  String toString() => 'StreamPlayResolveFailure(${status.name})';
}

String _resolutionFailureHint(
  StreamRuleResolutionStatus status, {
  String? diagnosticCode,
  int? episodeNumber,
}) {
  if (diagnosticCode == 'challenge_window_closed') {
    return '人机验证未完成，请重试';
  }
  if (status == StreamRuleResolutionStatus.timeout &&
      diagnosticCode != null &&
      diagnosticCode.startsWith('webview_timeout:iframe:')) {
    final depth = int.tryParse(
      diagnosticCode.substring('webview_timeout:iframe:'.length),
    );
    if (depth != null && depth > 0) {
      return '嗅探超时（已跟进 $depth 层嵌套页）';
    }
  }
  return switch (status) {
    StreamRuleResolutionStatus.timeout => '嗅探超时',
    StreamRuleResolutionStatus.challengeDetected => '人机验证未完成',
    StreamRuleResolutionStatus.siteBlocked => '站点拦截（403/503），请切换节点或换源',
    StreamRuleResolutionStatus.noWorkMatch => '片源未收录该番',
    StreamRuleResolutionStatus.noChapters =>
      episodeNumber != null ? '未匹配到第$episodeNumber集' : '片源未匹配到章节',
    StreamRuleResolutionStatus.noMedia => '未嗅探到可用媒体',
    StreamRuleResolutionStatus.unsafeMedia => '媒体地址受限',
    StreamRuleResolutionStatus.httpError => '站点返回错误（403/503）',
    StreamRuleResolutionStatus.parseFailed => '响应解析失败',
    StreamRuleResolutionStatus.transportFailure => '网络请求失败',
    StreamRuleResolutionStatus.invalidRule => '规则无效',
    StreamRuleResolutionStatus.invalidSelection => '章节选择无效',
    StreamRuleResolutionStatus.cancelled => '',
    StreamRuleResolutionStatus.ok => '',
  };
}

String _leaseFailureCode(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode?.trim();
    if (detail != null && detail.isNotEmpty) return 'hls:$detail';
    return 'hls:${error.error.name}';
  }
  if (error is StreamRangeLeaseException) {
    return 'mp4:${error.reason.name}';
  }
  return 'lease_error';
}

String _leaseFailureHint(Object error) {
  if (error is StreamMediaLeaseException) {
    final detail = error.detailCode ?? '';
    if (detail.startsWith('http:403')) return '拉流 403 防盗链拒绝';
    if (detail.startsWith('http:')) return '流媒体上游拒绝';
    if (detail.startsWith('playlist:')) return '播放列表格式不支持';
    return switch (error.error) {
      StreamMediaLeaseError.upstreamTimeout => '拉流超时',
      StreamMediaLeaseError.unsupportedEncryption => '流媒体加密不受支持',
      StreamMediaLeaseError.crossOriginReference => '流媒体跨域受限',
      StreamMediaLeaseError.upstreamContentType => '播放列表格式不支持',
      StreamMediaLeaseError.upstreamFailed => '流媒体上游拒绝',
      StreamMediaLeaseError.sourceRejected => '播放源被拒绝',
      _ => '流媒体租约失败',
    };
  }
  if (error is StreamRangeLeaseException) {
    return switch (error.reason) {
      StreamRangeLeaseError.upstreamRejected => '拉流 403 防盗链拒绝',
      StreamRangeLeaseError.timeout => '拉流超时',
      StreamRangeLeaseError.blockedAddress ||
      StreamRangeLeaseError.blockedHeader ||
      StreamRangeLeaseError.forbiddenRequest => '媒体地址或请求头被拒绝',
      StreamRangeLeaseError.entityChanged ||
      StreamRangeLeaseError.protocolError ||
      StreamRangeLeaseError.shortRead => '媒体分片响应异常',
      _ => '固定媒体租约失败',
    };
  }
  return '';
}

bool _hasUsableEvidence(
  StreamPlayAssetEvidence? evidence,
  StreamMediaLeaseGrant grant,
  SourceItemRef sourceRef,
) =>
    _strongEtagRevision(evidence, grant, sourceRef) != null ||
    _sourceRevision(evidence, sourceRef) != null ||
    (evidence?.confirmedBindingRevision?.trim().isNotEmpty ?? false) ||
    (evidence?.revoked ?? false) ||
    (evidence?.conflicted ?? false);

String? _strongEtagRevision(
  StreamPlayAssetEvidence? evidence,
  StreamMediaLeaseGrant grant,
  SourceItemRef sourceRef,
) {
  if (evidence == null) return null;
  final etag = _normalizeStrongEtag(evidence.strongEtag);
  if (etag == null) return null;
  final originText = evidence.etagOrigin?.trim();
  final resourcePath = evidence.etagResourcePath?.trim();
  if (originText == null || originText.isEmpty) return null;
  if (resourcePath == null || resourcePath.isEmpty) return null;
  final mediaOrigin = _canonicalOrigin(grant.mediaUri);
  final evidenceOrigin = _canonicalOriginText(originText);
  if (mediaOrigin == null || evidenceOrigin == null) return null;
  if (mediaOrigin != evidenceOrigin) return null;
  if (grant.mediaUri.path != resourcePath) return null;
  final seed = <String>[
    _sourceSeed(sourceRef),
    mediaOrigin,
    grant.mediaUri.path,
    etag,
  ].join('\u0000');
  return 'etag:${_digest(seed)}';
}

String? _sourceRevision(
  StreamPlayAssetEvidence? evidence,
  SourceItemRef sourceRef,
) {
  final value = evidence?.sourceRevision?.trim();
  if (value == null || value.isEmpty) return null;
  return 'src:${_digest('${_sourceSeed(sourceRef)}\u0000$value')}';
}

String _sourceSeed(SourceItemRef sourceRef) =>
    '${sourceRef.endpointId}\u0000${sourceRef.providerItemId}';

String? _normalizeStrongEtag(String? raw) {
  if (raw == null) return null;
  final value = raw.trim();
  if (value.length < 2 ||
      value.startsWith('W/') ||
      value.startsWith('w/') ||
      !value.startsWith('"') ||
      !value.endsWith('"')) {
    return null;
  }
  if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) return null;
  return value;
}

String? _canonicalOrigin(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  final host = uri.host.toLowerCase();
  if (host.isEmpty) return null;
  final defaultPort = scheme == 'https' ? 443 : 80;
  final port = uri.hasPort ? uri.port : defaultPort;
  if (port <= 0 || port > 65535) return null;
  return port == defaultPort ? '$scheme://$host' : '$scheme://$host:$port';
}

String? _canonicalOriginText(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null) return null;
  return _canonicalOrigin(uri);
}

Set<String> _ruleApprovedHosts(CompiledStreamRule rule) {
  final hosts = <String>{};
  final baseUri = rule.baseUri;
  if (baseUri != null) {
    final host = baseUri.host.toLowerCase();
    if (_isValidHost(host)) hosts.add(host);
  }
  for (final stage in rule.stages.values) {
    final templateHost = _literalTemplateHost(stage.urlTemplate);
    if (templateHost != null) hosts.add(templateHost);
    final itemHost = _literalTemplateHost(stage.itemUrlTemplate);
    if (itemHost != null) hosts.add(itemHost);
  }
  return Set<String>.unmodifiable(hosts);
}

String? _literalTemplateHost(String? template) {
  if (template == null) return null;
  final trimmed = template.trim();
  if (trimmed.isEmpty) return null;
  final match = RegExp(
    r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)',
  ).firstMatch(trimmed);
  if (match == null) return null;
  final scheme = match.group(1)!.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return null;
  final authority = match.group(2)!;
  if (authority.contains('{') ||
      authority.contains('}') ||
      authority.contains('@') ||
      authority.contains('\\') ||
      authority.contains('%')) {
    return null;
  }
  final uri = Uri.tryParse('$scheme://$authority');
  if (uri == null || uri.host.isEmpty) return null;
  final host = uri.host.toLowerCase();
  if (!_isValidHost(host)) return null;
  return host;
}

bool _isValidHost(String host) {
  if (host.isEmpty ||
      host.length > 253 ||
      host.endsWith('.') ||
      host.contains(':') ||
      host.contains('/') ||
      host.contains('@') ||
      host.contains(' ')) {
    return false;
  }
  final labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
  return host.split('.').every(labelPattern.hasMatch);
}

String _stableWorkIdentity(StreamRuleSearchItem item) {
  final parts = <String>[
    (item.id ?? '').trim(),
    (item.source ?? '').trim(),
    _stablePath(item.url),
    item.name.trim(),
  ].where((part) => part.isNotEmpty).toList(growable: false);
  return parts.join('|');
}

String _stableRoadIdentity(StreamRuleChapterRoad road, int roadIndex) {
  final name = road.name.trim();
  return <String>[
    name.isNotEmpty ? name : 'road:$roadIndex',
    '${road.number}',
  ].join('|');
}

String _stableChapterIdentity(StreamRuleChapter chapter, int chapterIndex) {
  final id = (chapter.id ?? '').trim();
  final name = chapter.name.trim();
  final path = _stablePathFromRaw(chapter.rawUrl);
  final resolvedPath = _stablePath(chapter.url);
  final parts = <String>[
    if (id.isNotEmpty) id,
    if (name.isNotEmpty) name,
    if (path.isNotEmpty) path else resolvedPath,
  ];
  if (parts.isEmpty) parts.add('chapter:$chapterIndex');
  return parts.join('|');
}

String _stablePath(Uri? uri) {
  if (uri == null) return '';
  return uri.path.trim();
}

String _stablePathFromRaw(String? raw) {
  if (raw == null) return '';
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return '';
  return parsed.path.trim();
}

String _digest(String value) =>
    sha256.convert(utf8.encode(value)).toString().substring(0, 24);

List<String> _alternateTitles(StreamRuleSearchItem item) {
  final titles = <String>[];
  for (final key in const <String>[
    'aliases',
    'alternateTitles',
    'alternativeTitles',
    'otherNames',
  ]) {
    final raw = item.extra[key];
    if (raw == null) continue;
    for (final part in raw.split(RegExp(r'[|;,，；]'))) {
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) titles.add(trimmed);
    }
  }
  return titles;
}

int? _candidateYear(StreamRuleSearchItem item) =>
    int.tryParse(item.extra['year']?.trim() ?? '');

int? _confirmedSearchSeason(
  StreamSearchMatch match,
  StreamEpisodeQuery work,
) {
  final expectedSeason = work.seasonNumber ?? 1;
  final parsed = match.parsedSeasonNumber;
  if (parsed != null) return parsed == expectedSeason ? parsed : null;
  return expectedSeason == 1 ? 1 : null;
}

int? _confirmedLockedWorkSeason(
  StreamRuleSearchItem item,
  StreamEpisodeQuery work,
) {
  final expectedSeason = work.seasonNumber ?? 1;
  final explicitSeasons = extractExplicitStreamSeasonNumbers(item.name);
  if (explicitSeasons.length > 1) return null;
  if (explicitSeasons.length == 1 && explicitSeasons.single != expectedSeason) {
    return null;
  }
  return expectedSeason;
}

StreamProbeResult _probeFetchFailure(StreamFetchStatus status) {
  if (status == StreamFetchStatus.timeout) {
    return const StreamProbeResult.shard(StreamOpenShardFailure.probeTimeout);
  }
  if (status == StreamFetchStatus.httpError) {
    return StreamProbeResult.business(StreamOpenBusinessFailure.unavailable);
  }
  return const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport);
}

StreamOpenBusinessFailure _classifySearchFailure(
  StreamSearchMatchResult result,
) {
  if (result.matches.any(
    (match) =>
        match.reason == StreamMatchReason.seasonMismatch ||
        match.reason == StreamMatchReason.seasonUnconfirmed ||
        match.reason == StreamMatchReason.seasonConflict,
  )) {
    return StreamOpenBusinessFailure.wrongSeason;
  }
  if (result.matches.any(
    (match) => match.reason == StreamMatchReason.queryInvalid,
  )) {
    return StreamOpenBusinessFailure.rejected;
  }
  return StreamOpenBusinessFailure.wrongWork;
}

StreamOpenBusinessFailure _classifyChapterFailure(
  List<StreamRoadMatchResult> roads,
) {
  final reasons = <StreamMatchReason>[
    for (final road in roads)
      for (final match in road.matches) match.reason,
  ];
  if (reasons.any(
    (reason) =>
        reason == StreamMatchReason.seasonMismatch ||
        reason == StreamMatchReason.seasonUnconfirmed ||
        reason == StreamMatchReason.seasonConflict,
  )) {
    return StreamOpenBusinessFailure.wrongSeason;
  }
  if (reasons.contains(StreamMatchReason.queryInvalid)) {
    return StreamOpenBusinessFailure.rejected;
  }
  return StreamOpenBusinessFailure.wrongEpisode;
}

Future<StreamPlayIssuedLease> _defaultLeaseFactory(
  StreamMediaLeaseGrant grant, {
  required StreamTransport transport,
  required StreamAddressPolicy addressPolicy,
  required StreamRequestCancellation cancellation,
  Future<ResolvedProxy> Function()? resolveProxyForTesting,
}) async {
  final publicCdn = !(addressPolicy.isLoopbackTest &&
      grant.mediaUri.scheme.toLowerCase() == 'http');
  final mediaTransport = StreamTransport(
    allowedHosts: publicCdn ? const <String>{} : <String>{grant.mediaUri.host},
    addressPolicy: addressPolicy,
    hostPolicy: publicCdn
        ? StreamTransportHostPolicy.publicHttpsMediaOnly
        : StreamTransportHostPolicy.explicitAllowlist,
    resolveProxyForTesting: resolveProxyForTesting,
  );
  StreamRangeLeaseManager? rangeManager;
  try {
    switch (grant.kind) {
      case StreamMediaKind.hls:
        final lease = await StreamMediaLease.start(
          transport: mediaTransport,
          sourceUri: grant.mediaUri,
          headers: grant.headers,
          cancellation: cancellation,
        );
        return StreamPlayIssuedLease(
          uri: lease.manifestUri,
          release: () async {
            try {
              await lease.release();
            } finally {
              mediaTransport.close();
            }
          },
        );
      case StreamMediaKind.mp4:
        final manager = StreamRangeLeaseManager(
          transport: mediaTransport,
          addressPolicy: addressPolicy,
        );
        rangeManager = manager;
        final lease = await manager.open(
          sourceUri: grant.mediaUri,
          headers: grant.headers,
          cancellation: cancellation,
        );
        final strongEtag = lease.validatedStrongEtag;
        final evidence = strongEtag == null
            ? null
            : StreamPlayAssetEvidence(
                strongEtag: strongEtag,
                etagOrigin: grant.mediaUri.origin,
                etagResourcePath: grant.mediaUri.path,
              );
        return StreamPlayIssuedLease(
          uri: lease.uri,
          evidence: evidence,
          release: () async {
            try {
              await lease.release();
            } finally {
              try {
                await manager.close();
              } finally {
                mediaTransport.close();
              }
            }
          },
        );
    }
  } catch (_) {
    final managerToClose = rangeManager;
    if (managerToClose != null) {
      try {
        await managerToClose.close();
      } catch (_) {}
    }
    mediaTransport.close();
    rethrow;
  }
}
