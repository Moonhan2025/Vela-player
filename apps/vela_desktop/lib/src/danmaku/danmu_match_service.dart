import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_service.dart';
import 'danmu_search_terms.dart';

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
        bangumiId: pool.bangumiId,
        bangumiTitle: pool.bangumiTitle,
        quality: pool.quality,
        posterHintUrl: pool.posterHintUrl,
        fetchSupplement: pool.fetchSupplement,
      );
  final int offset;
}

class DanmuMatchService {
  DanmuMatchService(this._servers, this._transport, this._policy, this._search,
      {this.preferDandan});

  final Future<bool> Function()? preferDandan;

  final List<DanmuServer> _servers;
  final DanmuApiTransport _transport;
  final DanmuRequestPolicy _policy;
  final DanmuSearchService _search;
  int _attempt = 0;
  bool _rateLimited = false;
  DateTime? _supplementBlockedUntil;
  final _supplemented = Expando<bool>();
  bool get lastCommentRateLimited => _rateLimited;

  int _beginAttempt() {
    _rateLimited = false;
    return ++_attempt;
  }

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

  // Only break identity-score ties. Both coverage and clean ratio can at
  // most halve a pool's contribution; health and latency settle close calls.
  static double _utility(DanmuPoolQuality q) {
    if (q.rawCount == 0) return 0;
    final clean = q.effectiveCount / q.rawCount;
    final breadth = q.coverage ?? 1.0;
    return q.effectiveCount * (1 + breadth) * (1 + clean) /
        (1 + q.priorFailures.clamp(0, 3) * 0.05 + (q.latencyMs ~/ 250).clamp(0, 10) * 0.01);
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
    Duration? deadlineOverride,
  }) async {
    if (_servers.isEmpty) return null;
    final attempt = _beginAttempt();
    final generation = _policy.generation;
    bool active() => attempt == _attempt && _policy.isCurrent(generation);
    final cache = <(String, String), List<DanmuEpisodeInfo>>{};
    final priorFailures = {
      for (final server in _servers)
        server.url: _policy.endpointBreakerSnapshot(server).consecutiveFailures,
    };
    var probes = 0;
    // Freeze one small endpoint set across tiers and the filename fallback.
    // Manual searches and explicit bindings keep all configured endpoints.
    final targets = _servers.where((s) => !_policy.rateLimited(s)).take(4).toList();
    bool exhausted() => targets.every(_policy.rateLimited);
    if (exhausted()) {
      _rateLimited = true;
      return null;
    }

    // One wall-clock budget covers search, hash fallback and the comment fetch
    // so a wedged proxy can never stack the old 15 s + 10 s + 20 s worst case.
    final effectiveDeadline = deadlineOverride ?? _policy.matchDeadline;
    final effectiveDiscoveryDeadline =
        DanmuRequestPolicy.discoveryDeadline(effectiveDeadline);
    final startedAt = _policy.clock();
    final title = (fallbackTitle ?? '').trim();
    final plan = DanmuSearchTerms.buildSearchPlan(title, fileName, extraTitles);
    final file = MediaTitleSanitizer.parseFilename(fileName);
    final context = extraTitles is DanmuSearchContext ? extraTitles : null;
    final requestedYear = context?.year ?? file.claimedYear;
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
          timeout: timeout,
        ),
      );
      if (!active()) return null;
      _rateLimited = response.errorCode == 'http_429';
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
    if (context?.nonMain == true &&
        !file.isMovieHint &&
        !MediaTitleSanitizer.hasMovieHint(title)) {
      return null;
    }
    final expectedSeason =
        context?.season ??
        file.seasonNumber ??
        fallbackSeasonNumber ??
        MediaTitleSanitizer.extractSeasonHint(plan.scoringQueryTitle);
    final explicitMovie =
        file.isMovieHint || MediaTitleSanitizer.hasMovieHint(title);
    final fileNumber = context?.seasonEpisode ?? file.episodeNumber;
    fallbackEpisodeNumber = context?.absolute ?? context?.seasonEpisode ?? fallbackEpisodeNumber;
    if (explicitMovie &&
        (file.seasonNumber != null || (fileNumber ?? 1) != 1 ||
            (fallbackEpisodeNumber ?? 1) != 1)) {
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
      if (requestedYear != null) return;
      final year = DanmuSearchTerms.featureYear(raw);
      if (year == null) return;
      final key = DanmuSearchTerms.releaseKey(raw);
      if (key.isNotEmpty) (releaseYears[key] ??= {}).add(year);
    }
    bool ambiguous(DanmuEpisodeCandidate candidate) {
      final key = DanmuSearchTerms.releaseKey(candidate.bangumiTitle ?? '');
      return (releaseYears[key]?.length ?? 0) > 1;
    }
    final seenEpisodeKeys = <String>{};
    final reserves = <DanmuEpisodeCandidate>[];
    final confidence = <DanmuEpisodeCandidate, double>{};
    final scoredPool =
        <
          ({
            DanmuEpisodeCandidate candidate,
            List<DanmakuComment> comments,
            DanmakuMatchScore score,
            DanmuPoolQuality quality,
          })
        >[];
    var discoveredAnyCandidate = false;
    var ambiguousRelease = false;

    Future<void> evaluateBatch(List<DanmuEpisodeCandidate> batch) async {
      if (batch.isEmpty || !active()) return;
      discoveredAnyCandidate = true;
      final uniqueBatch = <DanmuEpisodeCandidate>[];
      for (final candidate in batch) {
        observeRelease(candidate.bangumiTitle ?? '');
        final year = DanmuSearchTerms.featureYear(candidate.bangumiTitle ?? '');
        if (requestedYear != null && year != null && requestedYear != year) {
          continue;
        }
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
            episodeNumber: requestedEpisode,
            durationSeconds: videoDurationSeconds,
          ),
      };
      confidence.addAll(scores.map((c, s) => MapEntry(c, s.totalScore)));
      // When a remake shares an alias with the original, prefer the
      // canonical name over an alias-only match at the same score.
      bool primaryMatch(DanmuEpisodeCandidate candidate) =>
          title.isNotEmpty &&
          DanmuSearchTerms.cleanProviderTitle(candidate.bangumiTitle ?? '').toLowerCase() ==
              title.toLowerCase();
      final ranked = uniqueBatch.indexed.toList()
        ..sort((a, b) {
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
      final commentTimeouts = <String>{};
      reserves.addAll(ranked.map((entry) => entry.$2));
      // Keep independent servers parallel. A local aggregator shares a
      // comment quota across its catalogues, so try ranked alternatives
      // only after a miss instead of consuming several slots per episode.
      final groups = <String, List<DanmuEpisodeCandidate>>{};
      for (final (index, candidate) in ranked.take(6)) {
        final url = candidate.server.url;
        final local = _isLoopback(url);
        (groups[local ? url : '$url#$index'] ??= []).add(candidate);
      }
      await Future.wait(groups.values.map((group) async {
        // Reorder only a demonstrated tie within this local quota group.
        // Do not alter endpoint order or move a different edition ahead.
        final prefer = _isLoopback(group.first.server.url) &&
            (group.length > 1 || group.first.courPeer != null) &&
            (await preferDandan?.call() ?? false);
        if (prefer && group.length > 1) {
          final first = group.first;
          final index = group.indexWhere((c) =>
              _feed(c.bangumiTitle ?? '', c.provider) == 'dandan' &&
              scores[c]!.totalScore == scores[first]!.totalScore &&
              (requestedEpisode == null
                  ? _sameFeature(first, c)
                  : _sameRelease(first, c, requestedEpisode)));
          if (index > 0) group.insert(0, group.removeAt(index));
        }
        final peer = group.first.courPeer;
        if (prefer && peer != null && _isLoopback(peer.server.url)) {
          // A verified prior run may already have contributed the local
          // episode. Move that scored object rather than dispatching twice.
          final existing = group.indexWhere((c) =>
              c.server.url == peer.server.url && c.episodeId == peer.episodeId &&
              c.bangumiId == peer.bangumiId && c.label == peer.label);
          final key = '${peer.server.url}|${peer.episodeId}';
          if (existing > 0) {
            if (scores[group[existing]]!.totalScore == scores[group.first]!.totalScore) {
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
            if (score.totalScore == scores[group.first]!.totalScore) {
              scores[peer] = score;
              seenEpisodeKeys.add(key);
              group.insert(0, peer);
            }
          }
        }
        for (final candidate in group) {
          if (!active() || probes >= 6) return;
          final budget = _policy.remainingBudget(
            startedAt,
            effectiveDeadline,
            _policy.commentRequestTimeout,
          );
          if (budget <= Duration.zero) return;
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
              timeout: timeout,
            ),
            timedOutEndpoints: commentTimeouts,
          );
          if (attempt == _attempt && outcome.errorCode == 'http_429') {
            _rateLimited = true;
            _coolDownSupplement(candidate.server);
          }
          if (!active()) return;
          final comments = outcome.value ?? const <DanmakuComment>[];
          final quality = await _measure(
            comments, videoDurationSeconds,
            _policy.clock().difference(begin).inMilliseconds,
            priorFailures[candidate.server.url] ?? 0, active,
          );
          if (quality == null || !active()) return;
          scoredPool.add((
            candidate: candidate,
            comments: comments,
            score: scores[candidate]!,
            quality: quality,
          ));
          if (outcome.errorCode == 'http_429' || quality.effectiveCount > 0) {
            break;
          }
        }
      }));
    }

    ({
      DanmuEpisodeCandidate candidate,
      List<DanmakuComment> comments,
      DanmakuMatchScore score,
      DanmuPoolQuality quality,
    })? bestFromPool() {
      ({
        DanmuEpisodeCandidate candidate,
        List<DanmakuComment> comments,
        DanmakuMatchScore score,
        DanmuPoolQuality quality,
      })? best;
      for (final entry in scoredPool) {
        if (entry.quality.effectiveCount == 0) continue;
        if (best == null) {
          best = entry;
          continue;
        }
        final cmp = entry.score.totalScore.compareTo(best.score.totalScore);
        if (cmp > 0 ||
            (cmp == 0 && _utility(entry.quality) > _utility(best.quality))) {
          best = entry;
        }
      }
      return best;
    }

    if (requestedEpisode != null) {
      // Episode-number-verified candidates (absolute or season-mapped) are the
      // only trustworthy pool for TV episodes: server-side hash/filename
      // "matches" can point at a neighbouring episode (e.g. dandanplay episode
      // 4 vs the correct season-2 episode 6 for absolute 20).
      if (plan.tier1.isNotEmpty) {
        final tier1Candidates = await _search.resolveViaSearch(
          targets: targets,
          episodeCache: cache,
          isActive: active,
          generation: generation,
          titles: plan.tier1,
          matchTitles: plan.matchTitles,
          expectedSeason: expectedSeason,
          requestedYear: requestedYear,
          observeRelease: observeRelease,
          context: context,
          requiredLocalOrdinal: localOrdinal,
          episodeNumber: requestedEpisode,
          startedAt: startedAt,
          deadline: effectiveDiscoveryDeadline,
          episodeDeadline: effectiveDeadline,
        );
        await evaluateBatch(tier1Candidates);
        if (ambiguousRelease) return null;
      }

      var currentBest = bestFromPool();
      if ((currentBest == null || !currentBest.score.isHighConfidence) &&
          active()) {
        // Legacy filename-only callers retain the original four-request cap.
        // The session supplies structured evidence for two further lookups.
        final fallback = context == null
            ? plan.tier2.take(4 - plan.tier1.length)
            : plan.tier2;
        for (final fallbackKeyword in fallback) {
          if (!active() || exhausted() || probes >= 6) break;
          final budget = _policy.remainingBudget(
            startedAt,
            effectiveDiscoveryDeadline,
            _policy.searchRequestTimeout,
          );
          if (budget <= Duration.zero) break;
          final tier2Candidates = await _search.resolveViaSearch(
            targets: targets,
            episodeCache: cache,
            isActive: active,
            generation: generation,
            titles: <String>[fallbackKeyword],
            matchTitles: plan.matchTitles,
            expectedSeason: expectedSeason,
            requestedYear: requestedYear,
            observeRelease: observeRelease,
            context: context,
            requiredLocalOrdinal: localOrdinal,
            episodeNumber: requestedEpisode,
            startedAt: startedAt,
            deadline: effectiveDiscoveryDeadline,
            episodeDeadline: effectiveDeadline,
          );
          await evaluateBatch(tier2Candidates);
          if (ambiguousRelease) return null;
          currentBest = bestFromPool();
          if (currentBest != null && currentBest.score.isHighConfidence) {
            break;
          }
        }
      }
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
      final movie = requestedEpisode == null &&
          (movieHint || (title.isNotEmpty && extraTitles.isNotEmpty));
      final filmTitles = [
        DanmuSearchTerms.preferredTitle(title, fileName, extraTitles),
        title,
        ...extraTitles,
        file.cleanSeriesTitle,
      ];
      final discovery = await Future.wait([
        _matchAcrossServers(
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
          targets: targets,
          episodeCache: cache,
          isActive: active,
          generation: generation,
          titles: plan.tier1,
          matchTitles: filmTitles,
          singleMovie: true,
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
          return (candidate.episodeNumber == null || candidate.episodeNumber == 1) &&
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
      if (attempt == _attempt && _servers.any(_policy.rateLimited)) {
        _rateLimited = true;
      }
      return null;
    }
    if (attempt == _attempt) _rateLimited = false;
    final primary = best.candidate;
    final unique = confidence.entries.every((entry) =>
        identical(entry.key, primary) || entry.value < best.score.totalScore - 0.03);
    final trusted = unique && (best.score.isHighConfidence || primary.hasHashMatch);
    final localized = primary.confirmedLocalized && requestedEpisode != null &&
        reserves.any((other) => other.confirmedLocalized &&
            _sameRelease(primary, other, requestedEpisode));
    final eligible = _isLoopback(primary.server.url) &&
        (requestedEpisode == null
            ? _movieTag.hasMatch(primary.bangumiTitle ?? '')
            : (best.score.isHighConfidence || localized) &&
                _verifiedEpisode(primary, requestedEpisode));
    final attempted = scoredPool.map((e) => e.candidate).toSet();
    late final DanmuMatchFetchResult result;
    result = DanmuMatchFetchResult(
      trusted: trusted,
      label: best.candidate.label,
      episodeId: best.candidate.episodeId,
      comments: best.comments,
      quality: best.quality,
      posterHintUrl: eligible && primary.server.url == _servers.first.url
          ? primary.posterHintUrl
          : null,
      serverUrl: best.candidate.server.url,
      serverLabel: best.candidate.server.label,
      bangumiId: best.candidate.bangumiId,
      bangumiTitle: best.candidate.bangumiTitle,
      // A missing callback denotes an archived/bound result. An unverified
      // automatic result must never retry through that less informed path.
      fetchSupplement: () async {
        if (!eligible || attempt != _attempt || !_policy.isCurrent(generation)) return null;
        return _supplement(
          result,
          sourceId: sourceId,
          episodeNumber: requestedEpisode,
          seasonNumber: expectedSeason,
          titles: [
            if (localized) DanmuSearchTerms.cleanProviderTitle(primary.bangumiTitle!),
            ...plan.matchTitles,
          ],
          provider: primary.provider,
          aliases: primary.aliases,
          reserves: reserves,
          attempted: attempted,
          durationSeconds: videoDurationSeconds,
        );
      },
    );
    final ordinal = primary.providerEpisodeNumber;
    if (requestedEpisode != null &&
        ordinal != null &&
        ordinal > 0 &&
        best.score.isHighConfidence &&
        primary.bangumiId != null &&
        unique) {
      return VerifiedSeriesMatch._(result, ordinal - requestedEpisode);
    }
    return result;
  }

  static bool _isLoopback(String url) {
    final host = Uri.tryParse(url)?.host;
    return host == 'localhost' || host == '127.0.0.1' || host == '::1';
  }

  void _coolDownSupplement(DanmuServer server) {
    if (_isLoopback(server.url)) {
      _supplementBlockedUntil = _policy.clock().add(_policy.circuitCooldown);
    }
  }

  static final _movieTag = DanmuSearchTerms.movieTag;
  static final _providerSuffix = RegExp(r'\bfrom\s+(\S+)$', caseSensitive: false);
  static final _catalogTag = RegExp(r'【(?:TV动画|动画|日番|动漫|番剧|剧场版|电影|WEB|网络放送)】$');
  static final _year = RegExp(r'[（(](?:19|20)\d\d[）)]$');

  static String _feed(String raw, String provider) =>
      (_providerSuffix.firstMatch(raw)?[1] ?? provider).trim().toLowerCase();

  static String _release(String name) => name
      .replaceFirst(_providerSuffix, '')
      .trim()
      .replaceFirst(RegExp(r'【网络放送】$'), '【WEB】');

  // Preserve version markers, parts, subtitles and release years. The generic
  // search cleaner deliberately drops parenthetical qualifiers for discovery.
  static String _editionKey(String raw) => raw
      .replaceFirst(_providerSuffix, '')
      .trim()
      .replaceFirst(_catalogTag, '')
      .replaceAll(RegExp(r'\s+'), '')
      .toLowerCase();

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

  static bool _compatibleSubtitle(String first, String second) {
    String subtitle(String label) => label.split(' · ').last
        .replaceFirst(RegExp(r'^【[^】]+】\s*'), '')
        .replaceFirst(RegExp(r'^第\s*\d+\s*[话話集]\s*'), '').trim();
    final a = subtitle(first);
    final b = subtitle(second);
    return a.isEmpty || b.isEmpty || DanmuSearchTerms.sameFullTitle(a, b);
  }

  static bool _sameFeature(DanmuEpisodeCandidate a, DanmuEpisodeCandidate b) {
    final first = a.bangumiTitle ?? '';
    final second = b.bangumiTitle ?? '';
    return a.server.url == b.server.url && a.episodeId != b.episodeId &&
        _movieTag.hasMatch(first) && _movieTag.hasMatch(second) &&
        DanmuSearchTerms.featureYear(first) != null &&
        DanmuSearchTerms.sameFeature(first, second);
  }

  static bool _sameRelease(
    DanmuEpisodeCandidate first,
    DanmuEpisodeCandidate other,
    int number,
  ) {
    final a = first.bangumiTitle ?? '';
    final b = other.bangumiTitle ?? '';
    final feed = _feed(a, first.provider);
    final peer = _feed(b, other.provider);
    String episode(DanmuEpisodeCandidate c) => c.label.split(' · ').last
        .replaceFirst(RegExp(r'^【[^】]+】\s*'), '').trim();
    return first.server.url == other.server.url &&
        first.episodeId != other.episodeId && feed.isNotEmpty &&
        peer.isNotEmpty && feed != peer &&
        _year.hasMatch(_editionKey(a)) &&
        _release(a) == _release(b) &&
        _verifiedEpisode(first, number) && _verifiedEpisode(other, number) &&
        episode(first) == episode(other);
  }

  /// A bound/archived result already has an episode identity but no reserve list.
  Future<DanmuMatchFetchResult?> fetchSupplementFor(
    DanmuMatchFetchResult primary, {
    required String sourceId,
    required String fileName,
    required String fallbackTitle,
    required int? episodeNumber,
    required int? seasonNumber,
    required List<String> extraTitles,
  }) async {
    final file = MediaTitleSanitizer.parseFilename(fileName);
    if (episodeNumber == null && file.claimedYear != null &&
        file.claimedYear != DanmuSearchTerms.featureYear(
            primary.bangumiTitle ?? primary.label.split(' · ').first)) {
      return null;
    }
    final context = extraTitles is DanmuSearchContext ? extraTitles : null;
    final ordinals = {
      ?episodeNumber,
      if (context?.complete == true) ...[?context?.absolute, ?context?.seasonEpisode],
    };
    if (episodeNumber != null &&
        (!ordinals.contains(DanmuSearchTerms.episodeEvidence(
              DanmuSearchTerms.episodeLabel(primary.label, primary.bangumiTitle),
            ).number) ||
            (file.episodeNumber != null && !ordinals.contains(file.episodeNumber)))) {
      return null;
    }
    final plan = DanmuSearchTerms.buildSearchPlan(fallbackTitle, fileName, extraTitles);
    return _supplement(
      primary,
      sourceId: sourceId,
      episodeNumber: context?.absolute ?? episodeNumber,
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
    String provider = '',
    List<String> aliases = const [],
    List<DanmuEpisodeCandidate> reserves = const [],
    Set<DanmuEpisodeCandidate> attempted = const {},
    int durationSeconds = 0,
  }) async {
    final server = _servers.where((s) =>
        _isLoopback(s.url) &&
        s.url == DanmuRequestPolicy.normalizeUrl(primary.serverUrl)).firstOrNull;
    final generation = _policy.generation;
    final attempt = _attempt;
    final start = _policy.clock();
    final deadline = _policy.matchDeadline < const Duration(seconds: 4)
        ? _policy.matchDeadline : const Duration(seconds: 4);
    bool active() => attempt == _attempt && _policy.isCurrent(generation) &&
        !(_supplementBlockedUntil?.isAfter(_policy.clock()) ?? false) &&
        _policy.clock().difference(start) < deadline;
    if (server == null || !active() || _supplemented[primary] == true) return null;
    _supplemented[primary] = true;

    final raw = primary.bangumiTitle ?? primary.label.split(' · ').first;
    final feed = _feed(raw, provider);
    final movie = episodeNumber == null;
    final title = DanmuSearchTerms.cleanProviderTitle(raw);
    final key = _editionKey(raw);
    if (feed.isEmpty || title.isEmpty || movie != _movieTag.hasMatch(raw) ||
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
        ? DanmuSearchTerms.matchesFilm(raw, titles, year: null, aliases: aliases)
        : titles.any((t) => _editionKey(t) == key.replaceFirst(_year, ''));
    if (!exact && (movie || !DanmuSearchTerms.titleBases(titles)
        .contains(DanmuSearchTerms.baseTitleOf(raw)))) {
      return null;
    }

    bool alternate(String name, String source, int? id) {
      final other = _feed(name, source);
      return other.isNotEmpty && other != feed &&
          (id == null || id != primary.bangumiId) &&
          _release(name).endsWith('【WEB】') == _release(raw).endsWith('【WEB】') &&
          movie == _movieTag.hasMatch(name) &&
          (movie ? DanmuSearchTerms.sameFeature(raw, name) : _editionKey(name) == key);
    }

    Future<T?> request<T>(Duration cap, Future<T> Function(Duration) call) async {
      if (!active()) return null;
      final outcome = await _policy.guarded(
        generation, server, _policy.remainingBudget(start, deadline, cap), call,
        supplement: true,
      );
      if (outcome.errorCode == 'http_429') _coolDownSupplement(server);
      return active() ? outcome.value : null;
    }

    final previouslyTried = attempted.where((c) => c.server.url == server.url);
    final triedEpisodes = {primary.episodeId, ...previouslyTried.map((c) => c.episodeId)};
    final triedShows = {primary.bangumiId, ...previouslyTried.map((c) => c.bangumiId)};
    var candidate = reserves.where((c) =>
        c.server.url == server.url && !triedEpisodes.contains(c.episodeId) &&
        alternate(c.bangumiTitle ?? '', c.provider, c.bangumiId) &&
        (movie
            ? c.providerEpisodeNumber == 1 &&
                DanmuSearchTerms.featureEpisode(c.label, catalogue: c.bangumiTitle)
            : _verifiedEpisode(c, episodeNumber) &&
                _compatibleSubtitle(primary.label, c.label))).firstOrNull;

    // At most one new catalogue, one episode list and one comment request.
    // resolveViaSearch fans out over arbitrary catalogues and maps offsets,
    // neither of which is safe for this optional lookup.
    if (candidate == null) {
      final hits = await request(_policy.searchRequestTimeout,
          (t) => _transport.searchAnimeOn(server, title, timeout: t));
      final hit = hits?.where((h) {
        final id = DanmuApiTransport.parseBangumiId(h.bangumiId);
        return id != null && !triedShows.contains(id) &&
            (movie
                ? !DanmuSearchTerms.incompatibleFilmType(h.typeDescription) &&
                    !DanmuSearchTerms.special.hasMatch(h.animeTitle)
                : !DanmuSearchTerms.nonTv(h.animeTitle, h.typeDescription)) &&
            alternate(h.animeTitle, h.source, id);
      }).firstOrNull;
      if (hit == null) return null;
      final episodes = await request(_policy.episodeRequestTimeout,
          (t) => _transport.fetchEpisodesOn(server, hit.bangumiId, timeout: t));
      if (episodes == null || (movie && episodes.length != 1)) return null;
      final matches = episodes.where((ep) => movie ||
          ep.matchesOrdinal(episodeNumber)).toList();
      if (matches.length != 1 || triedEpisodes.contains(matches.single.episodeId)) return null;
      final ep = matches.single;
      if (movie
          ? !ep.matchesOrdinal(1) || !DanmuSearchTerms.featureEpisode(ep.episodeTitle)
          : DanmuSearchTerms.nonTvEpisode(ep.episodeTitle,
                season: DanmuSearchTerms.seasonOf(raw)) ||
              !_compatibleSubtitle(primary.label, ep.episodeTitle)) {
        return null;
      }
      candidate = DanmuEpisodeCandidate(
        server: server,
        episodeId: ep.episodeId,
        label: '${hit.animeTitle} · ${ep.episodeTitle}',
        bangumiId: DanmuApiTransport.parseBangumiId(hit.bangumiId),
        bangumiTitle: hit.animeTitle,
        providerEpisodeNumber: ep.parsedEpisodeNumber,
      );
      if (!movie && !_verifiedEpisode(candidate, episodeNumber)) return null;
    }
    final begin = _policy.clock();
    final failures = _policy.endpointBreakerSnapshot(server).consecutiveFailures;
    final comments = await request(_policy.commentRequestTimeout,
        (t) => _transport.fetchCommentsOn(server, candidate!.episodeId,
            sourceId: sourceId, timeout: t));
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
          _movieTag.hasMatch(title) &&
          DanmuSearchTerms.featureName(cleaned) ==
              DanmuSearchTerms.featureName(queryTitle);
      final score = DanmakuMatchScorer.score(
        DanmakuMatchScoreInput(
          queryTitle: queryTitle,
          candidateTitle: sameFilmName ? queryTitle : cleaned,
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
    int? labelOffset,
    required int episodeNumber,
    String? bangumiTitle,
    String? serverUrl,
    String? serverLabel,
    Duration? deadlineOverride,
  }) async {
    if (_servers.isEmpty || bangumiId <= 0 || episodeNumber <= 0) return null;
    final attempt = _beginAttempt();
    final title = (bangumiTitle ?? '').trim();
    final movie = _movieTag.hasMatch(title) || MediaTitleSanitizer.hasMovieHint(title);
    if (DanmuSearchTerms.special.hasMatch(title) ||
        (movie && (episodeNumber != 1 || DanmuSearchTerms.incompatibleFilmType(title)))) {
      return null;
    }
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
    if (attempt == _attempt && episodesOutcome.errorCode == 'http_429') {
      _rateLimited = true;
    }
    if (episodes.isEmpty) return null;

    DanmuEpisodeInfo? matchedEpisode;
    for (final ep in episodes) {
      final ordinalMatches = labelOffset == null
          ? ep.matchesOrdinal(episodeNumber)
          : ep.parsedEpisodeNumber == episodeNumber &&
              ep.labelledNumber == episodeNumber + labelOffset;
      if (ordinalMatches &&
          (movie
              ? DanmuSearchTerms.featureEpisode(ep.episodeTitle)
              : !DanmuSearchTerms.nonTvEpisode(
                  ep.episodeTitle,
                  season: DanmuSearchTerms.seasonOf(title),
                ))) {
        if (matchedEpisode != null) return null;
        matchedEpisode = ep;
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
    if (attempt == _attempt && commentsOutcome.errorCode == 'http_429') {
      _rateLimited = true;
      _coolDownSupplement(target);
    }
    if (comments.isEmpty || !_policy.isCurrent(generation)) return null;

    final label = title.isEmpty
        ? matchedEpisode.episodeTitle
        : '$title · ${matchedEpisode.episodeTitle}';
    return DanmuMatchFetchResult(
      trusted: true,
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
          (timeout) => _transport.matchOnServer(server, body, timeout: timeout),
        );
      }),
    );

    final out = <DanmuEpisodeCandidate>[];
    for (var i = 0; i < targets.length; i++) {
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
  }) async {
    if (_servers.isEmpty) return const <DanmakuComment>[];
    final attempt = _beginAttempt();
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
      // The automatic binding path supplies its remaining session budget.
      explicitRetry: timeoutOverride == null,
    );
    if (attempt == _attempt && outcome.errorCode == 'http_429') {
      _rateLimited = true;
      _coolDownSupplement(target);
    }
    return outcome.value ?? const <DanmakuComment>[];
  }
}
