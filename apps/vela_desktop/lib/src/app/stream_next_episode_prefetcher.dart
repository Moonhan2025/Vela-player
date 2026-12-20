import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_transport.dart';
import '../quality/windows_proxy_resolver.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import 'stream_open_budget.dart';

@immutable
final class StreamPlayChapter {
  const StreamPlayChapter({
    required this.episode,
    required this.query,
    required this.displayTitle,
    required this.seriesTitle,
    this.subjectId,
    this.resolveLocalEpisode,
    this.seasonNumber,
    this.episodeNumber,
    this.isNonMainFeature = false,
    this.duration,
  });

  final LogicalEpisodeKey episode;
  final StreamEpisodeQuery query;
  final String displayTitle;
  final String seriesTitle;
  final int? subjectId;
  final Future<LogicalEpisodeKey?> Function()? resolveLocalEpisode;
  final int? seasonNumber;
  final int? episodeNumber;
  final bool isNonMainFeature;
  final Duration? duration;
}

final RegExp _streamSeasonSuffixPattern = RegExp(
  r'(?:[\(（\[【]\s*)?(?:第\s*[0-9零〇一二两三四五六七八九十百]+\s*[季期]|'
  r'[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)(?:\s*[\)）\]】])?\s*$',
  caseSensitive: false,
);

final RegExp _streamLatinSeasonSuffix = RegExp(
  r'^(?:[Ss](?:eason)?\s*0*[0-9]{1,2}|'
  r'[0-9]{1,2}(?:st|nd|rd|th)\s+[Ss]eason)',
  caseSensitive: false,
);

bool _isStreamAsciiAlphaNumeric(int codeUnit) =>
    (codeUnit >= 0x30 && codeUnit <= 0x39) || (codeUnit >= 0x41 && codeUnit <= 0x5A) || (codeUnit >= 0x61 && codeUnit <= 0x7A);

/// Strips trailing season suffixes repeatedly while preserving ASCII word
/// boundaries. Shared with stream discovery/recent-resume alias expansion.
String? stripStreamSeasonBaseAlias(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == null || trimmed.isEmpty) return null;
  var working = trimmed;
  var stripped = false;
  while (true) {
    final match = _streamSeasonSuffixPattern.firstMatch(working);
    if (match == null) break;
    final before = working.substring(0, match.start);
    final token = match.group(0)!;
    final unprefixed = token.replaceFirst(RegExp(r'^[\(（\[【]\s*'), '');
    if (_streamLatinSeasonSuffix.hasMatch(unprefixed) &&
        before.isNotEmpty &&
        _isStreamAsciiAlphaNumeric(before.codeUnitAt(before.length - 1))) {
      break;
    }
    final next = before.trimRight();
    if (next.isEmpty || next == working) break;
    working = next;
    stripped = true;
  }
  return stripped ? working : null;
}

/// Expands aliases by placing stripped base aliases first, then raw trimmed
/// aliases, preserving order and uniqueness.
List<String> expandStreamSearchAliases(Iterable<String?> rawAliases) {
  final values = rawAliases.toList(growable: false);
  final seen = <String>{};
  final aliases = <String>[];
  void add(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    if (seen.add(trimmed)) aliases.add(trimmed);
  }

  for (final raw in values) {
    add(stripStreamSeasonBaseAlias(raw));
  }
  for (final raw in values) {
    add(raw);
  }
  return List<String>.unmodifiable(aliases);
}

String encodeStreamRuleSourceId(String ruleId, String version) =>
    'stream-rule:${Uri.encodeComponent(ruleId)}:${Uri.encodeComponent(version)}';

({String ruleId, String version})? decodeStreamRuleSourceId(String? sourceId) {
  if (sourceId == null) return null;
  const prefix = 'stream-rule:';
  if (!sourceId.startsWith(prefix)) return null;
  final rest = sourceId.substring(prefix.length);
  final split = rest.indexOf(':');
  if (split <= 0 || split >= rest.length - 1) return null;
  try {
    final ruleId = Uri.decodeComponent(rest.substring(0, split));
    final version = Uri.decodeComponent(rest.substring(split + 1));
    if (ruleId.trim().isEmpty || version.trim().isEmpty) return null;
    return (ruleId: ruleId, version: version);
  } catch (_) {
    return null;
  }
}

String encodeStreamRoadRouteId(String roadName) => 'stream-road:${base64Url.encode(utf8.encode(roadName.trim()))}';

String? decodeStreamRoadRouteId(String? routeId) {
  if (routeId == null || !routeId.startsWith('stream-road:')) return null;
  try {
    final value = utf8.decode(base64Url.decode(base64Url.normalize(routeId.substring('stream-road:'.length)))).trim();
    return value.isEmpty ? null : value;
  } catch (_) {
    return null;
  }
}

@immutable
base class StreamEpisodeProbeInput {
  StreamEpisodeProbeInput({
    required Iterable<CompiledStreamRule> rules,
    required this.work,
    required this.episode,
    this.manualRuleId,
    this.manualRoadName,
    this.manualRoadIndex,
    this.manualWorkKeyword,
    this.manualWorkIndex,
    this.manualWorkItem,
    this.httpClient,
    this.transport,
    this.addressPolicy = const StreamAddressPolicy.desktop(),
    this.resolveProxyForTesting,
    this.budgetConfig = const StreamOpenBudgetConfig(),
    this.clock,
    this.webViewTimeout = const Duration(seconds: 90),
    this.onWebViewChallengeRequired,
    this.httpRequestTimeout,
    this.next,
  }) : rules = List<CompiledStreamRule>.unmodifiable(rules);
  final List<CompiledStreamRule> rules;
  final StreamEpisodeQuery work;
  final LogicalEpisodeKey episode;
  final String? manualRuleId;
  final String? manualRoadName;
  final int? manualRoadIndex;
  final String? manualWorkKeyword;
  final int? manualWorkIndex;
  final StreamRuleSearchItem? manualWorkItem;
  final StreamRuleHttpClient? httpClient;
  final StreamTransport? transport;
  final StreamAddressPolicy addressPolicy;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  final StreamOpenBudgetConfig budgetConfig;
  final DateTime Function()? clock;
  final Duration webViewTimeout;
  final WebViewChallengeCallback? onWebViewChallengeRequired;
  final Duration? httpRequestTimeout;
  final ({LogicalEpisodeKey episode, StreamEpisodeQuery work})? next;
}

/// One per playback session. Only cache the resolver's short-lived,
/// single-use media lease. Never create a range/HLS server in the background.
final class StreamNextEpisodePrefetcher {
  StreamNextEpisodePrefetcher({this.preferences}) {
    preferences?.addListener(_checkMemory);
  }

  final ValueListenable<AppRuntimePreferences>? preferences;
  bool get _disabled => _disposed || (preferences?.value.lowMemoryMode ?? false);
  void _checkMemory() {
    if (_disabled) cancel();
  }

  bool _disposed = false;
  StreamRequestCancellation? _flight;
  PreparedStreamEpisode? _ready;
  StreamEpisodeProbeInput? _next;
  Timer? _expiry;
  bool _started = false;

  void cancel() {
    _flight?.cancel();
    _flight = null;
    _expiry?.cancel();
    _expiry = null;
    _next = null;
    _started = false;
    _ready = null;
  }

  void dispose() {
    _disposed = true;
    preferences?.removeListener(_checkMemory);
    cancel();
  }

  void arm(StreamEpisodeProbeInput request, CompiledStreamRule rule) {
    final next = request.next;
    if (next == null || _disabled || next.episode == request.episode || next.episode.resolvedSeriesId != request.episode.resolvedSeriesId) {
      return;
    }
    _next = StreamEpisodeProbeInput(
      rules: [rule],
      work: next.work,
      episode: next.episode,
      manualRuleId: request.manualRuleId,
      manualRoadIndex: request.manualRoadIndex,
      manualRoadName: request.manualRoadName,
      httpClient: request.httpClient,
      transport: request.transport,
      resolveProxyForTesting: request.resolveProxyForTesting,
      addressPolicy: request.addressPolicy,
      clock: request.clock,
      httpRequestTimeout: request.httpRequestTimeout ?? const Duration(seconds: 4),
    );
  }

  Future<void> prefetch() async {
    final request = _next;
    if (_started || _disabled || request == null) return;
    _started = true;
    final token = _flight = StreamRequestCancellation();
    final timeout = Timer(const Duration(seconds: 8), token.cancel);
    StreamProbeSource? source;
    try {
      final state = StreamEpisodeProbe(request, null);
      final b = source = StreamProbeSource(request, request.rules.single);
      final match = (await state.runProbe(b, token)).match;
      if (match == null || token.isCancelled || _disabled) return;
      final result = await state.resolvePage(b, match, match.chapterSelection, token, silent: true);
      if (token.isCancelled || _disabled || !result.ok || result.lease?.isValid != true) return;
      _ready = PreparedStreamEpisode(match, result);
      _expiry = Timer(const Duration(seconds: 30), () {
        _ready = null;
      });
    } catch (_) {
      // Speculative errors must never affect foreground feedback or health.
    } finally {
      timeout.cancel();
      source?.session.closeOwnedOnce();
      if (_flight == token) _flight = null;
    }
  }

  PreparedStreamEpisode? take(StreamEpisodeProbeInput request) {
    final prepared = _ready;
    final next = _next;
    cancel();
    if (_disabled ||
        prepared == null ||
        next == null ||
        !prepared.lease.isValid ||
        next.episode != request.episode ||
        request.manualWorkItem != null ||
        request.manualWorkKeyword != null ||
        request.manualWorkIndex != null ||
        request.manualRuleId != next.manualRuleId ||
        request.manualRoadIndex != next.manualRoadIndex ||
        request.manualRoadName != next.manualRoadName ||
        !_sameQuery(request.work, next.work) ||
        !request.rules.contains(prepared.match.rule)) {
      return null;
    }
    return prepared;
  }

  bool _sameQuery(StreamEpisodeQuery a, StreamEpisodeQuery b) =>
      a.seasonNumber == b.seasonNumber &&
      a.episodeNumber == b.episodeNumber &&
      a.seasonEpisodeNumber == b.seasonEpisodeNumber &&
      a.kind == b.kind &&
      a.year == b.year &&
      a.episodeTitle == b.episodeTitle &&
      a.segmentPart == b.segmentPart &&
      a.segmentNumber == b.segmentNumber &&
      listEquals(a.aliases, b.aliases) &&
      listEquals(a.episodeTitleAliases, b.episodeTitleAliases);
}

final class PreparedStreamEpisode {
  const PreparedStreamEpisode(this.match, this.result);
  final StreamEpisodeProbeMatch match;
  final StreamRuleResolutionResult result;
  StreamRuleMediaLease get lease => result.lease!;
}

/// Shared static pipeline. Foreground calls can additionally supply a sniffer.
final class StreamEpisodeProbe {
  StreamEpisodeProbe(this.request, this.sniffer);
  final StreamEpisodeProbeInput request;
  final StreamWebViewSniffer? sniffer;

  Future<StreamRuleResolutionResult> resolvePage(
    StreamProbeSource b,
    StreamEpisodeProbeMatch match,
    StreamRuleChapterSelection selection,
    StreamRequestCancellation cancellation, {
    bool force = false,
    bool silent = false,
  }) async {
    final rule = match.rule;
    final timeout = request.httpRequestTimeout ?? request.budgetConfig.resolveTimeout;
    const fast = Duration(milliseconds: 2500);
    Future<StreamRuleResolutionResult> run(StreamWebViewSniffer? web, bool sniff) =>
        StreamRuleResolver(
          adapter: const StreamRuleAdapter(preferDirectMedia: true),
          transport: b.session._client,
          approvedHosts: b.approvedHosts,
          requestTimeout: rule.requiresWebview && timeout > fast ? fast : timeout,
          clock: request.clock,
          webViewSniffer: web,
          webViewTimeout: request.webViewTimeout,
          onWebViewChallengeRequired: silent ? null : request.onWebViewChallengeRequired,
        ).resolve(
          rule: rule,
          keyword: match.keyword,
          workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => match.workIndex),
          chapterSelection: selection,
          cancellation: cancellation,
          forceWebViewSniff: sniff,
          preloadedWorkItem: match.selectedItem,
          preloadedChapterRoads: match.chapterRoads,
        );
    // With a sniffer installed the existing resolver bypasses HTTP for
    // WebView-only rules. Give the static path one bounded chance first.
    if (silent) return run(null, false);
    if (!force && rule.requiresWebview && sniffer != null) {
      final staticResult = await run(null, false);
      if (staticResult.ok || cancellation.isCancelled) return staticResult;
    }
    return run(sniffer, force || rule.requiresWebview);
  }

  Future<StreamEpisodeProbeOutcome> runProbe(StreamProbeSource binding, StreamRequestCancellation cancellation) async {
    final rule = binding.rule;
    if (!rule.compatible ||
        (!rule.playReady && !rule.requiresWebview) ||
        !rule.stages.containsKey(StreamRuleStageKind.search) ||
        !rule.stages.containsKey(StreamRuleStageKind.chapter) ||
        binding.approvedHosts.isEmpty) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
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
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
    }
    final adapter = const StreamRuleAdapter();
    final timeout = request.httpRequestTimeout ?? request.budgetConfig.queryTimeout;
    var webViewCapturesUsed = 0;
    StreamOpenBusinessFailure? searchFailure;
    _SelectedWorkMatch? workMatch;
    var preloadedHit = false;
    final preloadedWork = hasLockedWork ? request.manualWorkItem : null;
    if (hasLockedWork && preloadedWork != null && (((preloadedWork.source ?? '').trim().isNotEmpty) || preloadedWork.url != null)) {
      preloadedHit = true;
      workMatch = _SelectedWorkMatch(
        keyword: lockedKeyword,
        index: lockedWorkIndex,
        item: preloadedWork,
        confirmedSeasonNumber: _confirmedLockedWorkSeason(preloadedWork, request.work),
      );
    }

    for (final alias in workMatch != null ? const <String>[] : aliases) {
      if (cancellation.isCancelled) {
        return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
      }
      final StreamRuleTransportRequest searchRequest;
      try {
        searchRequest = adapter.buildSearchRequest(rule, keyword: alias);
      } on StreamRuleFormatException {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
      } catch (_) {
        return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
      }
      final searchStage = await _fetchForProbeStage(
        binding,
        searchRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.search]?.responseFormat ?? StreamRuleResponseFormat.xpath,
        allowWebViewCapture: webViewCapturesUsed < 1,
      );
      if (searchStage.usedWebView) webViewCapturesUsed++;
      final searchOutcome = searchStage.result;
      if (!searchOutcome.ok || searchOutcome.response == null) {
        return StreamEpisodeProbeOutcome.failure(_probeFetchFailure(searchOutcome.status));
      }
      final searchResponse = searchOutcome.response!;
      if (searchResponse.statusCode < 200 || searchResponse.statusCode >= 300) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.unavailable));
      }
      var items = <StreamRuleSearchItem>[];
      try {
        items = adapter.parseSearchResponse(rule, searchResponse);
      } on StreamRuleFormatException catch (error) {
        return StreamEpisodeProbeOutcome.failure(
          error.code == 'challenge_detected'
              ? StreamProbeResult.business(StreamOpenBusinessFailure.unavailable)
              : const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
        );
      } catch (_) {
        return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
      }
      if (items.isEmpty && rule.requiresWebview && !searchStage.usedWebView && webViewCapturesUsed < 1) {
        webViewCapturesUsed++;
        final captured = await _captureForProbeStage(
          binding,
          searchRequest,
          cancellation,
          timeout,
          rule.stages[StreamRuleStageKind.search]?.responseFormat ?? StreamRuleResponseFormat.xpath,
        );
        final capturedResponse = captured.response;
        if (captured.ok && capturedResponse != null && capturedResponse.statusCode >= 200 && capturedResponse.statusCode < 300) {
          try {
            final reparsed = adapter.parseSearchResponse(rule, capturedResponse);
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
            confirmedSeasonNumber: _confirmedLockedWorkSeason(lockedItem, request.work),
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
            StreamSearchCandidate(title: item.name, alternateTitles: _alternateTitles(item), year: _candidateYear(item)),
        ],
      );
      final index = matchResult.uniqueAllowedIndex;
      if (matchResult.tier == StreamMatchTier.exactAllowed && index != null) {
        workMatch = _SelectedWorkMatch(
          keyword: alias,
          index: index,
          item: items[index],
          confirmedSeasonNumber: _confirmedSearchSeason(matchResult.matches[index], request.work),
        );
        break;
      }
      final failure = _classifySearchFailure(matchResult);
      if (searchFailure == null ||
          (searchFailure == StreamOpenBusinessFailure.wrongWork && failure != StreamOpenBusinessFailure.wrongWork)) {
        searchFailure = failure;
      }
    }
    if (workMatch == null) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(searchFailure ?? StreamOpenBusinessFailure.wrongWork));
    }

    final selected = workMatch.item;
    final chapterWatch = binding.chapter..start();
    final StreamRuleTransportRequest chapterRequest;
    try {
      chapterRequest = adapter.buildChapterRequest(rule, source: selected.source, detailUrl: selected.url, keyword: workMatch.keyword);
    } on StreamRuleFormatException {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.rejected));
    } catch (_) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
    }
    final chapterStage = await _fetchForProbeStage(
      binding,
      chapterRequest,
      cancellation,
      timeout,
      rule.stages[StreamRuleStageKind.chapter]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      allowWebViewCapture: true,
    );
    final chapterOutcome = chapterStage.result;
    if (!chapterOutcome.ok || chapterOutcome.response == null) {
      return StreamEpisodeProbeOutcome.failure(_probeFetchFailure(chapterOutcome.status));
    }
    final chapterResponse = chapterOutcome.response!;
    if (chapterResponse.statusCode < 200 || chapterResponse.statusCode >= 300) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.unavailable));
    }
    var roads = <StreamRuleChapterRoad>[];
    try {
      roads = adapter.parseChapterRoadsResponse(rule, chapterResponse);
    } on StreamRuleFormatException catch (error) {
      return StreamEpisodeProbeOutcome.failure(
        error.code == 'challenge_detected'
            ? StreamProbeResult.business(StreamOpenBusinessFailure.unavailable)
            : const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport),
      );
    } catch (_) {
      return StreamEpisodeProbeOutcome.failure(const StreamProbeResult.shard(StreamOpenShardFailure.probeTransport));
    }
    if (roads.isEmpty && rule.requiresWebview && !chapterStage.usedWebView) {
      final captured = await _captureForProbeStage(
        binding,
        chapterRequest,
        cancellation,
        timeout,
        rule.stages[StreamRuleStageKind.chapter]?.responseFormat ?? StreamRuleResponseFormat.xpath,
      );
      final capturedResponse = captured.response;
      if (captured.ok && capturedResponse != null && capturedResponse.statusCode >= 200 && capturedResponse.statusCode < 300) {
        try {
          final reparsed = adapter.parseChapterRoadsResponse(rule, capturedResponse);
          if (reparsed.isNotEmpty) roads = reparsed;
        } catch (_) {}
      }
    }
    chapterWatch.stop();
    final chapterMs = chapterWatch.elapsedMilliseconds;
    if (roads.isEmpty) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode));
    }
    final chapterRoads = <StreamChapterRoad>[
      for (var i = 0; i < roads.length; i++)
        StreamChapterRoad(
          roadIndex: i,
          roadNumber: roads[i].number,
          roadName: roads[i].name,
          chapterNames: <String>[for (final episode in roads[i].episodes) episode.name],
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
          qualifying.add((roadIndex: result.roadIndex, episodeIndex: episodeIndex));
        }
      }
    }
    ({int roadIndex, int episodeIndex})? selectedChapter;
    final manualIndex = request.manualRoadIndex;
    final manualName = request.manualRoadName?.trim();
    if (manualIndex != null) {
      final index = qualifying.indexWhere((entry) => entry.roadIndex == manualIndex);
      if (index < 0) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
      }
      selectedChapter = qualifying[index];
    } else if (manualName != null && manualName.isNotEmpty) {
      final wanted = manualName.toLowerCase();
      final names = <int>[];
      for (var i = 0; i < roads.length; i++) {
        if (roads[i].name.trim().toLowerCase() == wanted) names.add(i);
      }
      if (names.length != 1) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(StreamOpenBusinessFailure.wrongEpisode));
      }
      final index = qualifying.indexWhere((entry) => entry.roadIndex == names.single);
      if (index < 0) {
        return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
      }
      selectedChapter = qualifying[index];
    } else if (qualifying.isNotEmpty) {
      selectedChapter = qualifying.first;
    }
    if (selectedChapter == null) {
      return StreamEpisodeProbeOutcome.failure(StreamProbeResult.business(_classifyChapterFailure(roadMatches)));
    }
    final isManualRoad = manualIndex != null || (manualName != null && manualName.isNotEmpty);
    final fallbackChapterSelections = isManualRoad
        ? const <StreamRuleChapterSelection>[]
        : qualifying
              .skip(1)
              .take(2)
              .map((entry) => StreamRuleChapterSelection(roadIndex: entry.roadIndex, episodeIndex: entry.episodeIndex))
              .toList(growable: false);
    final selectedRoad = roads[selectedChapter.roadIndex];
    final selectedEpisode = selectedRoad.episodes[selectedChapter.episodeIndex];
    final sourceRef = _buildSourceRef(
      rule: rule,
      selected: selected,
      road: selectedRoad,
      roadIndex: selectedChapter.roadIndex,
      chapter: selectedEpisode,
      chapterIndex: selectedChapter.episodeIndex,
    );
    return StreamEpisodeProbeOutcome.matched(
      StreamEpisodeProbeMatch(
        rule: rule,
        keyword: workMatch.keyword,
        workIndex: workMatch.index,
        selectedItem: selected,
        chapterRoads: List<StreamRuleChapterRoad>.unmodifiable(roads),
        chapterSelection: StreamRuleChapterSelection(roadIndex: selectedChapter.roadIndex, episodeIndex: selectedChapter.episodeIndex),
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
    final seed = <String>['v1', rule.document.id, workIdentity, sourceItemId, roadIdentity, chapterIdentity].join('\u0000');
    return SourceItemRef(
      endpointId: 'stream-rule:${rule.document.id}',
      providerItemId: 'stream:${streamIdentityDigest(seed)}',
      kind: MediaSourceKind.communityExtension,
      locator: null,
      seriesCanonicalId: request.episode.resolvedSeriesId,
      episodeKey: request.episode.episodeKey,
    );
  }

  Future<StreamRuleHttpResult> _fetchForProbe(
    StreamProbeSource binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
  ) {
    final blocked = binding.session._client.validateOutbound(request);
    if (blocked != null) {
      return Future<StreamRuleHttpResult>.value(StreamRuleHttpResult.failure(blocked));
    }
    if (cancellation.isCancelled) {
      return Future<StreamRuleHttpResult>.value(const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    final local = StreamRequestCancellation();
    unawaited(cancellation.whenCancelled.then((_) => local.cancel()));
    final completer = Completer<StreamRuleHttpResult>();
    final timer = Timer(timeout, () {
      if (completer.isCompleted) return;
      local.cancel();
      completer.complete(const StreamRuleHttpResult.failure(StreamFetchStatus.timeout));
    });
    unawaited(
      cancellation.whenCancelled.then((_) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
      }),
    );
    Future<StreamRuleHttpResult>.sync(() => binding.session._client.send(request, cancellation: local)).then(
      (result) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(result);
      },
      onError: (Object error, StackTrace stackTrace) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError));
      },
    );
    return completer.future;
  }

  Future<_ProbeStageFetchResult> _fetchForProbeStage(
    StreamProbeSource binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat, {
    required bool allowWebViewCapture,
  }) async {
    final initial = await _fetchForProbe(binding, request, cancellation, timeout);
    final canUseWebView = binding.rule.requiresWebview || sniffer != null;
    if (!canUseWebView || !allowWebViewCapture || !_probeBlocked(initial, request)) {
      return _ProbeStageFetchResult(initial);
    }
    final captured = await _captureForProbeStage(binding, request, cancellation, timeout, responseFormat);
    return _ProbeStageFetchResult(captured, usedWebView: true);
  }

  Future<StreamRuleHttpResult> _captureForProbeStage(
    StreamProbeSource binding,
    StreamRuleTransportRequest request,
    StreamRequestCancellation cancellation,
    Duration timeout,
    StreamRuleResponseFormat responseFormat,
  ) async {
    if (sniffer == null || cancellation.isCancelled) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError);
    }
    final capture = await captureStreamRulePage(
      sniffer: sniffer,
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
    if (status == StreamRuleResolutionStatus.challengeDetected || status == StreamRuleResolutionStatus.siteBlocked) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.httpError);
    }
    return const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError);
  }

  bool _probeBlocked(StreamRuleHttpResult result, StreamRuleTransportRequest request) {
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
}

base class StreamProbeSource {
  StreamProbeSource(StreamEpisodeProbeInput request, this.rule) {
    final transport =
        request.transport ??
        StreamTransport(
          allowedHosts: approvedHosts,
          addressPolicy: request.addressPolicy,
          resolveProxyForTesting: request.resolveProxyForTesting,
        );
    final client = request.httpClient ?? StreamTransportRuleHttpClient(transport);
    session = StreamRuleHttpSession._(
      approvedHosts: approvedHosts,
      transport: transport,
      ownsTransport: request.transport == null,
      client: _RuleScopedHttpClient(client, approvedHosts, rule.stages[StreamRuleStageKind.play]),
    );
  }
  final CompiledStreamRule rule;
  late final Set<String> approvedHosts = _ruleApprovedHosts(rule);
  late final StreamRuleHttpSession session;
  final chapter = Stopwatch();
}

final class StreamRuleHttpSession {
  StreamRuleHttpSession._({required this.approvedHosts, required this._client, required this.transport, required this.ownsTransport});

  final Set<String> approvedHosts;
  final _RuleScopedHttpClient _client;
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
  _RuleScopedHttpClient(this._inner, this._approvedHosts, this.play);
  final CompiledStreamRuleStage? play;

  final StreamRuleHttpClient _inner;
  final Set<String> _approvedHosts;
  final Map<String, StreamRuleHttpResult> _cache = <String, StreamRuleHttpResult>{};

  StreamFetchStatus? validateOutbound(StreamRuleTransportRequest request) {
    if (request.method != 'GET' && request.method != 'POST') {
      return StreamFetchStatus.invalidRequest;
    }
    final uri = request.uri;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return StreamFetchStatus.schemeNotAllowed;
    }
    if (uri.hasFragment || uri.userInfo.isNotEmpty || !StreamRuleUrlGuard.isSafeUri(uri)) {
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
  Future<StreamRuleHttpResult> send(StreamRuleTransportRequest request, {required StreamRequestCancellation cancellation}) {
    if (cancellation.isCancelled) {
      return Future<StreamRuleHttpResult>.value(const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled));
    }
    final invalid = validateOutbound(request);
    if (invalid != null) {
      return Future<StreamRuleHttpResult>.value(StreamRuleHttpResult.failure(invalid));
    }
    final cacheable = request.stage == StreamRuleStageKind.search || request.stage == StreamRuleStageKind.chapter;
    final key = cacheable ? _requestKey(request) : null;
    if (key != null) {
      final cached = _cache[key];
      if (cached != null) {
        return Future<StreamRuleHttpResult>.value(cached);
      }
    }
    return Future<StreamRuleHttpResult>.sync(() => _inner.send(request, cancellation: cancellation)).then((result) {
      final checked = _checkFinalAuthority(request, result);
      // Non-declarative resolver pages bypass parsePlayResponse. Feed the
      // same validated candidate through its HTML5 media and lease checks.
      final response = checked.response;
      if (request.stage == StreamRuleStageKind.play &&
          response != null &&
          play?.listPlan == null &&
          (play?.fieldPlans.isEmpty ?? true) &&
          !streamRuleLooksLikeChallenge(response.headers, response.bodyText)) {
        final direct = const StreamRuleAdapter().directMediaUri(response, baseUri: request.uri);
        if (direct != null) {
          final url = const HtmlEscape(HtmlEscapeMode.attribute).convert(direct.toString());
          return StreamRuleHttpResult.success(
            StreamRuleTransportResponse(
              statusCode: response.statusCode,
              bodyText: '<video src="$url"></video>',
              headers: response.headers,
              finalUri: response.finalUri,
            ),
          );
        }
      }
      if (key != null && checked.ok) _cache[key] = checked;
      return checked;
    }, onError: (Object error, StackTrace stackTrace) => const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError));
  }

  StreamRuleHttpResult _checkFinalAuthority(StreamRuleTransportRequest request, StreamRuleHttpResult result) {
    if (!result.ok || result.response == null) return result;
    final response = result.response!;
    final finalUri = response.finalUri ?? request.uri;
    final finalScheme = finalUri.scheme.toLowerCase();
    if ((finalScheme != 'http' && finalScheme != 'https') || finalUri.userInfo.isNotEmpty || finalUri.hasFragment) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.blockedRedirect);
    }
    final host = finalUri.host.toLowerCase();
    if (host.endsWith('.') || !_approvedHosts.contains(host)) {
      return const StreamRuleHttpResult.failure(StreamFetchStatus.blockedRedirect);
    }
    return result;
  }

  static String _requestKey(StreamRuleTransportRequest request) {
    final headers = request.headers.entries.map((entry) => '${entry.key.toLowerCase()}:${entry.value}').toList(growable: false)..sort();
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

final class StreamEpisodeProbeMatch {
  const StreamEpisodeProbeMatch({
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
  const _SelectedWorkMatch({required this.keyword, required this.index, required this.item, required this.confirmedSeasonNumber});

  final String keyword;
  final int index;
  final StreamRuleSearchItem item;
  final int? confirmedSeasonNumber;
}

final class StreamEpisodeProbeOutcome {
  const StreamEpisodeProbeOutcome._(this.probe, this.match);

  const StreamEpisodeProbeOutcome.failure(StreamProbeResult result) : this._(result, null);
  const StreamEpisodeProbeOutcome.matched(StreamEpisodeProbeMatch match) : this._(const StreamProbeResult.matched(), match);

  final StreamProbeResult probe;
  final StreamEpisodeProbeMatch? match;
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
  final match = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)').firstMatch(trimmed);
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
  return <String>[name.isNotEmpty ? name : 'road:$roadIndex', '${road.number}'].join('|');
}

String _stableChapterIdentity(StreamRuleChapter chapter, int chapterIndex) {
  final id = (chapter.id ?? '').trim();
  final name = chapter.name.trim();
  final path = _stablePathFromRaw(chapter.rawUrl);
  final resolvedPath = _stablePath(chapter.url);
  final parts = <String>[if (id.isNotEmpty) id, if (name.isNotEmpty) name, if (path.isNotEmpty) path else resolvedPath];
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

String streamIdentityDigest(String value) => sha256.convert(utf8.encode(value)).toString().substring(0, 24);

List<String> _alternateTitles(StreamRuleSearchItem item) {
  final titles = <String>[];
  for (final key in const <String>['aliases', 'alternateTitles', 'alternativeTitles', 'otherNames']) {
    final raw = item.extra[key];
    if (raw == null) continue;
    for (final part in raw.split(RegExp(r'[|;,，；]'))) {
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) titles.add(trimmed);
    }
  }
  return titles;
}

int? _candidateYear(StreamRuleSearchItem item) => int.tryParse(item.extra['year']?.trim() ?? '');

int? _confirmedSearchSeason(StreamSearchMatch match, StreamEpisodeQuery work) {
  final expectedSeason = work.seasonNumber ?? 1;
  final parsed = match.parsedSeasonNumber;
  if (parsed != null) return parsed == expectedSeason ? parsed : null;
  return expectedSeason == 1 ? 1 : null;
}

int? _confirmedLockedWorkSeason(StreamRuleSearchItem item, StreamEpisodeQuery work) {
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

StreamOpenBusinessFailure _classifySearchFailure(StreamSearchMatchResult result) {
  if (result.matches.any(
    (match) =>
        match.reason == StreamMatchReason.seasonMismatch ||
        match.reason == StreamMatchReason.seasonUnconfirmed ||
        match.reason == StreamMatchReason.seasonConflict,
  )) {
    return StreamOpenBusinessFailure.wrongSeason;
  }
  if (result.matches.any((match) => match.reason == StreamMatchReason.queryInvalid)) {
    return StreamOpenBusinessFailure.rejected;
  }
  return StreamOpenBusinessFailure.wrongWork;
}

StreamOpenBusinessFailure _classifyChapterFailure(List<StreamRoadMatchResult> roads) {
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
