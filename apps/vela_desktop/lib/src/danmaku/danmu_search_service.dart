import 'package:vela_core/vela_core.dart';

import 'danmu_api_models.dart';
import 'danmu_api_transport.dart';
import 'danmu_request_policy.dart';
import 'danmu_search_terms.dart';

typedef DanmuCatalogue = ({List<DanmuEpisodeInfo> rows, String type, String title});

class DanmuSearchService {
  DanmuSearchService(this._servers, this._transport, this._policy);

  final List<DanmuServer> _servers;
  final DanmuApiTransport _transport;
  final DanmuRequestPolicy _policy;

  static bool completeRun(List<DanmuEpisodeInfo> main, int declared, int total) {
    final n = main.length;
    if (n == 0 || (declared > 0 && declared != n && declared != total)) return false;
    final numbers = <int>{};
    return main.every((ep) {
      final number = ep.parsedEpisodeNumber;
      return number != null && number >= 1 && number <= n &&
          numbers.add(number) && ep.matchesOrdinal(number);
    });
  }

  static bool featureDurationAgrees(int? ms, int videoDurationSeconds) {
    if (ms == null || ms <= 0) return true;
    final video = videoDurationSeconds * 1000;
    return ms >= 2700000 && (video <= 0 ||
        (ms - video).abs() <= (video * .05).clamp(90000, double.infinity));
  }

  static DanmuEpisodeInfo? selectFeatureEpisode(
    List<DanmuEpisodeInfo> episodes, {
    required String catalogueTitle,
    required Iterable<String> matchTitles,
    required bool verifiedFilmType,
    required int videoDurationSeconds,
  }) {
    if (!verifiedFilmType && episodes.length != 1) return null;
    final remaining = episodes.where((ep) =>
        !DanmuSearchTerms.featureExtra(ep.episodeTitle)).toList();
    // A weaker positive or an unclassified competitor still vetoes the winner.
    if (remaining.length != 1) return null;
    final ep = remaining.single;
    final label = DanmuSearchTerms.normalizeWidth(ep.episodeTitle).trim();
    if (!DanmuSearchTerms.isVerifiedFeatureEntryTitle(label,
            catalogue: catalogueTitle, matchTitles: matchTitles) ||
        !DanmuSearchTerms.detailEditionAgrees(catalogueTitle, '', episodeTitle: label, movie: true) ||
        (ep.parsedEpisodeNumber != null && ep.parsedEpisodeNumber != 1) ||
        (ep.episodeNumber.isNotEmpty && int.tryParse(ep.episodeNumber) != 1)) {
      return null;
    }
    final ms = ep.durationMs;
    final video = videoDurationSeconds * 1000;
    if (!featureDurationAgrees(ms, videoDurationSeconds)) return null;
    final body = label.replaceFirst(RegExp(r'^【(?:dandan(?:play)?|animeko|bilibili|bahamut|renren)】\s*',
        caseSensitive: false), '').replaceFirst(
        RegExp(r'^(?:第\s*0*1\s*[话話集]|E(?:P)?0*1\b)\s*', caseSensitive: false), '');
    final explicit = RegExp(r'正片|本篇|剧场版|劇場版|电影|電影|映画').hasMatch(body);
    final name = DanmuSearchTerms.featureName(body);
    final exact = name.isNotEmpty && [catalogueTitle, ...matchTitles]
        .any((t) => DanmuSearchTerms.featureName(t) == name);
    // With a unique survivor, explicit+name, explicit and name alone
    // all outrank a bare E01. No rank breaks a two-feature tie.
    if (explicit || exact) return ep;
    if (!ep.matchesOrdinal(1)) return null;
    // Preserve legacy one-row E01 catalogues. A multi-row E01 needs timing.
    return episodes.length == 1 ||
        (body.isEmpty && (ms ?? 0) >= 2700000 && video > 0) ? ep : null;
  }

  /// Require exact work, explicit type, consistent ordinal and one result.
  Future<DanmuEpisodeCandidate?> resolveSpecial({
    required int generation,
    DanmuMatchRun? run,
    required List<DanmuServer> targets,
    required String kind,
    required int number,
    required String title,
    required DateTime startedAt,
    required Duration deadline,
    required bool Function() active,
  }) async {
    String base(String name) =>
        DanmuSearchTerms.cleanProviderTitle(name)
            .replaceAll(DanmuSearchTerms.specialToken, '')
            .trim()
            .toLowerCase();
    final query = base(title);
    if (query.isEmpty) return null;
    DanmuEpisodeCandidate? hit;
    for (final server in targets) {
      final budget = _policy.remainingBudget(
        startedAt,
        deadline,
        _policy.searchRequestTimeout,
      );
      if (!active() || budget <= Duration.zero) return null;
      final result = await _policy.guarded(
        generation,
        server,
        budget,
        (timeout) => _transport.searchAnimeOn(server, query, timeout: timeout, generation: generation,
            cancelled: run?.cancelled),
        run: run,
      );
      if (result.value == null) return null;
      for (final anime in result.value!) {
        if (!DanmuSearchTerms.sameFullTitle(base(anime.animeTitle), query)) continue;
        final catalogue = '${anime.animeTitle} ${anime.typeDescription}';
        if (DanmuSearchTerms.special.hasMatch(catalogue) &&
            DanmuSearchTerms.specialKind(catalogue) != kind) {
          continue;
        }
        final left = _policy.remainingBudget(
          startedAt,
          deadline,
          _policy.episodeRequestTimeout,
        );
        if (!active() || left <= Duration.zero) return null;
        final episodes = await _policy.guarded(
          generation,
          server,
          left,
          (timeout) => _transport.fetchEpisodesOn(
            server,
            anime.bangumiId,
            cancelled: run?.cancelled,
            timeout: timeout,
          ),
          run: run,
        );
        if (episodes.value == null) return null;
        for (final episode in episodes.value!) {
          final label = episode.episodeTitle;
          if (DanmuSearchTerms.specialKind('$catalogue $label') != kind) {
            continue;
          }
          final explicit = DanmuSearchTerms.specialToken
              .allMatches(label)
              .map((m) => int.tryParse(m[2] ?? ''))
              .nonNulls
              .toSet();
          final evidence = episode.ordinalEvidence;
          if (evidence.conflict) continue;
          if (evidence.number != null) explicit.add(evidence.number!);
          if (episode.parsedEpisodeNumber != null) {
            explicit.add(episode.parsedEpisodeNumber!);
          }
          if (explicit.length != 1 || explicit.single != number) continue;
          if (hit != null &&
              (hit.server != server || hit.episodeId != episode.episodeId)) {
            return null;
          }
          hit = DanmuEpisodeCandidate(
            server: server,
            episodeId: episode.episodeId,
            label: '${anime.animeTitle} · $label',
          );
        }
      }
    }
    return hit;
  }

  Future<List<DanmuEpisodeCandidate>> resolveViaSearch({
    required int generation,
    DanmuMatchRun? run,
    required List<String> titles,
    List<String>? matchTitles,
    bool singleMovie = false,
    bool requireMovieTag = false,
    int? movieYear,
    int? requestedYear,
    void Function(String)? observeRelease,
    void Function(String serverUrl)? onPartial,
    void Function(DanmuAnimeSearchResult)? onCatalogueFailure,
    void Function(DanmuPartialEvidence evidence)? onPartialEvidence,
    void Function(DanmuAnimeSearchResult hit)? observeCatalogue,
    int videoDurationSeconds = 0,
    int Function(DanmuAnimeSearchResult)? cataloguePriority,
    DanmuSearchContext? context,
    int? requiredLocalOrdinal,
    int? expectedSeason,
    required int episodeNumber,
    required DateTime startedAt,
    required Duration deadline,
    required Duration episodeDeadline,
    List<DanmuServer>? targets,
    bool Function()? isActive,
    Map<(String, String), DanmuCatalogue>? episodeCache,
  }) async {
    bool active() => _policy.isCurrent(generation) && (isActive?.call() ?? true);
    if (!active()) {
      return const <DanmuEpisodeCandidate>[];
    }
    // Fan out over the whole "title x server" matrix: with two titles and the
    // default local + proxy pair this used to cost 4 serial 15 s timeouts.
    final queries = <({String title, DanmuServer server})>[
      for (final title in titles)
        for (final server in targets ?? _servers) (title: title, server: server),
    ];
    final searchTimeouts = <String>{};
    final identities = matchTitles ?? titles;
    final primary = identities.firstOrNull?.trim() ?? '';
    final primaryIndex = queries.indexWhere((q) => q.title.trim() == primary);
    final ordinaryTv = _servers.length == 1 &&
        const {'localhost', '127.0.0.1', '::1'}.contains(
          Uri.tryParse(_servers.single.url)?.host,
        ) &&
        primaryIndex >= 0 && primary.length >= 3 && queries.length > 1 &&
        !singleMovie && !requireMovieTag && episodeNumber > 0 &&
        (expectedSeason == null || expectedSeason == 1) &&
        {...identities, ...titles}.every((name) {
          final edition = DanmuSearchTerms.edition(name);
          return edition.season == null && edition.part == null &&
              !MediaTitleSanitizer.hasMovieHint(name) &&
              DanmuSearchTerms.subtitleRoot(name) == null &&
              !RegExp(r'[:：]|续篇|总集篇|特典|[上下中]篇|\b(?:OVA|SP)\b',
                  caseSensitive: false).hasMatch(name);
        });
    bool sufficient(List<DanmuAnimeSearchResult> hits) {
      if (hits.length < 2) return false;
      final feeds = <String>{};
      final ids = <int>{};
      final tv = RegExp(r'(?:[（(](\d{4})[）)])?\s*【TV动画】from\s+(\S+)$');
      final year = tv.firstMatch(hits.first.animeTitle)?[1];
      for (final hit in hits) {
        final id = int.tryParse(hit.bangumiId);
        final tag = tv.firstMatch(hit.animeTitle);
        if (id == null || id <= 0 || !ids.add(id) || tag == null ||
            tag[1] != year ||
            hit.animeTitle.substring(0, tag.start).trim() != primary ||
            hit.episodeCount <= 1 || hit.episodeCount < episodeNumber ||
            hit.episodeCount != hits.first.episodeCount) {
          return false;
        }
        feeds.add(tag[2]!.toLowerCase());
      }
      return feeds.length > 1;
    }

    // Preserve the order and results of aliases that finished first. A
    // discarded alias must neither trip nor reset the shared circuit.
    var done = false;
    final completed = <int, DanmuServerOutcome<List<DanmuAnimeSearchResult>>>{};
    final requests = queries.indexed.map((item) async {
        final (index, query) = item;
        final budget = _policy.remainingBudget(
          startedAt,
          deadline,
          _policy.searchRequestTimeout,
        );
        var partial = false;
        final outcome = await _policy.guarded(
          generation,
          query.server,
          budget,
          (timeout) async {
            final hits = await _transport.searchAnimeOn(
              query.server, query.title, timeout: timeout, generation: generation,
              cancelled: run?.cancelled,
              onPartialEvidence: (e) {
                if (!done && active()) onPartialEvidence?.call(e);
              },
              onPartial: (_) {
                if (done || !active()) return;
                partial = true;
                run?.incompleteSearch = true;
                onPartial?.call(query.server.url);
              },
            );
            if (done) throw StateError('Alias no longer needed');
            return hits;
          },
          incomplete: () => partial,
          countsAsBreakerFailure: (error) => !done &&
              (error is! DanmuHttpStatusException || error.countsAsBreakerFailure),
          timedOutEndpoints: searchTimeouts,
          run: run,
        );
        completed[index] = outcome;
        return outcome;
      }).toList(growable: false);
    if (ordinaryTv && sufficient((await requests[primaryIndex]).value ?? const [])) {
      done = true;
    }
    final searchOutcomes = done
        ? [for (var i = 0; i < queries.length; i++)
            completed[i] ?? DanmuServerOutcome<List<DanmuAnimeSearchResult>>.skipped()]
        : await Future.wait(requests);

    if (!active()) {
      return const <DanmuEpisodeCandidate>[];
    }

    final root = identities.map(DanmuSearchTerms.subtitleRoot).nonNulls.firstOrNull;
    final requested = DanmuSearchTerms.edition(primary);
    final editions = identities.map(DanmuSearchTerms.edition)
        .where((e) => e.part != null && ((e.base == root && e.season != null) ||
            (requested.part != null && e.base == requested.base &&
                (requested.season != null || RegExp(r'最终季|最終季|final season', caseSensitive: false).hasMatch(e.base)))))
        .toSet();
    final split = singleMovie ? null : requested.part != null
        ? requested : editions.length == 1 ? editions.single : null;
    final exactTitles = identities.map((t) => t.trim().toLowerCase()).toSet();
    final latinRoot = DanmuSearchTerms.latinSubtitleRoot(primary);
    // A file may name a later season by its translated subtitle rather
    // than by number. Only accept a specific, non-franchise query if two
    // distinct TV catalogues return the very same localized installment.
    final confirmed = <String>{};
    if (!singleMovie && split == null && (expectedSeason ?? 0) > 1) {
      for (var i = 0; i < queries.length; i++) {
        // Discovery strips separators. Recover the intact subtitle only from
        // the identity that actually produced this keyword.
        final keyword = queries[i].title.toLowerCase();
        final original = exactTitles.where((t) =>
            MediaTitleSanitizer.stripSearchDecorations(t) == keyword &&
            DanmuSearchTerms.latinSubtitleRoot(t) != null).firstOrNull;
        final parts = (original ?? keyword).split(RegExp(r'[:：]'));
        if (parts.length != 2 || !exactTitles.contains(parts.first.trim()) ||
            parts.last.trim().length < 4) {
          continue;
        }
        final results = searchOutcomes[i].value ?? const <DanmuAnimeSearchResult>[];
        if (results.length < 2) continue;
        final names = results.map((a) =>
            DanmuSearchTerms.cleanProviderTitle(a.animeTitle)).toSet();
        if (names.length != 1 ||
            !names.single.startsWith('${identities.first} ') ||
            MediaTitleSanitizer.extractSeasonHint(names.single) != null) {
          continue;
        }
        final feeds = results.where((a) => a.episodeCount > 1).map((a) =>
            RegExp(r'【TV动画】from\s+(\S+)$').firstMatch(a.animeTitle)?[1])
            .nonNulls.toSet();
        if (feeds.length > 1) confirmed.add(names.single);
      }
    }
    final localized = confirmed.length == 1 ? confirmed.single : null;
    final found = <({DanmuServer server, DanmuAnimeSearchResult anime})>[];
    final seen = <String>{};
    for (var i = 0; i < queries.length; i++) {
      final server = queries[i].server;
      for (final anime in searchOutcomes[i].value ??
          const <DanmuAnimeSearchResult>[]) {
        final name = DanmuSearchTerms.cleanProviderTitle(anime.animeTitle);
        // A broad query may also return earlier seasons and side stories.
        // Its hits must prove the complete subtitle in this catalogue.
        if (latinRoot != null && queries[i].title == latinRoot &&
            !exactTitles.contains(latinRoot.toLowerCase()) &&
            ![name, ...anime.aliases].any(
              (alias) => DanmuSearchTerms.sameFullTitle(alias, primary),
            )) {
          continue;
        }
        if (!singleMovie &&
            (DanmuSearchTerms.nonTv(anime.animeTitle, anime.typeDescription) ||
                !DanmuSearchTerms.compatibleEdition(primary, anime.animeTitle) ||
                DanmuSearchTerms.unrequestedSequel(
                    anime.animeTitle, primary, expectedSeason))) {
          continue;
        }
        if (singleMovie) {
          if (DanmuSearchTerms.incompatibleFilmType(anime.typeDescription)) {
            continue;
          }
          if (!DanmuSearchTerms.matchesFilm(
            anime.animeTitle, identities, year: movieYear, aliases: anime.aliases,
            typeDescription: anime.typeDescription,
            // An untyped exact search hit may acquire proof in the detail.
            requireTag: anime.typeDescription.isNotEmpty &&
                (requireMovieTag || anime.episodeCount > 1),
          )) {
            continue;
          }
        } else if (split != null) {
          final e = DanmuSearchTerms.edition(name);
          final sameSeason = DanmuSearchTerms.sameFullTitle(e.base, split.base) &&
              e.season == split.season;
          final exactPart = e.part == split.part && e.season == split.season &&
              identities.any((t) => DanmuSearchTerms.sameFullTitle(t, name));
          if (!(sameSeason || exactPart) || (e.part != null && e.part! > split.part!)) {
            continue;
          }
        } else if (queries[i].title == root &&
            ![name, ...anime.aliases].any((alias) => identities.any((t) =>
                t != root && DanmuSearchTerms.releaseKey(t) == DanmuSearchTerms.releaseKey(alias)))) {
          // A franchise hit alone cannot identify a sequel or special.
          continue;
        }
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
          (entry) => DanmuSearchTerms.cleanProviderTitle(entry.anime.animeTitle) == localized ||
              (expectedSeason == null &&
                  (bases.contains(DanmuSearchTerms.edition(entry.anime.animeTitle).base) ||
                      DanmuSearchTerms.namesCour(primary, entry.anime.animeTitle,
                          entry.anime.aliases))) ||
              bases.any(
            (base) => DanmuSearchTerms.similarTitle(
              base,
              DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle),
              entry.anime.aliases,
            ),
          ),
        )
        .toList(growable: false);
    // A mirror may omit the year. Borrow aliases only when the exact
    // catalogue title has one known release across all returned feeds.
    final yearsByName = <String, Set<int>>{};
    final canonical = DanmuSearchTerms.releaseKey;
    for (final entry in found) {
      final raw = entry.anime.animeTitle;
      final year = DanmuSearchTerms.featureYear(raw);
      if (year != null) (yearsByName[canonical(raw)] ??= {}).add(year);
    }
    int? aliasYear(String raw) {
      final years = yearsByName[canonical(raw)];
      return DanmuSearchTerms.featureYear(raw) ??
          (years?.length == 1 ? years!.single : null);
    }
    final matchedBases = directlyMatched
        .map((entry) => (DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle),
            aliasYear(entry.anime.animeTitle)))
        .where((base) => base.$1.isNotEmpty)
        .toSet();
    final clustered = found
        .where(
          (entry) => matchedBases.contains((
            DanmuSearchTerms.baseTitleOf(entry.anime.animeTitle),
            aliasYear(entry.anime.animeTitle),
          )),
        )
        .toList(growable: false);
    final matched = split != null || singleMovie
        ? found
        : (clustered.isNotEmpty ? clustered : directlyMatched);
    final candidates = requestedYear == null || singleMovie ||
            split != null || expectedSeason == null
        ? matched
        : matched.where((entry) {
            return DanmuSearchTerms.yearCompatible(entry.anime.animeTitle, requestedYear) ||
                DanmuSearchTerms.seasonOf(entry.anime.animeTitle) < expectedSeason;
          }).toList(growable: false);
    // A catalogue flood must not start unlimited requests. Never infer an
    // absolute episode offset using only a truncated set of predecessors.
    final cache = episodeCache ?? <(String, String), DanmuCatalogue>{};
    final pool = <({DanmuServer server, DanmuAnimeSearchResult anime})>[];
    var available = 12 - cache.length;
    // A flooded local catalogue can lose its preferred feed before scoring.
    // Only promote within the first edition. Keep every year for the
    // ambiguity check below, including releases beyond the request cap.
    for (final entry in matched) {
      observeCatalogue?.call(entry.anime);
    }
    final ordered = candidates.toList();
    if (cataloguePriority != null && ordered.isNotEmpty && ordered.length > available) {
      final first = ordered.first;
      final name = first.anime.animeTitle;
      final slots = ordered.indexed.where((row) {
        final hit = row.$2;
        return hit.server == first.server &&
            const {'localhost', '127.0.0.1', '::1'}.contains(Uri.tryParse(hit.server.url)?.host) &&
            aliasYear(hit.anime.animeTitle) == aliasYear(name) &&
            canonical(hit.anime.animeTitle) == canonical(name);
      }).toList();
      final ranked = slots.toList()..sort((a, b) {
        final order = cataloguePriority(a.$2.anime).compareTo(cataloguePriority(b.$2.anime));
        return order != 0 ? order : a.$1.compareTo(b.$1);
      });
      for (final (i, row) in slots.indexed) {
        ordered[row.$1] = ranked[i].$2;
      }
    }
    for (final entry in ordered) {
      final key = (entry.server.url, entry.anime.bangumiId);
      if (!cache.containsKey(key) && available-- <= 0) continue;
      pool.add(entry);
    }
    // An episode lookup limit is not evidence that all releases agree.
    // Keep every year, including those beyond the cap. Only a fully probed
    // explicit later part can distinguish local from continuous numbering.
    final inspectCour = (split?.part ?? 0) > 1 && pool.length == matched.length;
    if (!inspectCour) {
      for (final entry in matched) {
        observeRelease?.call(entry.anime.animeTitle);
      }
    }
    if (pool.length != candidates.length && (split != null ||
        (!singleMovie && expectedSeason == null &&
            candidates.any((entry) {
              final edition = DanmuSearchTerms.edition(entry.anime.animeTitle);
              return edition.season != null || edition.part != null;
            })))) {
      return const <DanmuEpisodeCandidate>[];
    }
    if (pool.isEmpty) return const <DanmuEpisodeCandidate>[];
    // A localized alias found on one endpoint also identifies the same
    // season on peers that only return the canonical title.
    final aliasesByTitle = <(String, int?), Set<String>>{};
    for (final entry in pool) {
      final title = canonical(entry.anime.animeTitle);
      (aliasesByTitle[(title, aliasYear(entry.anime.animeTitle))] ??= {}).addAll(entry.anime.aliases);
    }

    if (!active()) {
      return const <DanmuEpisodeCandidate>[];
    }

    final episodeTimeouts = <String>{};
    final episodesPerAnime = List.generate(pool.length, (_) => const <DanmuEpisodeInfo>[]);
    final types = List.filled(pool.length, '');
    void accept(int i, DanmuCatalogue catalogue) {
      final hit = pool[i].anime;
      final detail = catalogue.type;
      if (!singleMovie && (DanmuSearchTerms.nonTv(hit.animeTitle, detail) ||
          DanmuSearchTerms.nonTv(catalogue.title))) {
        return;
      }
      if (singleMovie && (!DanmuSearchTerms.detailEditionAgrees(hit.animeTitle,
          catalogue.title, searchType: hit.typeDescription, detailType: detail, movie: true) ||
          !DanmuSearchTerms.sameQualifiers(primary, hit.animeTitle))) {
        return;
      }
      if (singleMovie) {
        if (DanmuSearchTerms.incompatibleFilmType(detail) ||
            DanmuSearchTerms.incompatibleFilmTitle(catalogue.title)) {
          return;
        }
        final type = DanmuSearchTerms.filmType(detail) ? detail : hit.typeDescription;
        if (!DanmuSearchTerms.matchesFilm(hit.animeTitle, identities,
            year: movieYear, aliases: hit.aliases, typeDescription: type,
            requireTag: requireMovieTag || hit.episodeCount > 1)) { return; }
        types[i] = type;
      }
      episodesPerAnime[i] = catalogue.rows;
    }
    var nextIndex = 0;
    Future<void> loadEpisodes() async {
      while (active() && nextIndex < pool.length) {
        final i = nextIndex++;
        final entry = pool[i];
        final key = (entry.server.url, entry.anime.bangumiId);
        final cached = cache[key];
        if (cached != null) {
          accept(i, cached);
          continue;
        }
        var type = '';
        var title = '';
        final budget =
            _policy.remainingBudget(startedAt, episodeDeadline, _policy.episodeRequestTimeout);
        if (budget <= Duration.zero) return;
        final outcome = await _policy.guarded(
          generation,
          entry.server,
          budget,
          (timeout) => _transport.fetchEpisodesOn(
            entry.server,
            entry.anime.bangumiId,
            expectedTitle: entry.anime.animeTitle,
            onCatalogueType: (value) => type = value,
            onCatalogueTitle: (value) => title = value,
            cancelled: run?.cancelled,
            timeout: timeout,
          ),
          timedOutEndpoints: episodeTimeouts,
          run: run,
        );
        if (outcome.value case final episodes?) {
          accept(i, cache[key] = (rows: episodes, type: type, title: title));
        } else if (outcome.errorCode != null) {
          onCatalogueFailure?.call(entry.anime);
        }
      }
    }
    await Future.wait([for (var i = 0; i < 4; i++) loadEpisodes()]);
    if (!active()) return const <DanmuEpisodeCandidate>[];

    // Group by season and derive how many episodes precede each season so an
    // absolute number like 20 maps onto season 2 episode 6 when S1 has 14.
    final seasonOf = <int, int>{
      for (var i = 0; i < pool.length; i++)
        i: DanmuSearchTerms.seasonOf(pool[i].anime.animeTitle),
    };
    final dual =
        context?.absolute == episodeNumber &&
        context?.seasonEpisode != null &&
        requiredLocalOrdinal != null &&
        context?.seasonEpisode == requiredLocalOrdinal &&
        expectedSeason != null;
    final localInput = (context?.seasonEpisode ?? episodeNumber) == episodeNumber &&
        requiredLocalOrdinal == null &&
        (context?.absolute == null || context?.absolute == episodeNumber) &&
        expectedSeason != null && expectedSeason > 1 && split == null;
    // A bare franchise catalogue can be a merged run. It cannot also
    // prove its own offset as a preceding season.
    bool mergedRoot(int i) {
      final raw = pool[i].anime.animeTitle;
      return ((dual && expectedSeason > 1) || localInput) && split == null &&
          DanmuSearchTerms.edition(raw).season == null && seasonOf[i] == 1 &&
          !DanmuSearchTerms.exactNamedSeason(raw, primary, expectedSeason) &&
          DanmuSearchTerms.cleanProviderTitle(raw) != localized &&
          episodesPerAnime[i].length >= episodeNumber;
    }
    final absolute =
        split == null && (expectedSeason == null || dual) && !singleMovie;
    final seasonRuns = <int, Set<int>>{};
    final parts = <int, Map<int, Set<int>>>{};
    final partBefore = <(int, int), int>{};
    final mainEpisodes = !singleMovie
        ? [for (var i = 0; i < episodesPerAnime.length; i++)
            episodesPerAnime[i].where((ep) => !DanmuSearchTerms.nonTvEpisode(
              ep.episodeTitle,
              season: seasonOf[i]!,
            )).toList(growable: false)]
        : episodesPerAnime;
    for (var i = 0; i < pool.length; i++) {
      final season = seasonOf[i]!;
      if ((!absolute && !localInput) || mergedRoot(i)) continue;
      final runs = seasonRuns[season] ??= {};
      final part = DanmuSearchTerms.edition(pool[i].anime.animeTitle).part;
      final counts = part == null ? runs : ((parts[season] ??= {})[part] ??= {});
      // Some catalogues count credits, others only main episodes. Neither
      // declaration proves a complete run without a consistent 1..N list.
      final declared = pool[i].anime.episodeCount;
      final episodes = mainEpisodes[i];
      if (completeRun(episodes, declared, episodesPerAnime[i].length)) {
        counts.add(episodes.length);
      }
    }
    // The current run may still be airing. Only its predecessors must be
    // complete and agree across feeds before we can subtract their lengths.
    final cumulativeBefore = <int, int>{};
    var cumulative = 0;
    for (var season = 1; seasonRuns.containsKey(season); season++) {
      cumulativeBefore[season] = cumulative;
      final totals = seasonRuns[season]!;
      final listings = parts[season];
      if (listings != null) {
        var total = 0;
        for (var part = 1; part <= listings.length; part++) {
          final counts = listings[part];
          if (counts != null) partBefore[(season, part)] = total;
          if (counts == null || counts.length != 1) {
            total = 0;
            break;
          }
          total += counts.single;
        }
        if (total == 0) break;
        totals.add(total);
      }
      if (totals.length != 1) break;
      cumulative += totals.single;
      cumulativeBefore[season + 1] = cumulative;
    }

    // Only subtract a preceding run verified by both the declared count and
    // continuous episode numbers, with an explicit season + part in metadata.
    var prior = 0;
    if (split != null && split.part! > 1) {
      final previousRuns = <int>{};
      final previousParts = <int, Set<int>>{};
      for (var i = 0; i < pool.length; i++) {
        final anime = pool[i].anime;
        final part = DanmuSearchTerms.edition(anime.animeTitle).part;
        if (part == split.part) continue;
        final count = anime.episodeCount;
        final numbers = mainEpisodes[i].map((ep) => ep.parsedEpisodeNumber).toSet();
        if (count > 0 && mainEpisodes[i].length == count && numbers.length == count &&
            (part != null || mainEpisodes[i].every((e) =>
                e.parsedEpisodeNumber != null && e.matchesOrdinal(e.parsedEpisodeNumber!))) &&
            numbers.every((n) => n != null && n >= 1 && n <= count)) {
          if (part == null) {
            // A bare catalogue covering the requested absolute episode may
            // span both cours. It cannot be a predecessor of this episode.
            if (count < episodeNumber) previousRuns.add(count);
          } else if (part > 0) {
            (previousParts[part] ??= {}).add(count);
          }
        }
      }
      if (previousParts.isNotEmpty) {
        // All numbered parts are earlier than the requested one. Never
        // extrapolate across a gap or conflicting lengths from peer feeds.
        if (previousParts.length == split.part! - 1 &&
            previousParts.values.every((counts) => counts.length == 1)) {
          prior = previousParts.values.fold(0, (sum, counts) => sum + counts.single);
        }
      } else if (previousRuns.length == 1) {
        // Compatibility with catalogues combining two complete 12-episode
        // cours into a single 24-episode run before Part 3. The current
        // part's length says nothing about the preceding run.
        final count = previousRuns.single;
        if (split.part == 2 || (split.part == 3 && count == 24)) prior = count;
      }
    }
    if (inspectCour && observeRelease != null) {
      // With no verified offset, a complete local 1..N list cannot supply
      // E>N. Exclude that list only for the exact requested part when a
      // complete, explicitly labelled run on the same title proves E.
      final localOnly = <int>{};
      var absoluteRun = false;
      final requested = DanmuSearchTerms.cleanProviderTitle(primary);
      for (var i = 0; i < pool.length; i++) {
        final anime = pool[i].anime;
        final episodes = mainEpisodes[i];
        if (prior != 0 || episodes.length < 2 || episodeNumber <= episodes.length ||
            anime.episodeCount != episodesPerAnime[i].length ||
            DanmuSearchTerms.featureYear(anime.animeTitle) == null ||
            DanmuSearchTerms.cleanProviderTitle(anime.animeTitle) != requested ||
            DanmuSearchTerms.edition(anime.animeTitle).part != split!.part) {
          continue;
        }
        final start = episodes.first.labelledNumber;
        if (start == null || !episodes.indexed.every((entry) =>
            entry.$2.parsedEpisodeNumber == entry.$1 + 1 &&
            entry.$2.labelledNumber == start + entry.$1)) {
          continue;
        }
        if (start == 1) {
          localOnly.add(i);
        } else if (start > 1 && episodeNumber >= start &&
            episodeNumber < start + episodes.length) {
          absoluteRun = true;
        }
      }
      for (var i = 0; i < pool.length; i++) {
        if (!absoluteRun || !localOnly.contains(i)) {
          observeRelease(pool[i].anime.animeTitle);
        }
      }
    }
    final out = <DanmuEpisodeCandidate>[];
    final addedEpisodes = <String>{};
    for (var i = 0; i < pool.length; i++) {
      final episodes = mainEpisodes[i];
      if (episodes.isEmpty && !mergedRoot(i)) continue;
      if (singleMovie) {
        final hit = pool[i].anime;
        final tagged = DanmuSearchTerms.movieTag.hasMatch(hit.animeTitle) ||
            DanmuSearchTerms.filmType(types[i]);
        final ep = selectFeatureEpisode(episodes,
          catalogueTitle: hit.animeTitle,
          matchTitles: identities,
          verifiedFilmType: tagged,
          videoDurationSeconds: videoDurationSeconds,
        );
        if (ep == null || !addedEpisodes.add('${pool[i].server.url}|${ep.episodeId}')) {
          continue;
        }
        out.add(DanmuEpisodeCandidate(
          server: pool[i].server,
          episodeId: ep.episodeId,
          providerEpisodeNumber: ep.parsedEpisodeNumber,
          provider: hit.source,
          typeDescription: types[i],
          verifiedFeature: tagged,
          posterHintUrl: hit.posterHintUrl,
          label: '${hit.animeTitle} · ${ep.episodeTitle}',
          catalogId: hit.bangumiId,
          bangumiId: DanmuApiTransport.parseBangumiId(hit.bangumiId),
          bangumiTitle: hit.animeTitle,
          aliases: hit.aliases,
          episodeNumber: 1,
          durationMs: ep.durationMs,
        ));
        continue;
      }
      if (split != null && DanmuSearchTerms.edition(pool[i].anime.animeTitle).part != split.part) {
        continue;
      }
      final season = seasonOf[i] ?? 1;
      final rawName = pool[i].anime.animeTitle;
      // Reject a conflicting cut before it can become even a preview.
      bool editionAgrees(DanmuEpisodeInfo ep) =>
          DanmuSearchTerms.episodeEditionAgrees(rawName, ep.episodeTitle);
      final name = DanmuSearchTerms.cleanProviderTitle(rawName);
      final primary = DanmuSearchTerms.cleanProviderTitle(identities.firstOrNull ?? '');
      if (!DanmuSearchTerms.yearCompatible(rawName, requestedYear)) continue;
      final sameName = DanmuSearchTerms.sameFullTitle(name, primary);
      final merged = mergedRoot(i);
      if ((dual || localInput) && seasonRuns.entries.any((run) =>
          run.key < expectedSeason && run.value.length > 1)) {
        continue;
      }
      if (!singleMovie && split == null && expectedSeason != null &&
          season != expectedSeason && !merged) {
        // A named sequel can use a subtitle or volume instead of a season.
        final named = season == 1 &&
            DanmuSearchTerms.exactNamedSeason(rawName, primary, expectedSeason);
        if (!named && !(season == 1 && name == localized)) continue;
      }
      final part = DanmuSearchTerms.edition(rawName).part;
      if (context?.part != null && context!.part != part) continue;
      if (split == null && expectedSeason != null && (part ?? 1) > 1 &&
          context?.part == null && !sameName) {
        continue;
      }
      final partOffset = part == null ? 0 : partBefore[(season, part)];
      if ((dual || localInput) && (merged || season == expectedSeason) &&
          part == null && split == null) {
        final ep = DanmuEpisodeInfo.resolveNumbering(
          episodes: episodesPerAnime[i],
          season: expectedSeason,
          local: requiredLocalOrdinal ?? episodeNumber,
          absolute: dual ? episodeNumber : null,
          preceding: cumulativeBefore[expectedSeason],
          complete: context?.complete == true,
          merged: merged,
        );
        if (ep == null || !editionAgrees(ep) ||
            !addedEpisodes.add('${pool[i].server.url}|${ep.episodeId}')) {
          continue;
        }
        out.add(DanmuEpisodeCandidate(
          server: pool[i].server,
          episodeId: ep.episodeId,
          providerEpisodeNumber: ep.parsedEpisodeNumber,
          mappedOrdinal: true,
          provider: pool[i].anime.source,
          posterHintUrl: pool[i].anime.posterHintUrl,
          label: '$rawName · ${ep.episodeTitle}',
          catalogId: pool[i].anime.bangumiId,
          bangumiId: DanmuApiTransport.parseBangumiId(pool[i].anime.bangumiId),
          bangumiTitle: rawName,
          aliases: aliasesByTitle[(canonical(rawName), aliasYear(rawName))]!.toList(growable: false),
          episodeNumber: episodeNumber,
          durationMs: ep.durationMs,
        ));
        continue;
      }
      if (merged) continue;
      final offset = absolute && cumulativeBefore[season] != null && partOffset != null
          ? cumulativeBefore[season]! + partOffset
          : null;
      // An explicit season already gives a season-local episode number.
      // Only an unqualified absolute number can span different seasons.
      final predecessorConflict = seasonRuns.entries.any(
        (run) => run.key < season && run.value.length > 1,
      );
      // A complete split-cour identity can carry both ordinals without
      // a season number. Never override a contradictory verified prior run.
      final splitMapping = split != null && (part ?? 1) > 1 &&
          requiredLocalOrdinal != null && context?.absolute == episodeNumber &&
          context?.seasonEpisode == requiredLocalOrdinal;
      if (splitMapping && prior > 0 && episodeNumber - prior != requiredLocalOrdinal) {
        continue;
      }
      final verifiedOffset = splitMapping && context?.complete == true ||
          dual &&
          !predecessorConflict &&
          season == expectedSeason &&
          (offset != null
              ? episodeNumber - offset == requiredLocalOrdinal
              : context?.complete == true);
      if (dual && (predecessorConflict || offset != null && !verifiedOffset)) {
        continue;
      }
      final seasonLocal = verifiedOffset
          ? requiredLocalOrdinal
          : absolute
          ? offset == null
                ? 0
                : episodeNumber - offset
          : prior > 0 && episodeNumber > prior
              ? episodeNumber - prior
              : episodeNumber;
      DanmuEpisodeInfo? direct;
      if (absolute && offset != null && seasonLocal < 1) continue;
      final laterPart = (part ?? 0) > 1;
      // A later run starting at local E01 cannot prove an absolute ordinal,
      // even when the preceding catalogue is missing. Still check its labels.
      final localRun = absolute &&
          (offset != null ? offset > 0 : (laterPart || season > 1) && !sameName) &&
          episodes.any((item) => item.parsedEpisodeNumber == 1);
      final splitLocal = prior > 0 && episodeNumber > prior &&
          episodes.any((ep) => ep.matchesOrdinal(1));
      if (!localRun && !verifiedOffset && !splitLocal) {
        final hits = episodes.where((ep) => ep.matchesOrdinal(episodeNumber));
        if (hits.length > 1) continue;
        direct = hits.firstOrNull;
      }
      DanmuEpisodeInfo? local;
      // Animeko can number a cour locally from 1, while its labels retain
      // the absolute TV numbers. An explicit unique label beats an offset.
      var uniqueLabel = false;
      if (direct == null && (split != null || season > 1 ||
          (expectedSeason ?? 0) > 1 || laterPart)) {
        final labelled = episodes.where((ep) =>
            ep.parsedEpisodeNumber != null &&
            ep.parsedEpisodeNumber != episodeNumber &&
            ep.labelledNumber == episodeNumber);
        if (labelled.length == 1) {
          direct = labelled.single;
          uniqueLabel = true;
        }
      }
      if (seasonLocal >= 1 && direct == null) {
        final hits = episodes.where((ep) => ep.matchesOrdinal(seasonLocal));
        if (hits.length > 1) continue;
        local = hits.firstOrNull;
      }
      for (final ep in <DanmuEpisodeInfo?>[direct, local]) {
        if (ep == null || !editionAgrees(ep)) continue;
        // Conflicting SxxExx and metadata numbers need an actual mapping,
        // either a verified earlier run or a unique absolute episode label.
        if (requiredLocalOrdinal != null &&
            (ep.parsedEpisodeNumber != requiredLocalOrdinal ||
                !(verifiedOffset ||
                    uniqueLabel && (laterPart || dual) ||
                    prior > 0 &&
                        episodeNumber - prior == requiredLocalOrdinal))) {
          continue;
        }
        final key = '${pool[i].server.url}|${ep.episodeId}';
        final aliases = aliasesByTitle[(canonical(rawName), aliasYear(rawName))]!.toList(growable: false);
        final peer = direct != ep ? null : _courPeer(
          pool, episodesPerAnime, i, ep, episodeNumber, identities, aliases,
        );
        // A full alias and a unique absolute TV label identify the episode
        // on this feed alone. They do not authorize mapping a local peer.
        if (laterPart && split == null && !sameName &&
            ep.parsedEpisodeNumber != episodeNumber && peer == null &&
            !(absolute && partOffset != null && partOffset > 0 && local == ep) &&
            !(uniqueLabel && episodeNumber > episodes.length &&
                rawName.contains('【TV动画】') &&
                DanmuSearchTerms.namesCour(primary, rawName, pool[i].anime.aliases))) {
          continue;
        }
        if (!addedEpisodes.add(key)) continue;
        out.add(
          DanmuEpisodeCandidate(
            server: pool[i].server,
            episodeId: ep.episodeId,
            providerEpisodeNumber: ep.parsedEpisodeNumber,
            mappedOrdinal: dual || ep == local,
            confirmedLocalized: name == localized,
            provider: pool[i].anime.source,
            posterHintUrl: pool[i].anime.posterHintUrl,
            label: '${pool[i].anime.animeTitle} · ${ep.episodeTitle}',
            catalogId: pool[i].anime.bangumiId,
            bangumiId: DanmuApiTransport.parseBangumiId(pool[i].anime.bangumiId),
            bangumiTitle: pool[i].anime.animeTitle,
            aliases: aliases,
            courPeer: peer,
            episodeNumber: episodeNumber,
            durationMs: ep.durationMs,
          ),
        );
      }
    }
    return out;
  }

  // Narrow evidence for two TV catalogues of the very same numbered cour.
  // The existing resolver must already have selected the absolute label.
  // Never infer a part offset from a count or a list position alone.
  static DanmuEpisodeCandidate? _courPeer(
    List<({DanmuServer server, DanmuAnimeSearchResult anime})> pool,
    List<List<DanmuEpisodeInfo>> episodes,
    int index,
    DanmuEpisodeInfo anchor,
    int number,
    List<String> identities,
    List<String> aliases,
  ) {
    final entry = pool[index];
    final raw = entry.anime.animeTitle;
    const suffix = '【TV动画】from animeko';
    if (!raw.endsWith(suffix) || number <= episodes[index].length ||
        (DanmuSearchTerms.edition(raw).part ?? 0) < 2) {
      return null;
    }
    final release = raw.substring(0, raw.length - suffix.length);
    final primary = identities.firstOrNull ?? '';
    final namedByAlias = DanmuSearchTerms.namesCour(primary, raw, aliases);
    if (!RegExp(r'\((?:19|20)\d{2}\)$').hasMatch(release) ||
        (!identities.contains(DanmuSearchTerms.cleanProviderTitle(raw)) && !namedByAlias)) {
      return null;
    }
    final peers = <int>[];
    for (var i = 0; i < pool.length; i++) {
      if (i == index || pool[i].server.url != entry.server.url) continue;
      final title = pool[i].anime.animeTitle;
      if (title == raw) return null;
      if (title == '$release【TV动画】from dandan') peers.add(i);
    }
    if (peers.length != 1) return null;
    final peer = peers.single;
    final absolute = episodes[index];
    final local = episodes[peer];
    final n = absolute.length;
    if (n < 2 || entry.anime.episodeCount != n ||
        pool[peer].anime.episodeCount != local.length ||
        (local.length != n && local.length != n + 2)) {
      return null;
    }
    if (local.length > n &&
        (local[n].episodeTitle != '【dandan】 C1 Opening' ||
            local[n + 1].episodeTitle != '【dandan】 C2 Ending')) {
      return null;
    }
    final selected = absolute.indexOf(anchor);
    if (selected < 0) return null;
    final start = number - selected;
    if (start <= n) return null;
    final ids = <int>{};
    final left = <String>[];
    final right = <String>[];
    for (var i = 0; i < n; i++) {
      final a = absolute[i];
      final b = local[i];
      final prefixA = '【animeko】 第${start + i}话 ';
      final prefixB = '【dandan】 第${i + 1}话 ';
      if (a.episodeNumber != '${i + 1}' || b.episodeNumber != a.episodeNumber ||
          !ids.add(a.episodeId) || !ids.add(b.episodeId) ||
          !a.episodeTitle.startsWith(prefixA) || !b.episodeTitle.startsWith(prefixB)) {
        return null;
      }
      left.add(a.episodeTitle.substring(prefixA.length).trim());
      right.add(b.episodeTitle.substring(prefixB.length).trim());
    }

    // Require distinct, literal multiword anchors. Repeated or displaced
    // subtitles would allow more than one alignment, even on a complete list.
    final phrase = RegExp(r'^[A-Za-z]{2,}(?: [A-Za-z]{2,})+$');
    final generic = RegExp(
      r'\b(?:episode|chapter|part|opening|ending|preview|credits?|special|recap|title|unknown title|to be announced|finale|prologue|epilogue)\b',
      caseSensitive: false,
    );
    var matches = 0;
    for (var i = 0; i < n; i++) {
      final title = left[i];
      if (!right.contains(title)) continue;
      if (right[i] != title || left.lastIndexOf(title) != i ||
          right.lastIndexOf(title) != i) {
        return null;
      }
      if (title.length >= 10 && phrase.hasMatch(title) && !generic.hasMatch(title)) {
        matches++;
      }
    }
    if (matches < 2) return null;
    final hit = local[selected];
    final anime = pool[peer].anime;
    return DanmuEpisodeCandidate(
      server: entry.server,
      episodeId: hit.episodeId,
      label: '${anime.animeTitle} · ${hit.episodeTitle}',
      catalogId: anime.bangumiId,
      bangumiId: DanmuApiTransport.parseBangumiId(anime.bangumiId),
      bangumiTitle: anime.animeTitle,
      providerEpisodeNumber: hit.parsedEpisodeNumber,
      provider: anime.source,
      posterHintUrl: anime.posterHintUrl,
      aliases: aliases,
      episodeNumber: number,
      durationMs: hit.durationMs,
    );
  }

  Future<List<DanmuAnimeSearchResult>> searchAnime(
    String keyword, {
    DanmuManualQuery? query,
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
    final hasExt = targets.any((t) => DanmuRequestPolicy.isExternalEndpointUrl(t.url));
    final effLimit = _policy.searchDeadlineFor(targets);
    final limit = query != null && !hasExt && effLimit > const Duration(seconds: 8) ? const Duration(seconds: 8) : effLimit;
    final deadline = query?.cap(limit) ?? limit;
    final plan = DanmuSearchTerms.buildSearchPlan(trimmed, '', query?.aliases ?? const []);
    final words = {trimmed, ...plan.tier1, ...plan.tier2}.take(6);
    final outcomes = await Future.wait(targets.map((target) async {
      final hits = <DanmuAnimeSearchResult>[];
      final seen = <String>{};
      for (final word in words) {
        if (!_policy.isCurrent(generation) || query?.active == false) break;
        final budget = _policy.remainingBudget(startedAt, deadline, _policy.searchRequestTimeoutFor(target.url));
        var partial = false;
        final outcome = await _policy.guarded(
          generation, target, budget,
          (timeout) => _transport.searchAnimeOn(target, word, timeout: timeout,
              generation: generation, cancelled: query?.cancelled,
              onPartial: (timeout) {
                partial = true;
                if (query == null || !query.active) return;
                query.incompleteSearch = true;
                if (timeout) {
                  query.timedOut = true;
                } else {
                  query.failed = true;
                }
              }),
          incomplete: () => partial,
          run: query,
        );
        if (!_policy.isCurrent(generation) || query?.active == false) break;
        query?.observe(outcome, _policy.endpointBreakerSnapshot(target, manual: true));
        final batch = outcome.value;
        if (batch == null) break;
        final fresh = batch.where((h) => seen.add(h.bangumiId)).toList();
        hits.addAll(fresh);
        _emitBatch(target, fresh, onPartialResults);
        if (!partial && batch.any((hit) => DanmuSearchTerms.manualMatch(
            trimmed, hit.animeTitle, hit.typeDescription) ||
            (query == null && word == DanmuSearchTerms.subtitleRoot(trimmed) &&
                DanmuSearchTerms.sameFullTitle(word, DanmuSearchTerms.baseTitleOf(hit.animeTitle))))) {
          break;
        }
      }
      return hits;
    }));
    if (!_policy.isCurrent(generation) || query?.active == false) {
      query?.failed = true;
      return const <DanmuAnimeSearchResult>[];
    }
    final out = <DanmuAnimeSearchResult>[];
    final seen = <String>{};
    for (var i = 0; i < targets.length; i++) {
      for (final result in outcomes[i]) {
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
    DanmuManualQuery? query,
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
      query?.cap(_policy.episodeRequestTimeout) ?? _policy.episodeRequestTimeout,
      (timeout) => _transport.fetchEpisodesOn(target, trimmed,
          timeout: timeout, cancelled: query?.cancelled),
      run: query,
    );
    query?.observe(outcome, _policy.endpointBreakerSnapshot(target, manual: true));
    if (query != null) return outcome.value ?? const <DanmuEpisodeInfo>[];
    if (outcome.errorCode == 'http_403' || outcome.errorCode == 'http_404' ||
        outcome.errorCode == 'parse_error') {
      throw FormatException('分集目录请求失败 (${outcome.errorCode})');
    }
    return outcome.value ?? const <DanmuEpisodeInfo>[];
  }
}
