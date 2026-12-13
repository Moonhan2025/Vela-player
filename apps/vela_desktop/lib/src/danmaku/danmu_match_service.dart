import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_service.dart';
import 'danmu_search_terms.dart';

class DanmuMatchService {
  DanmuMatchService(this._servers, this._transport, this._policy, this._search);

  final List<DanmuServer> _servers;
  final DanmuApiTransport _transport;
  final DanmuRequestPolicy _policy;
  final DanmuSearchService _search;

  /// Resolves the best (richest) comment pool for [fileName] across
  /// all configured servers.
  /// [deadlineOverride] lets a caller that already owns a larger budget (for
  /// example the C2 auto-load coordinator's remaining 5.5 s) shrink or extend
  /// this flow so the two budgets never stack.
  Future<DanmuMatchFetchResult?> matchAndFetch({
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
    List<String> extraTitles = const <String>[],
    Duration? deadlineOverride,
  }) async {
    if (_servers.isEmpty) return null;
    final generation = _policy.generation;

    // One wall-clock budget covers search, hash fallback and the comment fetch
    // so a wedged proxy can never stack the old 15 s + 10 s + 20 s worst case.
    final effectiveDeadline = deadlineOverride ?? _policy.matchDeadline;
    final effectiveDiscoveryDeadline =
        DanmuRequestPolicy.discoveryDeadline(effectiveDeadline);
    final startedAt = _policy.clock();
    final title = (fallbackTitle ?? '').trim();
    final plan = DanmuSearchTerms.buildSearchPlan(title, fileName, extraTitles);
    final seenEpisodeKeys = <String>{};
    final scoredPool = <({
      DanmuEpisodeCandidate candidate,
      List<DanmakuComment> comments,
      DanmakuMatchScore score,
    })>[];
    var discoveredAnyCandidate = false;

    Future<void> evaluateBatch(List<DanmuEpisodeCandidate> batch) async {
      if (batch.isEmpty || !_policy.isCurrent(generation)) return;
      discoveredAnyCandidate = true;
      final uniqueBatch = <DanmuEpisodeCandidate>[];
      for (final candidate in batch) {
        final key = '${candidate.server.url}|${candidate.episodeId}';
        if (seenEpisodeKeys.add(key)) {
          uniqueBatch.add(candidate);
        }
      }
      if (uniqueBatch.isEmpty) return;

      final scores = <DanmuEpisodeCandidate, DanmakuMatchScore>{
        for (final candidate in uniqueBatch)
          candidate: _scoreCandidate(
            candidate,
            queryTitle: plan.scoringQueryTitle,
            queryAliases: plan.queryAliases,
            episodeNumber: fallbackEpisodeNumber,
            durationSeconds: videoDurationSeconds,
          ),
      };
      final ranked = uniqueBatch.indexed.toList()
        ..sort((a, b) {
          final scoreOrder =
              scores[b.$2]!.totalScore.compareTo(scores[a.$2]!.totalScore);
          return scoreOrder == 0 ? a.$1.compareTo(b.$1) : scoreOrder;
        });
      final fetched = await Future.wait(
        ranked.take(6).map((entry) async {
          final candidate = entry.$2;
          final budget = _policy.remainingBudget(
            startedAt,
            effectiveDeadline,
            _policy.commentRequestTimeout,
          );
          final outcome = await _policy.guarded(
            generation,
            candidate.server,
            budget,
            (timeout) => _transport.fetchCommentsOn(
              candidate.server,
              candidate.episodeId,
              sourceId: sourceId,
              timeout: timeout,
            ),
          );
          return (
            candidate: candidate,
            comments: outcome.value ?? const <DanmakuComment>[],
            score: scores[candidate]!,
          );
        }),
      );
      if (!_policy.isCurrent(generation)) return;
      scoredPool.addAll(fetched);
    }

    ({
      DanmuEpisodeCandidate candidate,
      List<DanmakuComment> comments,
      DanmakuMatchScore score,
    })? bestFromPool() {
      ({
        DanmuEpisodeCandidate candidate,
        List<DanmakuComment> comments,
        DanmakuMatchScore score,
      })? best;
      for (final entry in scoredPool) {
        if (entry.comments.isEmpty) continue;
        if (best == null) {
          best = entry;
          continue;
        }
        final cmp = entry.score.totalScore.compareTo(best.score.totalScore);
        if (cmp > 0 ||
            (cmp == 0 && entry.comments.length > best.comments.length)) {
          best = entry;
        }
      }
      return best;
    }

    if (fallbackEpisodeNumber != null) {
      // Episode-number-verified candidates (absolute or season-mapped) are the
      // only trustworthy pool for TV episodes: server-side hash/filename
      // "matches" can point at a neighbouring episode (e.g. dandanplay episode
      // 4 vs the correct season-2 episode 6 for absolute 20).
      if (plan.tier1.isNotEmpty) {
        final tier1Candidates = await _search.resolveViaSearch(
          generation: generation,
          titles: plan.tier1,
          matchTitles: plan.matchTitles,
          episodeNumber: fallbackEpisodeNumber,
          startedAt: startedAt,
          deadline: effectiveDiscoveryDeadline,
          episodeDeadline: effectiveDeadline,
        );
        await evaluateBatch(tier1Candidates);
      }

      var currentBest = bestFromPool();
      if ((currentBest == null || !currentBest.score.isHighConfidence) &&
          _policy.isCurrent(generation)) {
        for (final fallbackKeyword in plan.tier2) {
          if (!_policy.isCurrent(generation)) break;
          final budget = _policy.remainingBudget(
            startedAt,
            effectiveDiscoveryDeadline,
            _policy.searchRequestTimeout,
          );
          if (budget <= Duration.zero) break;
          final tier2Candidates = await _search.resolveViaSearch(
            generation: generation,
            titles: <String>[fallbackKeyword],
            matchTitles: plan.matchTitles,
            episodeNumber: fallbackEpisodeNumber,
            startedAt: startedAt,
            deadline: effectiveDiscoveryDeadline,
            episodeDeadline: effectiveDeadline,
          );
          await evaluateBatch(tier2Candidates);
          currentBest = bestFromPool();
          if (currentBest != null && currentBest.score.isHighConfidence) {
            break;
          }
        }
      }
    }

    if (!discoveredAnyCandidate && _policy.isCurrent(generation)) {
      final hashCandidates = await _matchAcrossServers(
        generation: generation,
        fileName: fileName,
        fileHash16Mb: fileHash16Mb,
        fileSizeBytes: fileSizeBytes,
        videoDurationSeconds: videoDurationSeconds,
        startedAt: startedAt,
        deadline: effectiveDiscoveryDeadline,
      );
      await evaluateBatch(hashCandidates);
    }

    if (!_policy.isCurrent(generation)) return null;
    final best = bestFromPool();
    if (best == null || best.comments.isEmpty) {
      return null;
    }
    return DanmuMatchFetchResult(
      label: best.candidate.label,
      episodeId: best.candidate.episodeId,
      comments: best.comments,
      serverUrl: best.candidate.server.url,
      serverLabel: best.candidate.server.label,
      bangumiId: best.candidate.bangumiId,
      bangumiTitle: best.candidate.bangumiTitle,
    );
  }

  static DanmakuMatchScore _scoreCandidate(
    DanmuEpisodeCandidate candidate, {
    required String queryTitle,
    required List<String> queryAliases,
    required int? episodeNumber,
    required int durationSeconds,
  }) {
    DanmakuMatchScore? best;
    for (final title in <String>[candidate.bangumiTitle ?? '', ...candidate.aliases]) {
      final cleaned = DanmuSearchTerms.cleanProviderTitle(title);
      if (cleaned.isEmpty && (candidate.bangumiTitle ?? '').isNotEmpty) {
        continue;
      }
      final score = DanmakuMatchScorer.score(
        DanmakuMatchScoreInput(
          queryTitle: queryTitle,
          candidateTitle: cleaned,
          queryAliases: queryAliases,
          queryEpisode: episodeNumber,
          candidateEpisode: candidate.episodeNumber,
          mediaDurationMs: durationSeconds * 1000,
          candidateDurationMs: candidate.durationMs,
          hasHashMatch: candidate.hasHashMatch,
        ),
      );
      if (best == null || score.totalScore > best.totalScore) {
        best = score;
      }
    }
    return best ??
        DanmakuMatchScorer.score(
          DanmakuMatchScoreInput(
            queryTitle: queryTitle,
            candidateTitle: '',
            queryAliases: queryAliases,
            queryEpisode: episodeNumber,
            candidateEpisode: candidate.episodeNumber,
            mediaDurationMs: durationSeconds * 1000,
            candidateDurationMs: candidate.durationMs,
            hasHashMatch: candidate.hasHashMatch,
          ),
        );
  }

  /// Fetches danmaku directly for a known `(serverUrl, bangumiId, episodeNumber)`
  /// without running anime search.
  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    required String sourceId,
    required int bangumiId,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    if (_servers.isEmpty || bangumiId <= 0 || episodeNumber <= 0) return null;
    final generation = _policy.generation;
    final target = _resolveTargetServer(serverUrl, fallbackLabel: serverLabel);
    final effectiveDeadline = deadlineOverride ?? _policy.matchDeadline;
    final startedAt = _policy.clock();

    final episodesBudget = _policy.remainingBudget(
      startedAt,
      effectiveDeadline,
      _policy.episodeRequestTimeout,
    );
    final episodesOutcome = await _policy.guarded(
      generation,
      target,
      episodesBudget,
      (timeout) => _transport.fetchEpisodesOn(target, '$bangumiId', timeout: timeout),
    );
    final episodes = episodesOutcome.value ?? const <DanmuEpisodeInfo>[];
    if (episodes.isEmpty) return null;

    DanmuEpisodeInfo? matchedEpisode;
    for (final ep in episodes) {
      if (ep.parsedEpisodeNumber == episodeNumber) {
        matchedEpisode = ep;
        break;
      }
    }
    if (matchedEpisode == null) return null;

    final commentsBudget = _policy.remainingBudget(
      startedAt,
      effectiveDeadline,
      _policy.commentRequestTimeout,
    );
    final commentsOutcome = await _policy.guarded(
      generation,
      target,
      commentsBudget,
      (timeout) => _transport.fetchCommentsOn(
        target,
        matchedEpisode!.episodeId,
        sourceId: sourceId,
        timeout: timeout,
      ),
    );
    final comments = commentsOutcome.value ?? const <DanmakuComment>[];
    if (comments.isEmpty || !_policy.isCurrent(generation)) return null;

    final title = (bangumiTitle ?? '').trim();
    final label = title.isEmpty
        ? matchedEpisode.episodeTitle
        : '$title · ${matchedEpisode.episodeTitle}';
    return DanmuMatchFetchResult(
      label: label,
      episodeId: matchedEpisode.episodeId,
      comments: comments,
      serverUrl: target.url,
      serverLabel: target.label,
      bangumiId: bangumiId,
      bangumiTitle: title.isEmpty ? null : title,
    );
  }

  DanmuServer _resolveTargetServer(String? serverUrl, {String? fallbackLabel}) {
    final normalized = serverUrl != null ? DanmuRequestPolicy.normalizeUrl(serverUrl) : '';
    if (normalized.isEmpty) return _servers.first;
    for (final server in _servers) {
      if (server.url.toLowerCase() == normalized.toLowerCase()) {
        return server;
      }
    }
    final label = (fallbackLabel ?? '').trim();
    return (
      url: normalized,
      label: label.isEmpty ? normalized : label,
    );
  }

  Future<List<DanmuEpisodeCandidate>> _matchAcrossServers({
    required int generation,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    required DateTime startedAt,
    required Duration deadline,
  }) async {
    final body = <String, Object?>{
      'fileName': fileName,
      'fileHash': fileHash16Mb ?? '00000000000000000000000000000000',
      'fileSize': fileSizeBytes,
      'videoDuration': videoDurationSeconds,
      'matchMode': fileHash16Mb != null ? 'hashAndFileName' : 'fileNameOnly',
    };
    final outcomes = await Future.wait(
      _servers.map((server) {
        final budget = _policy.remainingBudget(
          startedAt,
          deadline,
          _policy.matchRequestTimeout,
        );
        return _policy.guarded(
          generation,
          server,
          budget,
          (timeout) => _transport.matchOnServer(server, body, timeout: timeout),
        );
      }),
    );

    final out = <DanmuEpisodeCandidate>[];
    for (var i = 0; i < _servers.length; i++) {
      final server = _servers[i];
      for (final match in outcomes[i].value ?? const <DanmuServerMatch>[]) {
        final label = match.animeTitle.isEmpty
            ? 'danmu_api'
            : (match.episodeTitle.isEmpty
                ? match.animeTitle
                : '${match.animeTitle} · ${match.episodeTitle}');
        out.add(
          DanmuEpisodeCandidate(
            server: server,
            episodeId: match.episodeId,
            label: label,
            bangumiId: match.bangumiId,
            bangumiTitle:
                match.animeTitle.isEmpty ? null : match.animeTitle,
            episodeNumber: MediaTitleSanitizer.parseEpisodeNumberFromLabel(
              '',
              episodeTitle: match.episodeTitle,
            ),
            durationMs: match.durationMs,
            hasHashMatch: match.hasHashMatch,
          ),
        );
      }
    }
    return out;
  }

  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    required String sourceId,
    String? server,
    Duration? timeoutOverride,
  }) async {
    if (_servers.isEmpty) return const <DanmakuComment>[];
    final target = (url: (server != null && server.trim().isNotEmpty)
        ? DanmuRequestPolicy.normalizeUrl(server)
        : _servers.first.url, label: '');
    final budget = _policy.commentBudget(timeoutOverride);
    final outcome = await _policy.guarded(
      _policy.generation,
      target,
      budget,
      (timeout) => _transport.fetchCommentsOn(
        target,
        episodeId,
        sourceId: sourceId,
        timeout: timeout,
      ),
    );
    return outcome.value ?? const <DanmakuComment>[];
  }
}
