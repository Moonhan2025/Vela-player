import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:vela_core/vela_core.dart';

import '../media/remote/auth/stream_transport.dart';
import '../media/stream_episode_match.dart';
import '../media/stream_rule_adapter.dart';
import '../media/stream_rule_resolution.dart';
import '../media/webview_media_sniffer.dart';
import 'stream_directory_discovery.dart';

export 'stream_directory_discovery.dart';

/// Playback, diagnostics and prefetch all enter the resolver here. Directory
/// selection is already complete, so never repeat a search or synthesize HTML.
Future<StreamRuleResolutionResult> resolveStreamSelection(
  StreamEpisodeProbe probe,
  StreamProbeSource source,
  StreamEpisodeProbeMatch match,
  StreamRuleChapterSelection selection,
  StreamRequestCancellation cancellation, {
  required StreamResolutionMode mode,
  Set<String> excluded = const {},
  StreamResolutionTrace? onPhase,
}) {
  final request = probe.request;
  final StreamWebViewSniffer? browser = probe.sniffer;
  return StreamRuleResolver(
    adapter: const StreamRuleAdapter(preferDirectMedia: true),
    transport: request.httpClient ?? StreamTransportRuleHttpClient(source.session.transport),
    approvedHosts: source.approvedHosts,
    requestTimeout: request.budgetConfig.staticPageBudget(
      request.httpRequestTimeout, browser != null && match.rule.requiresWebview,
    ),
    clock: request.clock,
    webViewSniffer: browser,
    webViewTimeout: request.webViewTimeout,
    onWebViewChallengeRequired: request.onWebViewChallengeRequired,
  ).resolve(
    rule: match.rule,
    keyword: match.keyword,
    workMatchIndex: StreamRuleCallbackWorkMatchIndex((_) => match.workIndex),
    chapterSelection: selection,
    cancellation: cancellation,
    mode: mode,
    excludedMediaUrls: excluded,
    preloadedWorkItem: match.selectedItem,
    preloadedChapterRoads: match.chapterRoads,
    onPhase: onPhase,
  );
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
  StreamEpisodeProbeMatch? _directory;
  bool _warmed = false;
  bool _refreshRequested = false;
  DateTime? _retryAfter;

  void cancel() {
    _flight?.cancel();
    _flight = null;
    _expiry?.cancel();
    _expiry = null;
    _next = null;
    _warmed = false;
    _directory = null;
    _retryAfter = null;
    _refreshRequested = false;
    _ready = null;
  }

  void dispose() {
    _disposed = true;
    preferences?.removeListener(_checkMemory);
    cancel();
  }

  void arm(StreamEpisodeProbeInput request, CompiledStreamRule rule, {StreamRuleSearchItem? selectedItem}) {
    cancel();
    final next = request.next;
    if (next == null ||
        _disabled ||
        next.episode == request.episode ||
        next.work.seasonNumber != request.work.seasonNumber ||
        next.episode.resolvedSeriesId != request.episode.resolvedSeriesId) {
      return;
    }
    _next = StreamEpisodeProbeInput(
      rules: [rule],
      work: next.work,
      episode: next.episode,
      manualRuleId: request.manualRuleId,
      manualRoadIndex: request.manualRoadIndex,
      manualRoadName: request.manualRoadName,
      confirmedRuleId: request.confirmedRuleId,
      manualWorkItem:
          request.manualWorkIndex != null &&
              next.work.seasonNumber == request.work.seasonNumber &&
              (request.manualRuleId ?? request.confirmedRuleId) == rule.document.id
          ? (selectedItem ?? request.manualWorkItem)
          : null,
      manualWorkIndex: request.manualWorkIndex,
      manualWorkKeyword: request.manualWorkKeyword,
      httpClient: request.httpClient,
      transport: request.transport,
      resolveProxyForTesting: request.resolveProxyForTesting,
      addressPolicy: request.addressPolicy,
      clock: request.clock,
      httpRequestTimeout: request.httpRequestTimeout ?? const Duration(seconds: 4),
    );
  }

  Future<void> prefetch({bool refresh = true}) async {
    final request = _next;
    if (_disabled || request == null || (!refresh && _warmed)) return;
    _refreshRequested |= refresh;
    if (_flight != null) return;
    final now = (request.clock ?? DateTime.now)();
    if (_retryAfter?.isAfter(now) == true) return;
    final ready = _ready;
    if (ready != null && ready.lease.isValid &&
        ready.lease.expiresAt.difference(now) > const Duration(seconds: 6)) {
      return;
    }
    _warmed = true;
    _retryAfter = now.add(const Duration(seconds: 8));
    final token = _flight = StreamRequestCancellation();
    final timeout = Timer(const Duration(seconds: 8), token.cancel);
    StreamProbeSource? source;
    try {
      final state = StreamEpisodeProbe(request, null);
      final b = source = StreamProbeSource(request, request.rules.single);
      final match = _directory ?? (await state.runProbe(b, token)).match;
      if (match == null || token.isCancelled || _disabled) return;
      _directory = match;
      _retryAfter = null;
      if (!_refreshRequested) return;
      _retryAfter = now.add(const Duration(seconds: 12));
      final result = await resolveStreamSelection(
        state, b, match, match.chapterSelection, token,
        mode: StreamResolutionMode.staticOnly,
      );
      if (token.isCancelled || _disabled || !result.ok || result.lease?.isValid != true) return;
      _ready = PreparedStreamEpisode(match, result);
      _expiry?.cancel();
      _expiry = Timer(result.lease!.expiresAt.difference((request.clock ?? DateTime.now)()), () {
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
        request.confirmedRuleId != next.confirmedRuleId ||
        !identical(request.manualWorkItem, next.manualWorkItem) ||
        request.manualWorkKeyword != next.manualWorkKeyword ||
        request.manualWorkIndex != next.manualWorkIndex ||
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
