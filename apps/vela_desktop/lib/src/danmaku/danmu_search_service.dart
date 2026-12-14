import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_terms.dart';

class DanmuSearchService {
  DanmuSearchService(this._servers, this._transport, this._policy);

  final List<DanmuServer> _servers;
  final DanmuApiTransport _transport;
  final DanmuRequestPolicy _policy;

  Future<List<DanmuEpisodeCandidate>> resolveViaSearch({
    required int generation,
    required List<String> titles,
    List<String>? matchTitles,
    required int episodeNumber,
    required DateTime startedAt,
    required Duration deadline,
    required Duration episodeDeadline,
  }) async {
    if (_policy.isAutoDispatchPaused || !_policy.isCurrent(generation)) {
      return const <DanmuEpisodeCandidate>[];
    }
    // Fan out over the whole "title x server" matrix: with two titles and the
    // default local + proxy pair this used to cost 4 serial 15 s timeouts.
    final queries = <({String title, DanmuServer server})>[
      for (final title in titles)
        for (final server in _servers) (title: title, server: server),
    ];
    final searchOutcomes = await Future.wait(
      queries.map((query) {
        final budget = _policy.remainingBudget(
          startedAt,
          deadline,
          _policy.searchRequestTimeout,
        );
        return _policy.guarded(
          generation,
          query.server,
          budget,
          (timeout) =>
              _transport.searchAnimeOn(query.server, query.title, timeout: timeout),
        );
      }),
    );

    if (_policy.isAutoDispatchPaused || !_policy.isCurrent(generation)) {
      return const <DanmuEpisodeCandidate>[];
    }

    final found = <({DanmuServer server, DanmuAnimeSearchResult anime})>[];
    final seen = <String>{};
    for (var i = 0; i < queries.length; i++) {
      final server = queries[i].server;
      for (final anime in searchOutcomes[i].value ??
          const <DanmuAnimeSearchResult>[]) {
        final key = '${server.url}|${anime.bangumiId}';
        if (seen.add(key)) {
          found.add((server: server, anime: anime));
        }
      }
    }
    if (found.isEmpty) return const <DanmuEpisodeCandidate>[];

    final bases = DanmuSearchTerms.titleBases(matchTitles ?? titles);
    // dandanplay proxies often return no aliases, so cluster two ways: direct
    // title/alias matches, plus every candidate sharing a matched base title
    // (covers the same show on another server).
    final directlyMatched = found
        .where(
          (entry) => bases.any(
            (base) => DanmuSearchTerms.similarTitle(
              base,
              DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle),
              entry.anime.aliases,
            ),
          ),
        )
        .toList(growable: false);
    final matchedBases = directlyMatched
        .map((entry) => DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle))
        .where((base) => base.isNotEmpty)
        .toSet();
    final clustered = found
        .where(
          (entry) => matchedBases.contains(
            DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle),
          ),
        )
        .toList(growable: false);
    final pool = clustered.isNotEmpty
        ? clustered
        : (directlyMatched.isNotEmpty ? directlyMatched : found);
    // A localized alias found on one endpoint also identifies the same
    // season on peers that only return the canonical title.
    final aliasesByTitle = <String, Set<String>>{};
    for (final entry in pool) {
      final title = DanmuSearchTerms.cleanProviderTitle(entry.anime.animeTitle).toLowerCase();
      (aliasesByTitle[title] ??= {}).addAll(entry.anime.aliases);
    }

    if (_policy.isAutoDispatchPaused || !_policy.isCurrent(generation)) {
      return const <DanmuEpisodeCandidate>[];
    }

    final episodeOutcomes = await Future.wait(
      pool.map((entry) {
        final budget =
            _policy.remainingBudget(startedAt, episodeDeadline, _policy.episodeRequestTimeout);
        return _policy.guarded(
          generation,
          entry.server,
          budget,
          (timeout) => _transport.fetchEpisodesOn(
            entry.server,
            entry.anime.bangumiId,
            timeout: timeout,
          ),
        );
      }),
    );
    final episodesPerAnime = episodeOutcomes
        .map((outcome) => outcome.value ?? const <DanmuEpisodeInfo>[])
        .toList(growable: false);

    // Group by season and derive how many episodes precede each season so an
    // absolute number like 20 maps onto season 2 episode 6 when S1 has 14.
    final seasonOf = <int, int>{};
    final seasonEpisodes = <int, int>{};
    for (var i = 0; i < pool.length; i++) {
      final season = DanmuSearchTerms.seasonOf(pool[i].anime.animeTitle);
      seasonOf[i] = season;
      // Official episodeCount excludes SP/OVA entries that inflate the
      // bangumi episode array (animeko returns 16 items for a 14-ep season,
      // which would otherwise shift absolute 20 to season-2 episode 4).
      final count = pool[i].anime.episodeCount > 0
          ? pool[i].anime.episodeCount
          : episodesPerAnime[i].length;
      final previous = seasonEpisodes[season] ?? 0;
      if (count > previous) seasonEpisodes[season] = count;
    }
    final seasons = seasonEpisodes.keys.toList()..sort();
    final cumulativeBefore = <int, int>{};
    var cumulative = 0;
    for (final season in seasons) {
      cumulativeBefore[season] = cumulative;
      cumulative += seasonEpisodes[season] ?? 0;
    }

    final out = <DanmuEpisodeCandidate>[];
    final addedEpisodes = <String>{};
    for (var i = 0; i < pool.length; i++) {
      final episodes = episodesPerAnime[i];
      if (episodes.isEmpty) continue;
      final season = seasonOf[i] ?? 1;
      final seasonLocal =
          episodeNumber - (cumulativeBefore[season] ?? 0);
      DanmuEpisodeInfo? direct;
      for (final ep in episodes) {
        if (ep.parsedEpisodeNumber == episodeNumber) {
          direct = ep;
          break;
        }
      }
      DanmuEpisodeInfo? local;
      if (seasonLocal >= 1) {
        for (final ep in episodes) {
          if (ep.parsedEpisodeNumber == seasonLocal) {
            local = ep;
            break;
          }
        }
      }
      for (final ep in <DanmuEpisodeInfo?>[direct, local]) {
        if (ep == null) continue;
        final key = '${pool[i].server.url}|${ep.episodeId}';
        if (!addedEpisodes.add(key)) continue;
        out.add(
          DanmuEpisodeCandidate(
            server: pool[i].server,
            episodeId: ep.episodeId,
            label: '${pool[i].anime.animeTitle} · ${ep.episodeTitle}',
            bangumiId: DanmuApiTransport.parseBangumiId(pool[i].anime.bangumiId),
            bangumiTitle: pool[i].anime.animeTitle,
            aliases: aliasesByTitle[
              DanmuSearchTerms.cleanProviderTitle(pool[i].anime.animeTitle).toLowerCase()
            ]!.toList(growable: false),
            episodeNumber: episodeNumber,
            durationMs: ep.durationMs,
          ),
        );
      }
    }
    return out;
  }

  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    String? server,
    void Function(List<DanmuAnimeSearchResult> batch)? onPartialResults,
  }) async {
    final trimmed = keyword.trim();
    if (_servers.isEmpty || trimmed.isEmpty || _policy.isAutoDispatchPaused) {
      return const <DanmuAnimeSearchResult>[];
    }
    final generation = _policy.generation;
    final targets = server != null && server.trim().isNotEmpty
        ? <DanmuServer>[
            (url: DanmuRequestPolicy.normalizeUrl(server), label: ''),
          ]
        : _servers;
    final startedAt = _policy.clock();
    final outcomes = await Future.wait(
      targets.map((target) async {
        final budget = _policy.remainingBudget(
          startedAt,
          _policy.searchDeadline,
          _policy.searchRequestTimeout,
        );
        final outcome = await _policy.guarded(
          generation,
          target,
          budget,
          (timeout) => _transport.searchAnimeOn(target, trimmed, timeout: timeout),
        );
        if (_policy.isCurrent(generation)) {
          _emitBatch(target, outcome.value, onPartialResults);
        }
        return outcome;
      }),
    );
    if (!_policy.isCurrent(generation)) return const <DanmuAnimeSearchResult>[];
    final out = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (var i = 0; i < targets.length; i++) {
      for (final result in outcomes[i].value ??
          const <DanmuAnimeSearchResult>[]) {
        final key = '${targets[i].url}|${result.bangumiId}';
        if (seen.add(key)) out.add(result);
      }
    }
    return out;
  }

  /// Emits one endpoint's deduped batch to [onBatch], if any.
  ///
  /// Kept next to [searchAnime] because the caller-owned callback must never
  /// be able to reject the fan-out future.
  void _emitBatch(
    DanmuServer server,
    List<DanmuAnimeSearchResult>? results,
    void Function(List<DanmuAnimeSearchResult> batch)? onBatch,
  ) {
    if (onBatch == null || results == null || results.isEmpty) return;
    final batch = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (final result in results) {
      if (seen.add('${server.url}|${result.bangumiId}')) batch.add(result);
    }
    if (batch.isEmpty) return;
    try {
      onBatch(List<DanmuAnimeSearchResult>.unmodifiable(batch));
    } catch (_) {
      // A broken UI callback must not cancel or fail the underlying search.
    }
  }

  /// Fetches episode list for [bangumiId] via `GET /api/v2/bangumi/:id`.
  Future<List<DanmuEpisodeInfo>> fetchBangumiEpisodes(
    String bangumiId, {
    String? server,
  }) async {
    final trimmed = bangumiId.trim();
    if (_servers.isEmpty || trimmed.isEmpty || _policy.isAutoDispatchPaused) {
      return const <DanmuEpisodeInfo>[];
    }
    final target = (server != null && server.trim().isNotEmpty)
        ? (url: DanmuRequestPolicy.normalizeUrl(server), label: '')
        : (_servers.first);
    final outcome = await _policy.guarded(
      _policy.generation,
      target,
      _policy.episodeRequestTimeout,
      (timeout) => _transport.fetchEpisodesOn(target, trimmed, timeout: timeout),
    );
    return outcome.value ?? const <DanmuEpisodeInfo>[];
  }
}
