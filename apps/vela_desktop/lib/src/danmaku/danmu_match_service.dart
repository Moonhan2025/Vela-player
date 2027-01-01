import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_service.dart';
import 'danmu_search_terms.dart';

enum _RunEvidence { confirmed, generic, conflict }

typedef _ScoredPool = ({
  DanmuEpisodeCandidate candidate,
  List<DanmakuComment> comments,
  DanmakuMatchScore score,
  DanmuPoolQuality quality,
});

/// An unambiguous high-confidence main-series search. Direct lookups keep
/// their original mapping and cannot grant new persistence authority.
final class VerifiedSeriesMatch extends DanmuMatchFetchResult {
  VerifiedSeriesMatch._(DanmuMatchFetchResult pool, this.offset)
    : super(
        trusted: true,
        label: pool.label,
        episodeId: pool.episodeId,
        comments: pool.comments,
        serverUrl: pool.serverUrl,
        serverLabel: pool.serverLabel,
        sidecarSessionId: pool.sidecarSessionId,
        catalogId: pool.catalogId,
        providerEpisodeNumber: pool.providerEpisodeNumber,
        bangumiId: pool.bangumiId,
        bangumiTitle: pool.bangumiTitle,
        quality: pool.quality,
        promotion: pool.promotion,
        posterHintUrl: pool.posterHintUrl,
        fetchSupplement: pool.fetchSupplement,
      );
  final int offset;
}

class DanmuMatchService {
  DanmuMatchService(this._servers, this._transport, this._policy, this._search,
      {this.preferDandan, this.managedEndpoint, this.sessionId});

  final String Function()? managedEndpoint;
  final Object Function()? sessionId;

  final Future<bool> Function()? preferDandan;

  final List<DanmuServer> _servers;
  final DanmuApiTransport _transport;
  final DanmuRequestPolicy _policy;
  final DanmuSearchService _search;
  final _supplemented = Expando<bool>();

  // The sidecar and archive pipeline both forward the same execution object
  // for automatic rebinds. Scope evidence to that request, never the client.
  static final _automatic = Expando<({bool? feature, DanmuSearchContext context, int Function()? seconds})>();

  static void guardAutomaticLookup(DanmuMatchRun run, DanmuSearchContext context,
      int? episode, {int Function()? seconds}) {
    _automatic[run] = (feature: context.requiredFeature(episode), context: context, seconds: seconds);
  }

  // Request-local evidence follows the actual result through preload.
  // Never infer duration from an episode ID recycled by another session.
  static final _featureDuration = Expando<int>();
  static int? featureDuration(DanmuMatchFetchResult result) => _featureDuration[result];
  static DanmuMatchFetchResult withFeatureDuration(DanmuMatchFetchResult result, int? ms) {
    if (result.verifiedFeature && ms != null && ms > 0) _featureDuration[result] = ms;
    return result;
  }

  static bool expectsFeature(DanmuMatchRun run) => _automatic[run]?.feature == true;

  // The transport parser already returns chronological comments. Count
  // standard-window duplicates without running the full fuzzy layout pass
  // before the first frame. Do not remove anything from the user's pool.
  static Future<DanmuPoolQuality?> _measure(
    List<DanmakuComment> comments,
    int durationSeconds,
    int latencyMs,
    int priorFailures,
    bool Function() active,
  ) async {
    final window = DanmakuDedupOptions.forStrength(DanmakuDedupStrength.standard)
        .exactWindow.inMilliseconds;
    final duration = durationSeconds * 1000;
    final last = <String, int>{};
    final occupied = <int>{};
    var duplicates = 0;
    var invalid = 0;
    final slice = Stopwatch()..start();
    for (var i = 0; i < comments.length; i++) {
      if (i % 256 == 0 && slice.elapsedMilliseconds >= 2) {
        await Future<void>.delayed(Duration.zero);
        if (!active()) return null;
        slice.reset();
      }
      final comment = comments[i];
      final ms = comment.timestamp.inMilliseconds;
      final key = DanmakuDeduplicator.normalizeExact(comment.text);
      if (key.isEmpty || ms < 0 || (duration > 0 && ms >= duration)) {
        invalid++;
        continue;
      }
      final previous = last[key];
      if (previous != null && ms - previous <= window) {
        duplicates++;
        continue;
      }
      last[key] = ms;
      if (duration > 0) occupied.add(ms * 12 ~/ duration);
    }
    return (
      rawCount: comments.length,
      effectiveCount: comments.length - duplicates - invalid,
      duplicateCount: duplicates,
      invalidCount: invalid,
      coverage: duration > 0 ? occupied.length / 12 : null,
      latencyMs: latencyMs.clamp(0, 1 << 31),
      priorFailures: priorFailures,
    );
  }

  // Compare verified siblings or identity-score ties. Coverage and clean ratio can at
  // most halve a pool's contribution; health and latency settle close calls.
  static double _utility(DanmuPoolQuality q) {
    if (q.rawCount == 0) return 0;
    final clean = q.effectiveCount / q.rawCount;
    final breadth = q.coverage ?? 1.0;
    return q.effectiveCount * (1 + breadth) * (1 + clean) /
        (1 + q.priorFailures.clamp(0, 3) * 0.05 + (q.latencyMs ~/ 250).clamp(0, 10) * 0.01);
  }

  static const _lastEagerPriority = 4;
  static int _priority(DanmuEpisodeCandidate c) => _feedPriority(_platform(c));
  static int _feedPriority(String feed) => switch (feed) {
    'dandan' => 0,
    'bilibili' => 1,
    'bahamut' => 2,
    'tencent' || 'iqiyi' || 'youku' || 'imgo' => 3,
    'renren' => _lastEagerPriority,
    'animeko' => 5,
    _ => 6,
  };

  static String _platform(DanmuEpisodeCandidate c) =>
      _feed(c.bangumiTitle ?? '', c.provider);

  static bool _sparse(DanmuPoolQuality quality, int seconds) {
    // Match needsSupplement's rate, using the measured twelve-bin coverage.
    final minutes = seconds > 0 ? (seconds + 59) ~/ 60 : 24;
    return quality.effectiveCount < minutes * 12 || (quality.coverage ?? 1) < 0.5;
  }

  static bool _safeDuration(int? ms, int seconds) => seconds <= 0 ||
      ms == null || ms <= 0 ||
      (seconds * 1000 - ms).abs() <= (seconds * 50).clamp(30000, double.infinity);

  static bool _improves(DanmuPoolQuality p, DanmuPoolQuality q, int seconds) =>
      _sparse(p, seconds) && q.effectiveCount >= 120 &&
      q.effectiveCount >= 2 * p.effectiveCount &&
      q.effectiveCount >= .70 * q.rawCount && (q.coverage ?? 1) >= .50 &&
      _utility(q) > _utility(p);

  static Future<DanmuMatchFetchResult?> recheckPromotion(
    DanmuMatchFetchResult result, int seconds, bool Function() active,
  ) async {
    final evidence = result.promotion;
    if (evidence == null || seconds <= 0) return result;
    final original = evidence.original;
    if (!_safeDuration(evidence.durationMs, seconds)) return original;
    Future<DanmuPoolQuality?> measure(DanmuMatchFetchResult pool) => _measure(
        pool.comments, seconds, pool.quality!.latencyMs, pool.quality!.priorFailures, active);
    final p = await measure(original);
    if (p == null || !active()) return null;
    final q = await measure(result);
    if (q == null || !active()) return null;
    return _improves(p, q, seconds) ? result : original;
  }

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
    int? fallbackSeasonNumber,
    List<String> extraTitles = const <String>[],
    DanmuSearchContext? context,
    Duration? deadlineOverride,
    DanmuMatchRun? execution,
  }) async {
    if (_servers.isEmpty) return null;
    final run = execution ?? DanmuMatchRun();
    final generation = _policy.generation;
    bool active() => run.active && _policy.isCurrent(generation);
    if (!active()) return null;
    final cache = <(String, String), DanmuCatalogue>{};
    final priorFailures = {
      for (final server in _servers)
        server.url: _policy.endpointBreakerSnapshot(server).consecutiveFailures,
    };
    var probes = 0;
    final limitedPeers = <String>{};
    // Freeze one small endpoint set across tiers and the filename fallback.
    // Manual searches and explicit bindings keep all configured endpoints.
    final targets = _servers.where((s) => !_policy.rateLimited(s)).take(4).toList();
    bool exhausted() => targets.every(_policy.rateLimited);
    if (exhausted()) {
      _policy.noteExhausted(run, _servers);
      return null;
    }

    // One wall-clock budget covers search, hash fallback and the comment fetch
    // so a wedged proxy can never stack the old 15 s + 10 s + 20 s worst case.
    extraTitles = {...?context?.aliases, ...extraTitles}.toList(growable: false);
    final requested = deadlineOverride ?? _policy.matchDeadline;
    final budget = context?.budget;
    final effectiveDeadline = budget != null && budget < requested ? budget : requested;
    final effectiveDiscoveryDeadline =
        DanmuRequestPolicy.discoveryDeadline(effectiveDeadline);
    final startedAt = _policy.clock();
    final title = (fallbackTitle ?? context?.title ?? '').trim();
    final plan = DanmuSearchTerms.buildSearchPlan(title, fileName, extraTitles, context);
    final file = MediaTitleSanitizer.parseFilename(fileName);
    final requestedYear = context?.year ?? file.claimedYear ?? DanmuSearchTerms.featureYear(title);
    final labels = '$title $fileName ${context?.episodeTitle ?? ''}';
    if (DanmuSearchTerms.special.hasMatch(labels)) {
      final kind = DanmuSearchTerms.specialKind(labels);
      final numbers = DanmuSearchTerms.specialToken
          .allMatches(labels)
          .map((m) => int.tryParse(m[2] ?? ''))
          .nonNulls
          .toSet();
      if (fallbackEpisodeNumber != null) numbers.add(fallbackEpisodeNumber);
      if (kind == null || numbers.length != 1 || numbers.single <= 0) {
        return null;
      }
      final candidate = await _search.resolveSpecial(
        run: run,
        generation: generation,
        targets: targets,
        kind: kind,
        number: numbers.single,
        title: title.isEmpty ? file.cleanSeriesTitle : title,
        startedAt: startedAt,
        deadline: effectiveDiscoveryDeadline,
        active: active,
      );
      if (!active() || candidate == null) return null;
      final budget = _policy.remainingBudget(
        startedAt,
        effectiveDeadline,
        _policy.commentRequestTimeout,
      );
      if (budget <= Duration.zero) return null;
      final response = await _policy.guarded(
        generation,
        candidate.server,
        budget,
        (timeout) => _transport.fetchCommentsOn(
          candidate.server,
          candidate.episodeId,
          sourceId: sourceId,
          isCurrent: active,
          cancelled: run.cancelled,
          timeout: timeout,
        ),
        run: run,
      );
      if (!active()) return null;
      run.rateLimited = response.errorCode == 'http_429';
      final comments = response.value;
      if (comments == null || comments.isEmpty) return null;
      return DanmuMatchFetchResult(
        label: candidate.label,
        episodeId: candidate.episodeId,
        comments: comments,
        serverUrl: candidate.server.url,
        serverLabel: candidate.server.label,
      );
    }
    final prefer = targets.any((s) => _isLoopback(s.url)) &&
        (await preferDandan?.call() ?? false);
    if (!active()) return null;
    bool managed(String url) =>
        prefer && _isLoopback(url) && url == managedEndpoint?.call();
    int cataloguePriority(DanmuAnimeSearchResult hit) =>
        managed(hit.serverUrl) ? _feedPriority(_feed(hit.animeTitle, hit.source)) : 6;
    final splitTitle = DanmuSearchTerms.edition(plan.scoringQueryTitle);
    final expectedPart = context?.part ?? splitTitle.part;
    final expectedSeason =
        context?.season ??
        (splitTitle.part == null ? file.seasonNumber : null) ??
        splitTitle.season ??
        fallbackSeasonNumber ??
        (splitTitle.part == null ? MediaTitleSanitizer.extractSeasonHint(plan.scoringQueryTitle) : null);
    final movieHinted = file.isMovieHint || MediaTitleSanitizer.hasMovieHint(title);
    final tvVeto = context?.vetoesFeature(fallbackEpisodeNumber) == true ||
        (expectedSeason ?? 1) > 1 || expectedPart != null ||
        (file.seasonNumber != null && context?.online != true) ||
        (file.episodeNumber ?? 1) != 1 || (fallbackEpisodeNumber ?? 1) != 1;
    final confirmedSingle = context?.mainEpisodeCount == 1 &&
        context?.singleFeature == true && context?.complete == true;
    final explicitMovie = !tvVeto && (movieHinted || context?.isMovie == true ||
        (confirmedSingle && videoDurationSeconds >= 2700));
    if (context?.isSpecial == true || (context?.nonMain == true && !explicitMovie)) {
      return null;
    }
    final fileNumber = context?.seasonEpisode ?? file.episodeNumber;
    fallbackEpisodeNumber = context?.absolute ?? context?.seasonEpisode ?? fallbackEpisodeNumber;
    if (movieHinted && tvVeto && (context?.mainEpisodeCount ?? 0) <= 1) {
      return null;
    }
    final numberedMovie = explicitMovie &&
        (fileNumber != null || fallbackEpisodeNumber != null);
    // Structured ordinals are authoritative even when there is no SxxExx
    // in the filename. Only infer the ordering for legacy, untyped inputs.
    final structured = context?.absolute != null && context?.seasonEpisode != null;
    if (structured &&
        (context!.seasonEpisode! <= 0 ||
            context.absolute! < context.seasonEpisode!)) {
      return null;
    }
    final conflicting = (structured || file.seasonNumber != null) &&
        fileNumber != null &&
        fallbackEpisodeNumber != null &&
        fileNumber != fallbackEpisodeNumber;
    // Test both ordinals against the same episode. Neither alone wins.
    final requestedEpisode = explicitMovie ? null : conflicting &&
        fileNumber > fallbackEpisodeNumber ? fileNumber : fallbackEpisodeNumber;
    final localOrdinal = !conflicting ? null :
        requestedEpisode == fileNumber ? fallbackEpisodeNumber : fileNumber;
    final releaseYears = <String, Set<int>>{};
    void observeRelease(String raw) {
      final year = DanmuSearchTerms.featureYear(raw);
      if (year == null) return;
      final key = DanmuSearchTerms.releaseKey(raw);
      if (key.isNotEmpty) (releaseYears[key] ??= {}).add(year);
    }
    Set<int> yearsOf(DanmuEpisodeCandidate c) =>
        releaseYears[DanmuSearchTerms.releaseKey(c.bangumiTitle ?? '')] ?? const {};
    bool ambiguous(DanmuEpisodeCandidate candidate) {
      final years = yearsOf(candidate);
      if (requestedYear == null) return years.length > 1;
      return !years.contains(requestedYear) &&
          years.where((year) => (year - requestedYear).abs() == 1).length > 1;
    }
    final catalogues = <(String, String), DanmuAnimeSearchResult>{};
    final adjacent = <DanmuEpisodeCandidate, Set<DanmuEpisodeCandidate>>{};
    final failures = <DanmuEpisodeCandidate, DanmuPartialEvidence>{};
    bool owns(DanmuEpisodeCandidate c, DanmuAnimeSearchResult hit) =>
        c.server.url == hit.serverUrl && c.catalogId == hit.bangumiId;
    bool sameTitle(DanmuEpisodeCandidate c, DanmuAnimeSearchResult hit) =>
        DanmuSearchTerms.releaseKey(hit.animeTitle) ==
            DanmuSearchTerms.releaseKey(c.bangumiTitle ?? '');
    bool precise(DanmuEpisodeCandidate c) {
      final n = requestedEpisode;
      final ordinal = c.providerEpisodeNumber;
      final rows = cache[(c.server.url, c.catalogId)]?.rows;
      if (n == null || n <= 0 || ordinal == null || rows == null ||
          !_verifiedEpisode(c, n) || c.episodeNumber != n) {
        return false;
      }
      final row = rows.where((ep) => ep.parsedEpisodeNumber == ordinal).singleOrNull;
      if (row == null || row.episodeId != c.episodeId) return false;
      final evidence = DanmuSearchTerms.episodeEvidence(row.episodeTitle);
      if (evidence.conflict) return false;
      if (ordinal == n) return row.matchesOrdinal(n);
      return c.mappedOrdinal && context?.complete == true &&
          context?.absolute == n && context?.seasonEpisode == ordinal &&
          (evidence.number == null || evidence.number == ordinal || evidence.number == n);
    }

    bool consistent(DanmuEpisodeCandidate c) {
      final key = (c.server.url, c.catalogId);
      final detail = cache[key];
      final raw = c.bangumiTitle ?? '';
      return DanmuSearchTerms.detailEditionAgrees(raw, detail?.title ?? '',
          episodeTitle: DanmuSearchTerms.episodeLabel(c.label, raw),
          searchType: catalogues[key]?.typeDescription ?? c.typeDescription,
          detailType: detail?.type ?? '', movie: c.verifiedFeature || explicitMovie);
    }

    bool strong(DanmuEpisodeCandidate c, DanmakuMatchScore score) {
      final raw = c.bangumiTitle ?? '';
      return score.isHighConfidence && score.totalScore >= .900 &&
          score.titleScore == 1 && score.episodeScore == 1 && precise(c) && consistent(c) &&
          [title, if (context?.originalTitle.isNotEmpty == true) context!.originalTitle]
              .any((t) => DanmuSearchTerms.sameFullTitle(
                  DanmuSearchTerms.cleanProviderTitle(raw), t) &&
                  DanmuSearchTerms.versionIdentity(t, includeBroadcast: false) ==
                      DanmuSearchTerms.versionIdentity(raw, includeBroadcast: false) &&
                  DanmuSearchTerms.compatibleEdition(t, raw) && _editionKey(t) == _editionKey(raw));
    }

    int? candidateYear(DanmuEpisodeCandidate c) =>
        DanmuSearchTerms.featureYear(c.bangumiTitle ?? '') ??
        DanmuSearchTerms.featureYear(cache[(c.server.url, c.catalogId)]?.title ?? '');

    bool eligibleYear(DanmuEpisodeCandidate c) {
      if (requestedYear == null) return true;
      final raw = c.bangumiTitle ?? '';
      final year = candidateYear(c);
      final years = yearsOf(c);
      if (year == null) {
        return years.isEmpty ||
            (years.length == 1 && (years.single - requestedYear).abs() <= 1);
      }
      return year == requestedYear ||
          (adjacent.containsKey(c) && years.length == 2 && !run.incompleteSearch) ||
          (!years.contains(requestedYear) &&
          (year - requestedYear).abs() == 1 && !DanmuSearchTerms.nonTv(raw));
    }
    final seenEpisodeKeys = <String>{};
    final reserves = <DanmuEpisodeCandidate>[];
    final confidence = <DanmuEpisodeCandidate, DanmakuMatchScore>{};
    final partialCandidates = <DanmuEpisodeCandidate>{};
    final translatedEditions = <String>{};
    bool siblings(DanmuEpisodeCandidate a, DanmuEpisodeCandidate b) =>
        consistent(a) && consistent(b) && (requestedEpisode == null
            ? _sameFeature(a, b)
            : adjacent[a]?.contains(b) == true || adjacent[b]?.contains(a) == true ||
                _sameRelease(a, b, requestedEpisode, translatedEditions));
    bool samePool(DanmuEpisodeCandidate a, DanmuEpisodeCandidate b) {
      final left = confidence[a]!;
      final right = confidence[b]!;
      return (left.totalScore == right.totalScore ||
          (left.isHighConfidence && right.isHighConfidence &&
              a.hasHashMatch == b.hasHashMatch)) && siblings(a, b);
    }
    bool densePeer(DanmuEpisodeCandidate p, DanmuEpisodeCandidate q) {
      final year = DanmuSearchTerms.featureYear(p.bangumiTitle ?? '');
      return managed(p.server.url) && requestedEpisode != null &&
          p.server.url == q.server.url && _platform(p) != _platform(q) &&
          p.episodeId != q.episodeId && year != null &&
          confidence[p]!.isHighConfidence && confidence[q]!.isHighConfidence &&
          (year == DanmuSearchTerms.featureYear(q.bangumiTitle ?? '') ||
              adjacent[p]?.contains(q) == true || adjacent[q]?.contains(p) == true) &&
          precise(p) && precise(q) && siblings(p, q) &&
          _safeDuration(q.durationMs, videoDurationSeconds);
    }
    final scoredPool = <_ScoredPool>[];
    // A dense primary can request one live witness. Its pool is never
    // eligible for selection, promotion or supplement.
    final witnesses = <DanmuEpisodeCandidate, bool>{};
    final failedComments = <DanmuEpisodeCandidate>{};
    final failedCatalogues = <DanmuAnimeSearchResult>{};
    final sparseStarts = <String, DateTime>{};
    final sparseExtras = <String, int>{};
    var discoveredAnyCandidate = false;
    var ambiguousRelease = false;

    Future<void> evaluateBatch(List<DanmuEpisodeCandidate> batch, {
      Set<String>? partialServers,
      DanmuEpisodeCandidate? sparseAnchor,
    }) async {
      if (batch.isEmpty || !active()) return;
      discoveredAnyCandidate = true;
      final uniqueBatch = <DanmuEpisodeCandidate>[];
      for (final candidate in batch) {
        final candidatePart = DanmakuMatchScorer.partOf(candidate.bangumiTitle ?? '');
        if (expectedPart != null && candidatePart != expectedPart) continue;
        final raw = candidate.bangumiTitle ?? '';
        final keyName = DanmuSearchTerms.releaseKey(raw);
        final year = candidateYear(candidate);
        if (year != null && keyName.isNotEmpty) {
          (releaseYears[keyName] ??= {}).add(year);
        }
        final key = '${candidate.server.url}|${candidate.episodeId}';
        if (seenEpisodeKeys.add(key)) {
          uniqueBatch.add(candidate);
        }
      }
      // TV searches track completeness per keyword and endpoint. A partial
      // response elsewhere says nothing about this catalogue.
      bool partial(DanmuEpisodeCandidate c) =>
          partialServers?.contains(c.server.url) ?? run.incompleteSearch;
      partialCandidates.addAll(uniqueBatch.where(partial));

      final scores = <DanmuEpisodeCandidate, DanmakuMatchScore>{
        for (final candidate in uniqueBatch)
          candidate: _scoreCandidate(
            candidate,
            queryTitle: plan.scoringQueryTitle,
            queryAliases: plan.queryAliases,
            episodeNumber: requestedEpisode,
            durationSeconds: videoDurationSeconds,
          ),
      };
      // Prove the preceding December release before ranking or spending a probe.
      if (prefer && requestedYear != null && requestedEpisode != null &&
          !run.incompleteSearch && !run.rateLimited && context?.isMovie != true) {
        for (final c in uniqueBatch) {
          final years = yearsOf(c);
          if (_platform(c) != 'dandan' || !managed(c.server.url) ||
              candidateYear(c) != requestedYear - 1 ||
              years.length != 2 || !years.contains(requestedYear) ||
              !strong(c, scores[c]!)) {
            continue;
          }
          final peers = <DanmuEpisodeCandidate>{};
          var proved = false;
          final complete = catalogues.values.where((hit) => sameTitle(c, hit)).every((hit) {
            if (owns(c, hit)) return true;
            final peer = uniqueBatch.where((p) => owns(p, hit)).singleOrNull;
            if (peer == null || peer.server.url != c.server.url ||
                _platform(peer).isEmpty || _platform(peer) == 'dandan' ||
                candidateYear(peer) != requestedYear ||
                !strong(peer, scores[peer]!) ||
                peer.providerEpisodeNumber != c.providerEpisodeNumber ||
                peer.mappedOrdinal != c.mappedOrdinal) {
              return false;
            }
            final evidence = _matchingRuns(catalogues[(c.server.url, c.catalogId)], hit, cache);
            if (evidence == _RunEvidence.conflict) return false;
            if (evidence == _RunEvidence.confirmed) proved = true;
            peers.add(peer);
            return true;
          });
          if (complete && proved) adjacent[c] = peers;
        }
      }
      uniqueBatch.removeWhere((c) => !eligibleYear(c));
      if (uniqueBatch.isEmpty) return;
      confidence.addEntries(scores.entries.where((e) => eligibleYear(e.key)));
      // When a remake shares an alias with the original, prefer the
      // canonical name over an alias-only match at the same score.
      bool primaryMatch(DanmuEpisodeCandidate candidate) =>
          title.isNotEmpty &&
          DanmuSearchTerms.sameFullTitle(
              DanmuSearchTerms.cleanProviderTitle(candidate.bangumiTitle ?? ''), title);
      final dubbed = {
        if (prefer)
          for (final c in uniqueBatch)
            if (managed(c.server.url) && DanmuSearchTerms.dubbed(c.bangumiTitle ?? '')) c,
      };
      final ranked = uniqueBatch.indexed.toList()
        ..sort((a, b) {
          final highA = scores[a.$2]!.isHighConfidence;
          final highB = scores[b.$2]!.isHighConfidence;
          if (highA != highB) return highA ? -1 : 1;
          final dubA = dubbed.contains(a.$2);
          final dubB = dubbed.contains(b.$2);
          if (dubA != dubB) return dubA ? 1 : -1;
          final scoreOrder =
              scores[b.$2]!.totalScore.compareTo(scores[a.$2]!.totalScore);
          if (scoreOrder != 0) return scoreOrder;
          final primaryA = primaryMatch(a.$2);
          final primaryB = primaryMatch(b.$2);
          if (primaryA != primaryB) return primaryA ? -1 : 1;
          return a.$1.compareTo(b.$1);
        });
      final first = ranked.first.$2;
      if (ambiguous(first)) {
        ambiguousRelease = true;
        return;
      }
      ranked.removeWhere((r) => ambiguous(r.$2));
      // Sort only the slots of the same local edition before the six-probe
      // cutoff. Never use provider rank to compare unrelated releases.
      final local = ranked.where((r) => managed(r.$2.server.url)).toList();
      if (prefer) {
        final visited = <String>{};
        for (final (_, anchor) in local) {
          if (!visited.add(anchor.server.url)) continue;
          // Movies use exact same-year feature evidence (no TV episode score).
          // For weaker TV scores retain only the original Dandan preference.
          final high = requestedEpisode == null || scores[anchor]!.isHighConfidence;
          final slots = <int>[
            for (var i = 0; i < ranked.length; i++)
              if (ranked[i].$2 == anchor ||
                  ((high || _platform(ranked[i].$2) == 'dandan') &&
                      samePool(anchor, ranked[i].$2))) i,
          ];
          final ties = slots.map((i) => ranked[i]).toList()
            ..sort((a, b) {
              final order = _priority(a.$2).compareTo(_priority(b.$2));
              return order != 0 ? order : a.$1.compareTo(b.$1);
            });
          for (final (i, slot) in slots.indexed) {
            ranked[slot] = ties[i];
          }
        }
      }
      final commentTimeouts = <String>{};
      reserves.addAll(ranked.map((entry) => entry.$2));
      // Keep independent servers parallel and local catalogue probes serial.
      final groups = <String, List<DanmuEpisodeCandidate>>{};
      for (final (index, candidate) in ranked.take(6)) {
        final url = candidate.server.url;
        final local = _isLoopback(url);
        (groups[local ? url : '$url#$index'] ??= []).add(candidate);
      }
      await Future.wait(groups.values.map((group) async {
        final peer = group.first.courPeer;
        if (peer != null && managed(group.first.server.url) && managed(peer.server.url)) {
          // A verified prior run may already have contributed the local
          // episode. Move that scored object rather than dispatching twice.
          final existing = group.indexWhere((c) =>
              c.server.url == peer.server.url && c.episodeId == peer.episodeId &&
              c.bangumiId == peer.bangumiId && c.label == peer.label);
          final key = '${peer.server.url}|${peer.episodeId}';
          if (existing > 0) {
            if (samePool(group.first, group[existing])) {
              group.insert(0, group.removeAt(existing));
            }
          } else if (!seenEpisodeKeys.contains(key)) {
            final score = _scoreCandidate(
              peer,
              queryTitle: plan.scoringQueryTitle,
              queryAliases: plan.queryAliases,
              episodeNumber: requestedEpisode,
              durationSeconds: videoDurationSeconds,
            );
            confidence[peer] = score;
            if (samePool(group.first, peer)) {
              scores[peer] = score;
              if (partial(peer)) partialCandidates.add(peer);
              seenEpisodeKeys.add(key);
              group.insert(0, peer);
            } else {
              confidence.remove(peer);
            }
          }
        }
        final endpoint = group.first.server.url;
        var sparse = sparseAnchor;
        var witnessOnly = false;
        final triedFeeds = {
          if (sparseAnchor != null)
            for (final p in scoredPool)
              if (p.candidate.server.url == endpoint) _platform(p.candidate),
        };
        for (final (index, candidate) in group.indexed) {
          if (!active() || probes >= 6) return;
          var budget = _policy.remainingBudget(
            startedAt,
            effectiveDeadline,
            _policy.commentRequestTimeout,
          );
          if (budget <= Duration.zero) return;
          if (sparse != null) {
            if ((sparseExtras[endpoint] ?? 0) >= 2 || _policy.supplementLimited(candidate.server) ||
                _policy.rateLimited(candidate.server)) {
              break;
            }
            // Leave lower-yield sources to the lazy supplement. Don't spend
            // the tail of the auto-load deadline waiting for a slow peer.
            // With no measured duration or target year, retain the legacy
            // single-probe path for an already preferred Dandan result.
            final eager = _platform(candidate) == 'animeko' &&
                (videoDurationSeconds > 0 || requestedYear != null ||
                    _platform(sparse) != 'dandan') && densePeer(sparse, candidate);
            if ((_priority(candidate) > _lastEagerPriority && !eager) ||
                triedFeeds.contains(_platform(candidate)) || !samePool(sparse, candidate)) {
              continue;
            }
            budget = _policy.remainingBudget(
              sparseStarts[endpoint]!,
              const Duration(milliseconds: 1250),
              budget - const Duration(milliseconds: 250),
            );
            if (budget < const Duration(milliseconds: 250)) break;
            sparseExtras[endpoint] = (sparseExtras[endpoint] ?? 0) + 1;
          }
          triedFeeds.add(_platform(candidate));
          probes++;
          final begin = _policy.clock();
          final outcome = await _policy.guarded(
            generation,
            candidate.server,
            budget,
            (timeout) => _transport.fetchCommentsOn(
              candidate.server,
              candidate.episodeId,
              sourceId: sourceId,
              isCurrent: active,
              cancelled: run.cancelled,
              timeout: timeout,
            ),
            run: run,
            supplement: sparse != null || witnessOnly,
            timedOutEndpoints: commentTimeouts,
          );
          if (outcome.errorCode == 'http_429') limitedPeers.add(endpoint);
          if (!active()) return;
          if (outcome.errorCode != null) failedComments.add(candidate);
          final comments = outcome.value ?? const <DanmakuComment>[];
          final quality = await _measure(
            comments, videoDurationSeconds,
            _policy.clock().difference(begin).inMilliseconds,
            priorFailures[candidate.server.url] ?? 0, active,
          );
          if (quality == null || !active()) return;
          if (witnessOnly) {
            witnesses[candidate] = quality.effectiveCount > 0;
            break;
          }
          scoredPool.add((
            candidate: candidate,
            comments: comments,
            score: scores[candidate]!,
            quality: quality,
          ));
          if (outcome.errorCode == 'http_429' ||
              (sparse != null && outcome.errorCode == 'timeout')) {
            break;
          }
          if (quality.effectiveCount == 0) continue;
          // A partial response needs live comments from a distinct feed.
          // Stay within the same probe and deadline budgets even on dense hits.
          if (partial(candidate) && managed(endpoint) && sparse == null &&
              !_sparse(quality, videoDurationSeconds) && !run.rateLimited &&
              index == 0 && group.length > 1 && samePool(candidate, group[1]) &&
              _platform(candidate) != _platform(group[1])) {
            witnessOnly = true;
            continue;
          }
          // External servers and explicit source orders retain lazy fallback.
          if (!managed(endpoint) || !_sparse(quality, videoDurationSeconds) ||
              (requestedEpisode != null && !scores[candidate]!.isHighConfidence)) {
            break;
          }
          if (sparse == null) {
            sparse = candidate;
            sparseStarts.putIfAbsent(endpoint, _policy.clock);
          }
        }
      }));
    }

    final promotions = <DanmuEpisodeCandidate, _ScoredPool>{};
    _ScoredPool? bestFromPool([Iterable<_ScoredPool>? candidates]) {
      // Evaluate an endpoint's serial probes together before comparing servers.
      final groups = <String, List<_ScoredPool>>{};
      for (final entry in candidates ?? scoredPool) {
        (groups[entry.candidate.server.url] ??= []).add(entry);
      }
      _ScoredPool? winner;
      for (final server in _servers) {
        _ScoredPool? best;
        for (final entry in groups[server.url] ?? const <_ScoredPool>[]) {
          if (entry.quality.effectiveCount == 0 || !eligibleYear(entry.candidate)) continue;
          if (best == null) {
            best = entry;
            continue;
          }
          final cmp = entry.score.totalScore.compareTo(best.score.totalScore);
          if (requestedEpisode != null && managed(server.url) &&
              const {'animeko', 'dandan'}.contains(_platform(entry.candidate)) &&
              _platform(best.candidate) != _platform(entry.candidate) &&
              _sparse(best.quality, videoDurationSeconds)) {
            if (_improves(best.quality, entry.quality, videoDurationSeconds) &&
                densePeer(best.candidate, entry.candidate)) {
              if (candidates == null && videoDurationSeconds <= 0) {
                promotions[entry.candidate] = promotions[best.candidate] ?? best;
              }
              best = entry;
            }
            continue;
          }
          final comparable = cmp == 0 || samePool(entry.candidate, best.candidate);
          final quality = _utility(entry.quality).compareTo(_utility(best.quality));
          if (comparable
              ? quality > 0 || (quality == 0 && managed(server.url) &&
                  _priority(entry.candidate) < _priority(best.candidate) &&
                  samePool(entry.candidate, best.candidate))
              : cmp > 0) {
            best = entry;
          }
        }
        if (best == null) continue;
        if (winner == null || best.score.totalScore > winner.score.totalScore ||
            (best.score.totalScore == winner.score.totalScore &&
                _utility(best.quality) > _utility(winner.quality))) {
          winner = best;
        }
      }
      return winner;
    }

    if (requestedEpisode != null) {
      // Episode-number-verified candidates (absolute or season-mapped) are the
      // only trustworthy pool for TV episodes: server-side hash/filename
      // "matches" can point at a neighbouring episode (e.g. dandanplay episode
      // 4 vs the correct season-2 episode 6 for absolute 20).
      // Dispatch one title at a time. A slow alias can saturate the local
      // sidecar even if we stop awaiting its response. Keep all aliases as
      // scoring evidence and retain parallel endpoints for each title.
      final planned = plan.tier1.followedBy(plan.tier2);
      final keywords = (context == null ? planned.take(4) : planned).toList();
      ({String keyword, DanmuEpisodeCandidate anchor})? followUp;
      for (final (index, keyword) in keywords.indexed) {
        if (!active() || exhausted() || probes >= 6) break;
        if (followUp != null && keyword != followUp.keyword) continue;
        // A managed aggregate can wait 6s for one slow source. When both
        // requests fit, leave a full window for the first fallback as well.
        final reserve = prefer && effectiveDiscoveryDeadline >= const Duration(seconds: 13)
            ? effectiveDiscoveryDeadline ~/ 2 : effectiveDiscoveryDeadline ~/ 3;
        final searchDeadline = index == 0 && keywords.length > 1
            ? effectiveDiscoveryDeadline - reserve : effectiveDiscoveryDeadline;
        final budget = _policy.remainingBudget(
          startedAt,
          searchDeadline,
          _policy.searchRequestTimeout,
        );
        if (budget <= Duration.zero) break;
        final partialServers = <String>{};
        final evidence = <String, DanmuPartialEvidence>{};
        final candidates = await _search.resolveViaSearch(
          onCatalogueFailure: failedCatalogues.add,
          observeCatalogue: (hit) => catalogues[(hit.serverUrl, hit.bangumiId)] = hit,
          onPartialEvidence: (e) {
            if (e.keyword == keyword && e.generation == generation) evidence[e.serverUrl] = e;
          },
          onPartial: partialServers.add,
          cataloguePriority: prefer ? cataloguePriority : null,
          run: run,
          targets: followUp == null ? targets : [followUp.anchor.server],
          episodeCache: cache,
          isActive: active,
          generation: generation,
          titles: <String>[keyword],
          matchTitles: plan.matchTitles,
          expectedSeason: expectedSeason,
          requestedYear: requestedYear,
          observeRelease: observeRelease,
          context: context,
          requiredLocalOrdinal: localOrdinal,
          episodeNumber: requestedEpisode,
          startedAt: startedAt,
          deadline: searchDeadline,
          episodeDeadline: followUp == null ? effectiveDeadline : searchDeadline,
        );
        for (final c in candidates) {
          if (evidence[c.server.url] case final failure?) failures[c] = failure;
        }
        if (followUp != null) {
          // This is a quality probe, not another opportunity to choose the
          // work. Never let an unrelated alias hit displace the first pool.
          final anchor = followUp.anchor;
          final sparse = sparseStarts.containsKey(anchor.server.url) &&
              scoredPool.any((p) => p.candidate == anchor &&
                  _sparse(p.quality, videoDurationSeconds));
          await evaluateBatch([
            for (final c in candidates)
              if ((_priority(c) <= 1 || (sparse && _platform(c) == 'animeko')) &&
                  siblings(anchor, c)) c,
          ], partialServers: partialServers, sparseAnchor: sparse ? anchor : null);
          break;
        }
        await evaluateBatch(candidates, partialServers: partialServers);
        final best = bestFromPool();
        if (best != null && best.score.isHighConfidence &&
            !ambiguous(best.candidate) && !ambiguousRelease) {
          final primary = best.candidate;
          if (!managed(primary.server.url) || _policy.supplementLimited(primary.server) ||
              _policy.rateLimited(primary.server) ||
              !_verifiedEpisode(primary, requestedEpisode) ||
              scoredPool.any((p) => p.quality.effectiveCount > 0 &&
                  (p.candidate == primary || siblings(primary, p.candidate)) &&
                  (_priority(p.candidate) == 0 ||
                      _priority(p.candidate) == 1 && !_sparse(p.quality, videoDurationSeconds)))) {
            break;
          }
          final alias = plan.providerAliases.where(keywords.skip(index + 1).contains).firstOrNull;
          if (alias == null) break;
          followUp = (keyword: alias, anchor: primary);
          final raw = primary.bangumiTitle ?? '';
          if (_editionKey(raw) == _editionKey(title) &&
              DanmuSearchTerms.seasonOf(raw) == DanmuSearchTerms.seasonOf(alias) &&
              DanmuSearchTerms.edition(raw).part == DanmuSearchTerms.edition(alias).part &&
              DanmuSearchTerms.compatibleEdition(raw, alias)) {
            translatedEditions.addAll([_editionKey(raw), _editionKey(alias)]);
          }
        }
      }
      if (ambiguousRelease) return null;
    }

    final validHash = fileHash16Mb != null &&
        RegExp(r'^[a-fA-F0-9]{32}$').hasMatch(fileHash16Mb) &&
        fileHash16Mb != '00000000000000000000000000000000';
    if (((!discoveredAnyCandidate && !conflicting) ||
        (validHash && bestFromPool() == null)) && active() && !exhausted()) {
      // For an unnumbered film the sidecar's filename lookup can itself take
      // the whole discovery window. Start both paths under the same deadline.
      final movieHint = explicitMovie ||
          plan.matchTitles.any(MediaTitleSanitizer.hasMovieHint);
      final movie = !tvVeto && requestedEpisode == null &&
          (movieHint || (title.isNotEmpty && extraTitles.isNotEmpty));
      final filmTitles = [
        DanmuSearchTerms.preferredTitle(title, fileName, extraTitles),
        title,
        ...extraTitles,
        file.cleanSeriesTitle,
      ];
      final discovery = await Future.wait([
        _matchAcrossServers(
          run: run,
          targets: targets,
          generation: generation,
          fileName: fileName,
          fileHash16Mb: fileHash16Mb,
          fileSizeBytes: fileSizeBytes,
          videoDurationSeconds: videoDurationSeconds,
          startedAt: startedAt,
          deadline: effectiveDiscoveryDeadline,
        ),
        if (movie) _search.resolveViaSearch(
          cataloguePriority: prefer ? cataloguePriority : null,
          run: run,
          targets: targets,
          episodeCache: cache,
          isActive: active,
          generation: generation,
          titles: plan.tier1,
          matchTitles: filmTitles,
          singleMovie: true,
          videoDurationSeconds: videoDurationSeconds,
          movieYear: requestedYear,
          observeRelease: observeRelease,
          requireMovieTag: numberedMovie || !movieHint,
          episodeNumber: 1,
          startedAt: startedAt,
          deadline: effectiveDiscoveryDeadline,
          episodeDeadline: effectiveDeadline,
        ),
      ]);
      // A filename match may silently fall back to the first episode. Only
      // the catalogue path above can substantiate a change of numbering.
      if (movie) await evaluateBatch(discovery.last);
      if (ambiguousRelease) return null;
      if (bestFromPool() == null && active() && !exhausted()) {
        await evaluateBatch(discovery.first.where((candidate) {
          if ((conflicting || discoveredAnyCandidate) && !candidate.hasHashMatch) return false;
          if (!movie) {
            final raw = candidate.bangumiTitle ?? '';
            if (DanmuSearchTerms.nonTv(raw) ||
                !DanmuSearchTerms.compatibleEdition(title, raw) ||
                DanmuSearchTerms.unrequestedSequel(raw, title, expectedSeason) ||
                DanmuSearchTerms.nonTvEpisode(
                  DanmuSearchTerms.episodeLabel(candidate.label, candidate.bangumiTitle),
                  season: expectedSeason ?? DanmuSearchTerms.seasonOf(raw),
                ) ||
                (expectedSeason != null && DanmuSearchTerms.seasonOf(raw) != expectedSeason &&
                    !DanmuSearchTerms.exactNamedSeason(raw, title, expectedSeason))) {
              return false;
            }
            final requested = requestedEpisode ?? file.episodeNumber;
            if (requested != null && candidate.episodeNumber != requested &&
                !(candidate.hasHashMatch && (candidate.episodeNumber == localOrdinal ||
                    candidate.episodeNumber == null))) {
              return false;
            }
            // A filename alone cannot authorize an arbitrary TV episode.
            // Duration can corroborate an unnumbered feature only when both
            // sides lack an ordinal; it never authorizes a numbered guess.
            final unnumberedFeature = candidate.episodeNumber == null &&
                videoDurationSeconds > 0 &&
                candidate.durationMs == videoDurationSeconds * 1000;
            if (requested == null && !candidate.hasHashMatch && !unnumberedFeature) {
              return false;
            }
            return plan.matchTitles.any((t) => DanmuSearchTerms.sameFullTitle(
                DanmuSearchTerms.cleanProviderTitle(raw), t)) ||
                (candidate.hasHashMatch && raw.isEmpty);
          }
          return cache.isEmpty &&
              (candidate.episodeNumber == null || candidate.episodeNumber == 1) &&
              DanmuSearchTerms.featureEpisode(
                candidate.label, catalogue: candidate.bangumiTitle,
              ) &&
              DanmuSearchTerms.matchesFilm(
                candidate.bangumiTitle ?? '', filmTitles, year: requestedYear,
              );
        }).toList());
      }
    }

    if (!active()) return null;
    final best = bestFromPool();
    if (best == null || best.comments.isEmpty || ambiguous(best.candidate)) {
      return null;
    }
    run.acceptPrimary();
    // Preserve incomplete peer evidence without rejecting the selected pool.
    run.rateLimited = limitedPeers.contains(best.candidate.server.url);
    DanmuMatchFetchResult resolve(_ScoredPool best, {DanmuMatchFetchResult? original}) {
      final primary = best.candidate;
      // Check every pair. A feed without a year must not bridge two remakes.
      final raw = primary.bangumiTitle ?? '';
      final year = candidateYear(primary);
      final contenders = [primary];
      var unique = true;
      var corroborated = false;
      bool independent(DanmuEpisodeCandidate other) {
        final feeds = {_platform(primary), _platform(other)};
        if (feeds.length != 2 || feeds.contains('')) return false;
        for (final candidate in [primary, other]) {
          final evidence = failures[candidate];
          if (partialCandidates.contains(candidate) && evidence == null) return false;
          if (evidence != null && (evidence.unidentifiedFailure ||
              evidence.timedOutSources.any(feeds.contains))) {
            return false;
          }
        }
        return witnesses[other] ?? scoredPool.any(
            (p) => p.candidate == other && p.quality.effectiveCount > 0);
      }

      for (final entry in confidence.entries) {
        final other = entry.key;
        if (identical(other, primary) || !eligibleYear(other) ||
            (!entry.value.isHighConfidence && entry.value.totalScore < best.score.totalScore - 0.03)) {
          continue;
        }
        final name = other.bangumiTitle ?? '';
        if (!DanmuSearchTerms.dubbed(raw) && DanmuSearchTerms.dubbed(name) &&
            DanmuSearchTerms.releaseKey(raw) == DanmuSearchTerms.releaseKey(name)) {
          continue;
        }
        if (!contenders.every((c) => siblings(c, other))) {
          unique = false;
          break;
        }
        contenders.add(other);
        if (entry.value.isHighConfidence && year != null &&
            year == candidateYear(other) && independent(other)) {
          corroborated = true;
        }
      }
      bool sameYearPeer(DanmuEpisodeCandidate c) => c != primary &&
          candidateYear(c) == year && siblings(primary, c);
      final failedPeer = failedComments.any(sameYearPeer) ||
          failedCatalogues.any((h) => sameTitle(primary, h) &&
              DanmuSearchTerms.featureYear(h.animeTitle) == year);
      final emptyPeer = witnesses.entries.any((e) => !e.value && sameYearPeer(e.key)) ||
          scoredPool.any((p) =>
          p.quality.effectiveCount == 0 && sameYearPeer(p.candidate));
      final partialOnly = failedPeer || (partialCandidates.contains(primary) && !corroborated);
      final evidence = failures[primary];
      final feed = _platform(primary);
      final exempt = partialOnly && !failedPeer && requestedEpisode != null && requestedYear != null &&
          year == requestedYear && yearsOf(primary).length == 1 &&
          managed(primary.server.url) &&
          const {'dandan', 'animeko', 'bilibili', 'bahamut'}.contains(feed) &&
          best.quality.effectiveCount > 0 && strong(primary, best.score) &&
          evidence != null && evidence.generation == generation &&
          evidence.serverUrl == primary.server.url && !evidence.unidentifiedFailure &&
          evidence.timedOutSources.isNotEmpty && !evidence.timedOutSources.contains(feed) &&
          !run.rateLimited && !_policy.rateLimited(primary.server) &&
          catalogues.values.where((hit) => sameTitle(primary, hit)).every((hit) =>
              DanmuSearchTerms.featureYear(hit.animeTitle) == year &&
              confidence.keys.any((c) => owns(c, hit) && precise(c)));
      // A legacy unnumbered alias search can preview a structured film. It
      // cannot on its own establish the target item's movie identity.
      final unconfirmedFilm = primary.verifiedFeature && !explicitMovie &&
          !_movieTag.hasMatch(raw) && !plan.matchTitles.any(MediaTitleSanitizer.hasMovieHint);
      final editionMatches = DanmuSearchTerms.sameQualifiers(title, raw);
      // Legacy undated TV queries permit presentation suffixes for a
      // complete current-episode hit only. Never promote it to a series.
      final presentationOnly = requestedYear == null && requestedEpisode != null &&
          !partialCandidates.contains(primary) &&
          DanmuSearchTerms.sameQualifiers(title, raw, presentationOnly: true);
      final trusted = (editionMatches || presentationOnly) &&
          consistent(primary) && !unconfirmedFilm && active() && _policy.clock().difference(startedAt) < effectiveDeadline &&
          unique && (best.score.isHighConfidence || primary.hasHashMatch) &&
          (!partialOnly || exempt);
      final localized = primary.confirmedLocalized && requestedEpisode != null &&
          reserves.any((other) => other.confirmedLocalized &&
              _sameRelease(primary, other, requestedEpisode));
      final eligible = consistent(primary) && !unconfirmedFilm && _isLoopback(primary.server.url) &&
          (requestedEpisode == null
              ? primary.verifiedFeature || _movieTag.hasMatch(primary.bangumiTitle ?? '')
              : (best.score.isHighConfidence || localized) &&
                  _verifiedEpisode(primary, requestedEpisode));
      final attempted = {...witnesses.keys, ...scoredPool.map((e) => e.candidate)};
      // Keep at most one runner-up, subject to the same supplement checks as
      // an untried reserve. A second network fetch would waste shared quota.
      final runnerUp = eligible && _sparse(best.quality, videoDurationSeconds)
          ? bestFromPool(scoredPool.where((e) => samePool(primary, e.candidate)))
          : null;
      late final DanmuMatchFetchResult result;
      result = DanmuMatchFetchResult(
        trusted: trusted,
        promotion: original == null ? null : (original: original, durationMs: primary.durationMs),
        verifiedFeature: primary.verifiedFeature,
        typeDescription: primary.typeDescription,
        label: best.candidate.label,
        episodeId: best.candidate.episodeId,
        comments: best.comments,
        quality: best.quality,
        posterHintUrl: eligible && primary.server.url == _servers.first.url
            ? primary.posterHintUrl
            : null,
        serverUrl: best.candidate.server.url,
        serverLabel: best.candidate.server.label,
        sidecarSessionId: sessionId?.call(),
        catalogId: primary.catalogId,
        providerEpisodeNumber: primary.providerEpisodeNumber,
        bangumiId: best.candidate.bangumiId,
        bangumiTitle: best.candidate.bangumiTitle,
        // A missing callback denotes an archived/bound result. An unverified
        // automatic result must never retry through that less informed path.
        fetchSupplement: () async {
          if (!eligible || !active()) return null;
          return _supplement(
            result,
            execution: run,
            sourceId: sourceId,
            episodeNumber: requestedEpisode,
            seasonNumber: expectedSeason,
            titles: [
              if (localized) DanmuSearchTerms.cleanProviderTitle(primary.bangumiTitle!),
              ...plan.matchTitles,
            ],
            provider: primary.provider,
            aliases: primary.aliases,
            reserves: reserves.where(consistent).where(eligibleYear).toList(),
            attempted: attempted,
            runnerUp: runnerUp,
            durationSeconds: videoDurationSeconds,
          );
        },
      );
      withFeatureDuration(result, primary.durationMs);
      final ordinal = primary.providerEpisodeNumber;
      if (requestedEpisode != null &&
          ordinal != null &&
          ordinal > 0 &&
          best.score.isHighConfidence &&
          (primary.catalogId?.isNotEmpty == true || primary.bangumiId != null) &&
          trusted && editionMatches && !run.rateLimited && !partialOnly &&
          (!emptyPeer || corroborated) && !adjacent.containsKey(primary)) {
        return VerifiedSeriesMatch._(result, ordinal - requestedEpisode);
      }
      return result;
    }

    final previous = promotions[best.candidate];
    final result = resolve(best, original: previous == null ? null : resolve(previous));
    final seconds = _automatic[run]?.seconds?.call() ?? 0;
    if (result.promotion != null && seconds > 0) return recheckPromotion(result, seconds, active);
    return result;
  }

  static _RunEvidence _matchingRuns(DanmuAnimeSearchResult? first, DanmuAnimeSearchResult other,
      Map<(String, String), DanmuCatalogue> cache) {
    if (first == null || _editionKey(first.animeTitle) != _editionKey(other.animeTitle) ||
        DanmuSearchTerms.versionIdentity(first.animeTitle) !=
            DanmuSearchTerms.versionIdentity(other.animeTitle)) {
      return _RunEvidence.conflict;
    }
    Map<int, String>? titles(DanmuAnimeSearchResult hit) {
      final rows = cache[(hit.serverUrl, hit.bangumiId)]?.rows;
      if (rows == null || hit.episodeCount <= 0) return null;
      final season = DanmuSearchTerms.seasonOf(hit.animeTitle);
      final main = <DanmuEpisodeInfo>[];
      for (final ep in rows) {
        if (!DanmuSearchTerms.nonTvEpisode(ep.episodeTitle, season: season)) {
          main.add(ep);
        } else if (!DanmuSearchTerms.featureExtra(ep.episodeTitle)) {
          return null;
        }
      }
      if (main.length < 2 ||
          !DanmuSearchService.completeRun(main, hit.episodeCount, rows.length)) {
        return null;
      }
      final names = <int, String>{};
      for (final ep in main) {
        final n = ep.parsedEpisodeNumber!;
        names[n] = DanmuSearchTerms.episodeBody(ep.episodeTitle);
      }
      return names;
    }
    final a = titles(first);
    final b = titles(other);
    if (a == null || b == null || a.length != b.length) return _RunEvidence.conflict;
    var evidence = _RunEvidence.confirmed;
    for (final entry in a.entries) {
      final peer = b[entry.key];
      if (peer == null) return _RunEvidence.conflict;
      if (entry.value.isEmpty || peer.isEmpty) {
        evidence = _RunEvidence.generic;
      } else if (peer != entry.value) {
        return _RunEvidence.conflict;
      }
    }
    return evidence;
  }

  static bool _isLoopback(String url) {
    final host = Uri.tryParse(url)?.host;
    return host == 'localhost' || host == '127.0.0.1' || host == '::1';
  }

  static final _movieTag = DanmuSearchTerms.movieTag;
  static final _providerSuffix = RegExp(r'\bfrom\s+(\S+)\s*$', caseSensitive: false);
  static String _feed(String raw, String provider) {
    final name = (_providerSuffix.firstMatch(raw)?[1] ?? provider).trim().toLowerCase();
    return DanmuSearchTerms.normalizeFeed(name);
  }

  // The title key groups aliases. versionIdentity independently compares
  // raw qualifiers, so synonymous provider tags do not split an edition.
  static String _editionKey(String raw) =>
      DanmuSearchTerms.releaseKey(DanmuSearchTerms.cleanProviderTitle(raw));

  static bool _sameTvEdition(String a, String b, [Set<String> translations = const {}]) {
    final year = DanmuSearchTerms.featureYear(a);
    final other = DanmuSearchTerms.featureYear(b);
    final key = _editionKey(a);
    if (key.isEmpty || DanmuSearchTerms.versionIdentity(a) != DanmuSearchTerms.versionIdentity(b) ||
        !DanmuSearchTerms.compatibleEdition(a, b) || DanmuSearchTerms.dubbed(a) != DanmuSearchTerms.dubbed(b) ||
        (year != null && other != null && year != other)) {
      return false;
    }
    final peer = _editionKey(b);
    return key == peer || (year != null && year == other &&
        translations.contains(key) && translations.contains(peer));
  }

  static bool _verifiedEpisode(DanmuEpisodeCandidate candidate, int number) {
    final raw = candidate.bangumiTitle;
    final label = DanmuSearchTerms.episodeLabel(candidate.label, raw);
    if (DanmuSearchTerms.nonTvEpisode(label, season: DanmuSearchTerms.seasonOf(raw ?? ''))) {
      return false;
    }
    if (candidate.mappedOrdinal && candidate.episodeNumber == number) return true;
    return (DanmuSearchTerms.episodeEvidence(label).number ??
        candidate.providerEpisodeNumber) == number;
  }

  static bool _sameFeature(DanmuEpisodeCandidate a, DanmuEpisodeCandidate b) {
    final first = a.bangumiTitle ?? '';
    final second = b.bangumiTitle ?? '';
    return a.server.url == b.server.url && a.episodeId != b.episodeId &&
        _platform(a).isNotEmpty && _platform(b).isNotEmpty && _platform(a) != _platform(b) &&
        (a.verifiedFeature || _movieTag.hasMatch(first)) &&
        (b.verifiedFeature || _movieTag.hasMatch(second)) &&
        DanmuSearchTerms.featureYear(first) != null &&
        DanmuSearchTerms.sameFeature(first, second);
  }

  static bool _sameRelease(
    DanmuEpisodeCandidate first,
    DanmuEpisodeCandidate other,
    int number, [
    Set<String> translations = const {},
  ]) {
    final a = first.bangumiTitle ?? '';
    final b = other.bangumiTitle ?? '';
    final feed = _feed(a, first.provider);
    final peer = _feed(b, other.provider);
    if (first.courPeer?.episodeId == other.episodeId ||
        other.courPeer?.episodeId == first.episodeId) {
      return first.server.url == other.server.url && _sameTvEdition(a, b);
    }
    return first.server.url == other.server.url &&
        first.episodeId != other.episodeId && feed.isNotEmpty &&
        peer.isNotEmpty && feed != peer &&
        _sameTvEdition(a, b, translations) &&
        // Episode subtitles are independently translated by each feed.
        _verifiedEpisode(first, number) && _verifiedEpisode(other, number);
  }

  /// A bound/archived result already has an episode identity but no reserve list.
  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    required DanmuMatchRun execution,
    required String sourceId,
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
    DanmuSearchContext? context,
  }) async {
    final id = primary.catalogId ?? primary.bangumiId?.toString();
    if (id != null && _transport.recentlyOnlyFeed(
      primary.serverUrl,
      DanmuSearchTerms.cleanProviderTitle(primary.bangumiTitle ?? ''),
      _policy.generation,
      id,
    )) {
      return null;
    }
    final file = MediaTitleSanitizer.parseFilename(fileName);
    if ((episodeNumber == null || primary.verifiedFeature) && file.claimedYear != null &&
        file.claimedYear != DanmuSearchTerms.featureYear(
            primary.bangumiTitle ?? primary.label.split(' · ').first)) {
      return null;
    }
    final ordinals = {
      ?episodeNumber,
      if (context?.complete == true) ...[?context?.absolute, ?context?.seasonEpisode],
    };
    if (primary.verifiedFeature && ((episodeNumber ?? 1) != 1 ||
        (context?.mainEpisodeCount ?? 1) > 1 || context?.isSpecial == true)) {
      return null;
    }
    if (!primary.verifiedFeature && episodeNumber != null &&
        (!ordinals.contains(DanmuSearchTerms.episodeEvidence(
              DanmuSearchTerms.episodeLabel(primary.label, primary.bangumiTitle),
            ).number) ||
            (file.episodeNumber != null && !ordinals.contains(file.episodeNumber)))) {
      return null;
    }
    extraTitles = context?.aliases ?? extraTitles;
    final plan = DanmuSearchTerms.buildSearchPlan(fallbackTitle, fileName, extraTitles, context);
    return _supplement(
      primary,
      execution: execution,
      sourceId: sourceId,
      episodeNumber: primary.verifiedFeature ? null : context?.absolute ?? episodeNumber,
      seasonNumber: context?.season ?? file.seasonNumber ??
          seasonNumber ?? MediaTitleSanitizer.extractSeasonHint(plan.scoringQueryTitle),
      titles: plan.matchTitles,
    );
  }

  Future<DanmuMatchFetchResult?> _supplement(
    DanmuMatchFetchResult primary, {
    required String sourceId,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> titles,
    required DanmuMatchRun execution,
    String provider = '',
    List<String> aliases = const [],
    List<DanmuEpisodeCandidate> reserves = const [],
    Set<DanmuEpisodeCandidate> attempted = const {},
    _ScoredPool? runnerUp,
    int durationSeconds = 0,
  }) async {
    final server = _servers.where((s) =>
        _isLoopback(s.url) &&
        s.url == DanmuRequestPolicy.normalizeUrl(primary.serverUrl)).firstOrNull;
    final generation = _policy.generation;
    final start = _policy.clock();
    final deadline = _policy.matchDeadline < const Duration(seconds: 4)
        ? _policy.matchDeadline : const Duration(seconds: 4);
    if (server == null) return null;
    bool active() => execution.active && _policy.isCurrent(generation) &&
        !_policy.supplementLimited(server) && !_policy.rateLimited(server) &&
        _policy.clock().difference(start) < deadline;
    if (!active() || _supplemented[primary] == true) return null;
    _supplemented[primary] = true;

    final raw = primary.bangumiTitle ?? primary.label.split(' · ').first;
    final feed = _feed(raw, provider);
    final movie = episodeNumber == null;
    final title = DanmuSearchTerms.cleanProviderTitle(raw);
    final key = _editionKey(raw);
    if (feed.isEmpty || title.isEmpty || movie != (primary.verifiedFeature || _movieTag.hasMatch(raw)) ||
        (movie && !DanmuSearchTerms.featureEpisode(primary.label, catalogue: raw)) ||
        (!movie && (episodeNumber <= 0 ||
            DanmuSearchTerms.nonTvEpisode(
              DanmuSearchTerms.episodeLabel(primary.label, raw),
              season: DanmuSearchTerms.seasonOf(raw),
            ) ||
            (seasonNumber != null && DanmuSearchTerms.seasonOf(raw) != seasonNumber &&
                !DanmuSearchTerms.exactNamedSeason(raw, titles.firstOrNull ?? '', seasonNumber))))) {
      return null;
    }
    final exact = movie
        ? DanmuSearchTerms.matchesFilm(raw, titles, year: null, aliases: aliases,
            typeDescription: primary.typeDescription)
        : titles.any((t) => _editionKey(t) == key);
    if (!exact && (movie || !DanmuSearchTerms.titleBases(titles)
        .contains(DanmuSearchTerms.baseTitleOf(raw)))) {
      return null;
    }

    bool alternate(String name, String source, int? id, String type) {
      final other = _feed(name, source);
      return other.isNotEmpty && other != feed &&
          (id == null || id != primary.bangumiId) &&
          movie == (_movieTag.hasMatch(name) || DanmuSearchTerms.filmType(type)) &&
          (movie ? DanmuSearchTerms.sameFeature(raw, name) : _sameTvEdition(raw, name));
    }

    Future<T?> request<T>(Duration cap, Future<T> Function(Duration) call) async {
      if (!active()) return null;
      final outcome = await _policy.guarded(
        generation, server, _policy.remainingBudget(start, deadline, cap), call,
        run: execution,
        supplement: true,
      );
      return active() ? outcome.value : null;
    }

    final previouslyTried = attempted.where((c) => c.server.url == server.url);
    final triedEpisodes = {primary.episodeId, ...previouslyTried.map((c) => c.episodeId)};
    final triedShows = {primary.bangumiId, ...previouslyTried.map((c) => c.bangumiId)};
    bool compatible(DanmuEpisodeCandidate c) =>
        c.server.url == server.url &&
        alternate(c.bangumiTitle ?? '', c.provider, c.bangumiId, c.typeDescription) &&
        (movie
            ? c.verifiedFeature &&
                DanmuSearchTerms.featureEpisode(c.label, catalogue: c.bangumiTitle)
            : _verifiedEpisode(c, episodeNumber));
    if (runnerUp != null && compatible(runnerUp.candidate)) {
      final c = runnerUp.candidate;
      return DanmuMatchFetchResult(
        label: c.label,
        episodeId: c.episodeId,
        comments: runnerUp.comments,
        quality: runnerUp.quality,
        serverUrl: server.url,
        serverLabel: server.label,
        bangumiId: c.bangumiId,
        catalogId: c.catalogId,
        typeDescription: c.typeDescription,
        verifiedFeature: c.verifiedFeature,
        bangumiTitle: c.bangumiTitle,
      );
    }
    var candidate = reserves.where((c) =>
        !triedEpisodes.contains(c.episodeId) && compatible(c)).firstOrNull;

    // At most one new catalogue, one episode list and one comment request.
    // resolveViaSearch fans out over arbitrary catalogues and maps offsets,
    // neither of which is safe for this optional lookup.
    if (candidate == null) {
      final hits = await request(_policy.searchRequestTimeout,
          (t) => _transport.searchAnimeOn(server, title, timeout: t, generation: generation,
              cancelled: execution.cancelled));
      final hit = hits?.where((h) {
        final id = DanmuApiTransport.parseBangumiId(h.bangumiId);
        if (movie && h.typeDescription.isEmpty) {
          return id != null && !triedShows.contains(id) &&
              _feed(h.animeTitle, h.source) != feed &&
              DanmuSearchTerms.sameFeature(raw, h.animeTitle) &&
              !DanmuSearchTerms.incompatibleFilmTitle(h.animeTitle);
        }
        return id != null && !triedShows.contains(id) &&
            (movie
                ? DanmuSearchTerms.matchesFilm(h.animeTitle, [raw],
                    year: DanmuSearchTerms.featureYear(raw), typeDescription: h.typeDescription)
                : !DanmuSearchTerms.nonTv(h.animeTitle, h.typeDescription)) &&
            alternate(h.animeTitle, h.source, id, h.typeDescription);
      }).firstOrNull;
      if (hit == null) return null;
      var detail = '';
      var detailTitle = '';
      final episodes = await request(_policy.episodeRequestTimeout,
          (t) => _transport.fetchEpisodesOn(server, hit.bangumiId, timeout: t,
              onCatalogueType: (value) => detail = value,
              onCatalogueTitle: (value) => detailTitle = value,
              expectedTitle: hit.animeTitle, cancelled: execution.cancelled));
      final type = DanmuSearchTerms.filmType(detail) ? detail : hit.typeDescription;
      if (episodes == null ||
          (movie && DanmuSearchTerms.incompatibleFilmTitle(detailTitle)) || !alternate(hit.animeTitle, hit.source,
          DanmuApiTransport.parseBangumiId(hit.bangumiId), type) ||
          (movie ? DanmuSearchTerms.incompatibleFilmType(detail) ||
              !DanmuSearchTerms.matchesFilm(hit.animeTitle, [raw],
                  year: DanmuSearchTerms.featureYear(raw), typeDescription: type)
              : DanmuSearchTerms.nonTv(hit.animeTitle, detail))) { return null; }
      final ep = movie
          ? DanmuSearchService.selectFeatureEpisode(episodes,
              catalogueTitle: hit.animeTitle, matchTitles: titles,
              verifiedFilmType: true, videoDurationSeconds: durationSeconds)
          : episodes.where((ep) => ep.matchesOrdinal(episodeNumber)).singleOrNull;
      if (ep == null || triedEpisodes.contains(ep.episodeId) ||
          !DanmuSearchTerms.detailEditionAgrees(hit.animeTitle, detailTitle, movie: movie,
              searchType: hit.typeDescription, detailType: detail, episodeTitle: ep.episodeTitle) ||
          (!movie && DanmuSearchTerms.nonTvEpisode(ep.episodeTitle,
              season: DanmuSearchTerms.seasonOf(raw)))) {
        return null;
      }
      candidate = DanmuEpisodeCandidate(
        server: server,
        episodeId: ep.episodeId,
        label: '${hit.animeTitle} · ${ep.episodeTitle}',
        catalogId: hit.bangumiId,
        bangumiId: DanmuApiTransport.parseBangumiId(hit.bangumiId),
        bangumiTitle: hit.animeTitle,
        typeDescription: type,
        verifiedFeature: movie,
        providerEpisodeNumber: ep.parsedEpisodeNumber,
      );
      if (!movie && !_verifiedEpisode(candidate, episodeNumber)) return null;
    }
    final begin = _policy.clock();
    final failures = _policy.endpointBreakerSnapshot(server).consecutiveFailures;
    final comments = await request(_policy.commentRequestTimeout,
        (t) => _transport.fetchCommentsOn(server, candidate!.episodeId,
            sourceId: sourceId, timeout: t, cancelled: execution.cancelled, isCurrent: active));
    if (comments == null || comments.isEmpty || !active()) return null;
    final quality = await _measure(comments, durationSeconds,
        _policy.clock().difference(begin).inMilliseconds, failures, active);
    if (quality == null || quality.effectiveCount == 0 || !active()) return null;
    return DanmuMatchFetchResult(
      label: candidate.label,
      episodeId: candidate.episodeId,
      comments: comments,
      quality: quality,
      serverUrl: server.url,
      serverLabel: server.label,
      bangumiId: candidate.bangumiId,
      catalogId: candidate.catalogId,
      typeDescription: candidate.typeDescription,
      verifiedFeature: candidate.verifiedFeature,
      bangumiTitle: candidate.bangumiTitle,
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
      // A typed film already passed exact edition checks at discovery.
      // Keep the title comparison consistent if only the movie prefix differs.
      final sameFilmName = episodeNumber == null && cleaned.isNotEmpty &&
          (candidate.verifiedFeature || _movieTag.hasMatch(title)) &&
          DanmuSearchTerms.featureName(cleaned) ==
              DanmuSearchTerms.featureName(queryTitle);
      final score = DanmakuMatchScorer.score(
        DanmakuMatchScoreInput(
          queryTitle: queryTitle,
          candidateTitle: sameFilmName ? queryTitle : cleaned,
          queryAliases: queryAliases,
          // The film resolver verified a unique feature at ordinal 1.
          // Never credit a filename guess or an untyped single-item list.
          queryEpisode: sameFilmName && candidate.verifiedFeature
              ? 1 : episodeNumber,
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

  static bool requiresExactEpisode(String row) =>
      row.contains('特殊篇') || DanmuSearchTerms.featureExtra(row);

  Future<DanmuMatchFetchResult?> fetchSelectedExtra(DanmakuEpisodeBinding binding,
      String title, String row, int number, DanmuMatchRun run, Duration? budget) =>
      fetchEpisodeByBangumiId(
        sourceId: 'danmu_api', bangumiId: binding.catalogId!, episodeNumber: number,
        serverUrl: binding.serverUrl, bangumiTitle: title, execution: run,
        deadlineOverride: budget, exact: (id: binding.episodeId, row: row),
      );

  Future<DanmuMatchFetchResult?> fetchEpisodeByBangumiId({
    ({int id, String row})? exact,
    required String sourceId,
    required Object bangumiId,
    int? labelOffset,
    String typeDescription = '',
    int videoDurationSeconds = 0,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
    DanmuMatchRun? execution,
  }) async {
    if (_servers.isEmpty || episodeNumber <= 0) return null;
    var catalog = bangumiId.toString().trim();
    if (catalog.isEmpty && (bangumiTitle ?? '').trim().isEmpty) return null;
    final run = execution ?? DanmuMatchRun();
    videoDurationSeconds = _automatic[run]?.seconds?.call() ?? videoDurationSeconds;
    final title = (bangumiTitle ?? '').trim();
    var movie = _movieTag.hasMatch(title) || MediaTitleSanitizer.hasMovieHint(title) ||
        DanmuSearchTerms.filmType(typeDescription);

    if ((DanmuSearchTerms.special.hasMatch(title) &&
            (exact == null || !DanmuSearchTerms.specialToken.hasMatch(title))) ||
        (movie && (episodeNumber != 1 || DanmuSearchTerms.incompatibleFilmTitle(title)))) {
      return null;
    }
    final generation = _policy.generation;
    final target = DanmuRequestPolicy.resolve(_servers, serverUrl);
    if (target == null) return null;
    final effectiveDeadline = deadlineOverride ?? _policy.matchDeadline;
    final startedAt = _policy.clock();

    var searchType = typeDescription;
    var detailTitle = '';
    Future<List<DanmuEpisodeInfo>> lookup() async {
      if (!DanmakuSeriesBinding.validCatalogId(catalog)) return const [];
      final response = await _policy.guarded(
        generation, target,
        _policy.remainingBudget(startedAt, effectiveDeadline, _policy.episodeRequestTimeout),
        (timeout) => _transport.fetchEpisodesOn(target, catalog, timeout: timeout,
            expectedTitle: title, cancelled: run.cancelled,
            onCatalogueTitle: (value) => detailTitle = value,
            onCatalogueType: (type) {
              typeDescription = type;
              movie = movie || DanmuSearchTerms.filmType(type);
            }),
        run: run,
      );
      if (response.errorCode == 'http_429') run.rateLimited = true;
      return response.value ?? const [];
    }

    final relocationYears = <int>{};
    var episodes = await lookup();
    // The catalogue may only exist after this instance has searched the show.
    // Never broaden a calibrated choice to a different feed, edition or year.
    final name = DanmuSearchTerms.cleanProviderTitle(title);
    if (episodes.isEmpty && exact == null && name.isNotEmpty && run.active && !run.rateLimited &&
        run.failureCode != 'tls_failed') {
      var incomplete = false;
      final found = await _policy.guarded(
        generation, target,
        _policy.remainingBudget(startedAt, effectiveDeadline, _policy.searchRequestTimeout),
        (timeout) => _transport.searchAnimeOn(target, name, timeout: timeout,
            relocation: (catalog: catalog, automatic: _automatic[run] != null),
            onPartial: (_) => incomplete = true,
            onSourceLimited: () { if (run.active && _policy.isCurrent(generation)) run.rateLimited = true; },
            generation: generation, cancelled: run.cancelled),
        run: run, incomplete: () => incomplete,
      );
      final matches = (found.value ?? const <DanmuAnimeSearchResult>[]).where((hit) =>
          DanmuSearchTerms.detailEditionAgrees(title, hit.animeTitle,
              detailType: hit.typeDescription, movie: movie) &&
          DanmuSearchTerms.sameCatalogue(title, hit.animeTitle,
              source: hit.source, requireEvidence: true) &&
          (movie || DanmuSearchTerms.filmType(hit.typeDescription)
              ? DanmuSearchTerms.matchesFilm(hit.animeTitle, [title],
                  year: DanmuSearchTerms.featureYear(title), typeDescription: hit.typeDescription)
              : !DanmuSearchTerms.nonTv(hit.animeTitle, hit.typeDescription)));
      final ids = matches.map((hit) => hit.bangumiId).toSet();
      if (ids.length != 1 || !run.active || run.rateLimited) return null;
      relocationYears.addAll(matches.map((hit) =>
          DanmuSearchTerms.featureYear(hit.animeTitle)).nonNulls);
      catalog = ids.single;
      detailTitle = '';
      searchType = typeDescription = matches.first.typeDescription;
      movie = movie || DanmuSearchTerms.filmType(typeDescription);
      episodes = await lookup();
    }
    if (!run.active || episodes.isEmpty) return null;

    final context = _automatic[run]?.context;
    if (context != null) {
      final names = [context.title, context.originalTitle, ...context.aliases]
          .where((t) => t.trim().isNotEmpty);
      if (names.isNotEmpty && !names.any((t) => DanmuSearchTerms.sameQualifiers(t, title))) {
        return null;
      }
    }
    relocationYears.addAll({
      ?context?.year, ?DanmuSearchTerms.featureYear(title), ?DanmuSearchTerms.featureYear(detailTitle),
    });
    if (relocationYears.length > 1) return null;
    final requiredFeature = _automatic[run]?.feature;
    if (requiredFeature != null && requiredFeature != movie) return null;
    if (movie && (DanmuSearchTerms.incompatibleFilmTitle(detailTitle) ||
        episodeNumber != 1 || (labelOffset ?? 0) != 0 ||
        DanmuSearchTerms.incompatibleFilmTitle(title) ||
        DanmuSearchTerms.incompatibleFilmType(typeDescription))) {
      return null;
    }
    final DanmuEpisodeInfo? matchedEpisode;
    if (exact != null) {
      if (movie || _automatic[run] != null) return null;
      matchedEpisode = episodes.where((ep) => ep.episodeId == exact.id).singleOrNull;
      if (matchedEpisode?.episodeTitle != exact.row || matchedEpisode?.parsedEpisodeNumber != episodeNumber) {
        return null;
      }
    } else if (movie) {
      matchedEpisode = DanmuSearchService.selectFeatureEpisode(episodes,
        catalogueTitle: title, matchTitles: [name], verifiedFilmType: true,
        videoDurationSeconds: videoDurationSeconds,
      );
    } else {
      matchedEpisode = episodes.where((ep) {
        final ordinalMatches = labelOffset == null
            ? ep.matchesOrdinal(episodeNumber)
            : ep.parsedEpisodeNumber == episodeNumber &&
                ep.labelledNumber == episodeNumber + labelOffset;
        return ordinalMatches && !DanmuSearchTerms.nonTvEpisode(
            ep.episodeTitle, season: DanmuSearchTerms.seasonOf(title));
      }).singleOrNull;
    }
    if (matchedEpisode == null ||
        !DanmuSearchTerms.detailEditionAgrees(title, detailTitle, movie: movie,
            searchType: searchType, detailType: typeDescription, selectedExtra: exact?.row,
            episodeTitle: exact == null ? matchedEpisode.episodeTitle : '')) {
      return null;
    }

    final commentsBudget = _policy.remainingBudget(
      startedAt,
      effectiveDeadline,
      _policy.commentRequestTimeout,
    );
    if (commentsBudget <= Duration.zero || !_policy.isCurrent(generation)) return null;
    final comments = await fetchCommentsByEpisodeId(
      matchedEpisode.episodeId,
      sourceId: sourceId,
      server: target.url,
      execution: run,
      timeoutOverride: commentsBudget,
    );
    if (!run.active || comments.isEmpty || !_policy.isCurrent(generation)) return null;

    final label = title.isEmpty
        ? matchedEpisode.episodeTitle
        : '$title · ${matchedEpisode.episodeTitle}';
    return withFeatureDuration(DanmuMatchFetchResult(
      trusted: true,
      label: label,
      episodeId: matchedEpisode.episodeId,
      comments: comments,
      serverUrl: target.url,
      serverLabel: target.label,
      sidecarSessionId: sessionId?.call(),
      catalogId: catalog,
      typeDescription: typeDescription,
      verifiedFeature: movie,
      providerEpisodeNumber: episodeNumber,
      bangumiId: int.tryParse(catalog),
      bangumiTitle: title.isEmpty ? null : title,
    ), matchedEpisode.durationMs);
  }

  Future<List<DanmuEpisodeCandidate>> _matchAcrossServers({
    required DanmuMatchRun run,
    required List<DanmuServer> targets,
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
      targets.map((server) {
        final budget = _policy.remainingBudget(
          startedAt,
          deadline,
          _policy.matchRequestTimeout,
        );
        return _policy.guarded(
          generation,
          server,
          budget,
          (timeout) => _transport.matchOnServer(server, body, timeout: timeout,
              cancelled: run.cancelled),
          run: run,
        );
      }),
    );

    final out = <DanmuEpisodeCandidate>[];
    for (var i = 0; i < targets.length; i++) {
      if (outcomes[i].errorCode == 'http_429') run.rateLimited = true;
      final server = targets[i];
      for (final match in outcomes[i].value ?? const <DanmuServerMatch>[]) {
        final evidence = DanmuSearchTerms.episodeEvidence(match.episodeTitle);
        if (evidence.conflict) continue;
        final label = match.animeTitle.isEmpty
            ? (match.episodeTitle.isEmpty ? 'danmu_api' : match.episodeTitle)
            : (match.episodeTitle.isEmpty
                ? match.animeTitle
                : '${match.animeTitle} · ${match.episodeTitle}');
        out.add(
          DanmuEpisodeCandidate(
            server: server,
            episodeId: match.episodeId,
            label: label,
            catalogId: match.catalogId,
            bangumiId: match.bangumiId,
            posterHintUrl: match.posterHintUrl,
            bangumiTitle:
                match.animeTitle.isEmpty ? null : match.animeTitle,
            episodeNumber: evidence.number,
            durationMs: match.durationMs,
            hasHashMatch: match.hasHashMatch && fileHash16Mb != null &&
                RegExp(r'^[a-fA-F0-9]{32}$').hasMatch(fileHash16Mb) &&
                fileHash16Mb != '00000000000000000000000000000000',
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
    DanmuMatchRun? execution,
  }) async {
    if (_servers.isEmpty) return const <DanmakuComment>[];
    final run = execution ?? DanmuMatchRun();
    final target = DanmuRequestPolicy.resolve(_servers, server);
    if (target == null) return const [];
    final budget = _policy.commentBudget(timeoutOverride);
    final generation = _policy.generation;
    final outcome = await _policy.guarded(
      generation,
      target,
      budget,
      (timeout) => _transport.fetchCommentsOn(
        target,
        episodeId,
        sourceId: sourceId,
        isCurrent: () => run.active && _policy.isCurrent(generation),
        cancelled: run.cancelled,
        timeout: timeout,
      ),
      // The automatic binding path supplies its remaining session budget.
      run: run,
      explicitRetry: timeoutOverride == null,
    );
    if (outcome.errorCode == 'http_429') {
      run.rateLimited = true;
    }
    return run.active ? outcome.value ?? const <DanmakuComment>[] : const <DanmakuComment>[];
  }
}
