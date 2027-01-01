import 'dart:async';

import 'package:meta/meta.dart';

import '../danmaku/danmaku_text_converter.dart';
import 'manual_bangumi_series_binding.dart';
import 'media_display_info.dart';

/// Candidate subject returned by Bangumi search API (`/v0/search/subjects` or
/// `/search/subject/{keywords}?type=2`).
@immutable
class BangumiSubjectCandidate {
  const BangumiSubjectCandidate({
    required this.id,
    required this.name,
    required this.nameCn,
    this.type = 2,
    this.episodeCount,
    this.aliases = const <String>[],
    this.coverUrl,
    this.score,
    this.rank,
  });

  final int id;
  final String name;
  final String nameCn;

  /// Bangumi subject type (`2` = Anime).
  final int type;
  final int? episodeCount;
  final List<String> aliases;
  final String? coverUrl;
  final double? score;
  final int? rank;
}

/// Pluggable network adapter implemented in `apps/vela_desktop`.
///
/// Must ONLY receive clean, path-free keywords from [BangumiTitleMatcher].
abstract interface class BangumiSearchClient {
  Future<List<BangumiSubjectCandidate>> searchAnime(String cleanKeyword);
}

abstract interface class AbortableBangumiSearchClient implements BangumiSearchClient {
  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
  });
}

/// Persistent storage contract for user manual title overrides.
abstract interface class ManualTitleOverrideStore {
  String? getManualTitle(String identityKey);

  Future<void> setManualTitle(String identityKey, String? customTitle);
}

/// In-memory override store suitable for unit tests and ephemeral runs.
class InMemoryManualTitleOverrideStore implements ManualTitleOverrideStore {
  final Map<String, String> _overrides = <String, String>{};

  @override
  String? getManualTitle(String identityKey) => _overrides[identityKey];

  @override
  Future<void> setManualTitle(String identityKey, String? customTitle) async {
    final trimmed = customTitle?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _overrides.remove(identityKey);
    } else {
      _overrides[identityKey] = trimmed;
    }
  }
}

@immutable
class _SeriesMatchResult {
  const _SeriesMatchResult({
    this.subjectId,
    this.nameCn,
    this.originalTitle,
    this.coverUrl,
    this.aliases = const <String>[],
    this.confidence = 0.0,
    this.failureReason,
  });

  static const _SeriesMatchResult miss = _SeriesMatchResult(
    failureReason: 'no_confident_bangumi_match',
  );

  final int? subjectId;
  final String? nameCn;
  final String? originalTitle;
  final String? coverUrl;
  final List<String> aliases;
  final double confidence;
  final String? failureReason;

  bool get isMatched => subjectId != null;
}

/// Asynchronous, low-frequency, serial Bangumi `name_cn` matcher with:
/// - strict path-stripping privacy guard,
/// - SP / OVA / Extra fallback protection,
/// - same-folder + clean-title series cache & in-flight deduplication,
/// - highest-priority user manual title overrides.
class BangumiTitleMatcher {
  BangumiTitleMatcher({
    required this._client,
    ManualTitleOverrideStore? overrideStore,
    this.manualBindingStore,
    this.confidenceThreshold = defaultConfidenceThreshold,
    this.minRequestInterval = const Duration(milliseconds: 650),
    DateTime Function()? clock,
    this._sleeper,
  })  : _overrideStore = overrideStore ?? InMemoryManualTitleOverrideStore(),
        _clock = clock ?? DateTime.now;

  final BangumiSearchClient _client;
  static const defaultConfidenceThreshold = 0.78;
  final ManualTitleOverrideStore _overrideStore;
  final ManualBangumiSeriesBindingStore? manualBindingStore;
  final double confidenceThreshold;
  final Duration minRequestInterval;
  final DateTime Function() _clock;
  final Future<void> Function(Duration)? _sleeper;

  /// Keyed by folder, normalized title, season and fallback query so episodes
  /// can share a lookup while mixed folders keep distinct matches.
  final Map<String, _SeriesMatchResult> _seriesCache =
      <String, _SeriesMatchResult>{};
  final Map<String, Future<_SeriesMatchResult>> _inFlight =
      <String, Future<_SeriesMatchResult>>{};

  Future<void> _serialTail = Future<void>.value();
  DateTime? _lastRequestFinishedAt;
  int _cacheEpoch = 0;

  // Share raw candidates only. Season, exclusions and scores belong to the
  // individual caller. One cancelled card cannot abort another card's query.
  final _coverRequests = <String, ({
    Completer<void> cancel, Set<Completer<void>> users,
    Future<List<BangumiSubjectCandidate>> result,
  })>{};
  final _recentQueries = <String, (DateTime, List<BangumiSubjectCandidate>)>{};

  Future<List<BangumiSubjectCandidate>> _coverSearch(
      String query, Completer<void> owner) async {
    final key = query.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final hit = _recentQueries[key];
    if (hit != null && _clock().difference(hit.$1) < const Duration(seconds: 20)) {
      return hit.$2;
    }
    final epoch = _cacheEpoch;
    final job = _coverRequests.putIfAbsent(key, () {
      final cancel = Completer<void>();
      final client = _client;
      final result = client is AbortableBangumiSearchClient
          ? client.searchAnime(query, abortTrigger: cancel.future)
          : client.searchAnime(query);
      return (cancel: cancel, users: <Completer<void>>{}, result: result);
    });
    job.users.add(owner);
    try {
      final result = await Future.any([job.result,
        owner.future.then((_) => const <BangumiSubjectCandidate>[])]);
      if (epoch == _cacheEpoch && !owner.isCompleted && !_disposed) {
        if (_recentQueries.length >= 96) _recentQueries.remove(_recentQueries.keys.first);
        _recentQueries[key] = (_clock(), result);
      }
      return result;
    } finally {
      job.users.remove(owner);
      if (job.users.isEmpty && _coverRequests[key] == job) {
        _coverRequests.remove(key);
        if (!job.cancel.isCompleted) job.cancel.complete();
      }
    }
  }
  final _disposeSignal = Completer<void>();
  bool get _disposed => _disposeSignal.isCompleted;

  /// Clears the in-memory automatic series lookup cache so subsequent
  /// resolutions re-evaluate against updated manual bindings or remote results.
  void clearSeriesCache() {
    _cacheEpoch++;
    _recentQueries.clear();
    for (final job in _coverRequests.values) {
      if (!job.cancel.isCompleted) job.cancel.complete();
    }
    _coverRequests.clear();
    _seriesCache.clear();
    _inFlight.clear();
  }

  /// Synchronous best-effort snapshot (manual override > manual series binding
  /// > cached Bangumi > filename fallback). Never blocks playback startup.
  MediaDisplayInfo resolveImmediate({
    required String identityKey,
    required String rawPathOrFileName,
    String? seriesFolderKey,
  }) {
    final claims = MediaTitleSanitizer.parseFilename(rawPathOrFileName);
    final manual = _overrideStore.getManualTitle(identityKey)?.trim();
    if (manual != null && manual.isNotEmpty) {
      return MediaDisplayInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        primaryTitle: manual,
        originalFileName: claims.rawFileName,
        source: DisplayTitleSource.manualOverride,
        confidence: 1.0,
        episodeNumber: claims.episodeNumber,
        isSpecialOrExtra: claims.isSpecialOrExtra,
        claims: claims,
      );
    }

    final manualSeries = _lookupManualSeriesBinding(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
      claims: claims,
    );
    if (manualSeries != null) {
      return _buildManualSeriesBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        binding: manualSeries,
      );
    }

    if (claims.isSpecialOrExtra) {
      return MediaDisplayInfo.filenameFallback(
        identityKey: identityKey,
        rawPathOrFileName: rawPathOrFileName,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
      );
    }

    final cacheKey = _buildSeriesCacheKey(
      seriesFolderKey: seriesFolderKey,
      cleanTitle: claims.cleanSeriesTitle,
      seasonNumber: claims.seasonNumber ?? _parentSeason(rawPathOrFileName),
      folderQuery: _folderFallbackQuery(rawPathOrFileName, claims.cleanSeriesTitle),
    );
    final cached = _seriesCache[cacheKey];
    if (cached != null && cached.isMatched) {
      return _buildBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        match: cached,
      );
    }

    return MediaDisplayInfo.filenameFallback(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
      claims: claims,
    );
  }

  /// Resolves [MediaDisplayInfo] asynchronously using the serial low-frequency
  /// Bangumi queue when no manual override or cache entry applies.
  /// A [coverInspection] resolves artwork metadata independently of display
  /// overrides and can be cancelled when the user starts playback.
  Future<MediaDisplayInfo> resolve({
    required String identityKey,
    required String rawPathOrFileName,
    String? seriesFolderKey,
    int? excludedSubjectId,
    Completer<void>? coverInspection,
  }) async {
    final claims = MediaTitleSanitizer.parseFilename(rawPathOrFileName);

    // 1. User manual episode title override wins (when not inspecting cover).
    final manual = coverInspection == null
        ? _overrideStore.getManualTitle(identityKey)?.trim()
        : null;
    if (manual != null && manual.isNotEmpty) {
      return MediaDisplayInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        primaryTitle: manual,
        originalFileName: claims.rawFileName,
        source: DisplayTitleSource.manualOverride,
        confidence: 1.0,
        episodeNumber: claims.episodeNumber,
        isSpecialOrExtra: claims.isSpecialOrExtra,
        claims: claims,
      );
    }

    // 2. Series-scoped manual Bangumi binding wins even for SP/OVA or cover
    // inspection without hitting automatic search.
    final manualSeries = _lookupManualSeriesBinding(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
      claims: claims,
    );
    if (manualSeries != null) {
      return _buildManualSeriesBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        binding: manualSeries,
      );
    }

    // 3. SP / OVA / Extra strictly fall back to original filename without
    // hitting Bangumi.
    if (claims.isSpecialOrExtra) {
      return MediaDisplayInfo.filenameFallback(
        identityKey: identityKey,
        rawPathOrFileName: rawPathOrFileName,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
      );
    }

    final cleanQuery = MediaTitleSanitizer.sanitizeForNetworkQuery(
      _normalizeSymbols(claims.cleanSeriesTitle),
    );
    if (!canAutoMatch(cleanQuery) || _disposed) {
      return MediaDisplayInfo.filenameFallback(
        identityKey: identityKey,
        rawPathOrFileName: rawPathOrFileName,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
      );
    }

    final folderQuery = _folderFallbackQuery(rawPathOrFileName, cleanQuery);
    final cacheKey = _buildSeriesCacheKey(
      seriesFolderKey: seriesFolderKey,
      cleanTitle: cleanQuery,
      seasonNumber: claims.seasonNumber ?? _parentSeason(rawPathOrFileName),
      folderQuery: folderQuery,
    );

    final cached = _seriesCache[cacheKey];
    if (cached != null &&
        excludedSubjectId == null &&
        !cached.isMatched &&
        coverInspection == null) {
      return MediaDisplayInfo.filenameFallback(
        identityKey: identityKey,
        rawPathOrFileName: rawPathOrFileName,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        failureReason: cached.failureReason,
      );
    }
    if (cached != null &&
        excludedSubjectId == null &&
        cached.isMatched &&
        (coverInspection == null || cached.coverUrl != null)) {
      return _buildBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        match: cached,
      );
    }

    if (cached != null && cached.subjectId == excludedSubjectId) {
      _seriesCache.remove(cacheKey);
    }
    Future<_SeriesMatchResult> lookup() => _enqueueLookup(
      cacheKey: cacheKey,
      cleanQuery: cleanQuery,
      seasonNumber: claims.seasonNumber ?? _parentSeason(rawPathOrFileName),
      folderQuery: folderQuery,
      excludedSubjectId: excludedSubjectId,
      coverInspection: coverInspection,
    );
    final future = coverInspection == null
        ? _inFlight.putIfAbsent(cacheKey, lookup)
        : lookup();

    final resolved = await future;

    // Re-check manual override and series binding in case the user edited
    // while network ran.
    final manualAfter = coverInspection == null
        ? _overrideStore.getManualTitle(identityKey)?.trim()
        : null;
    if (manualAfter != null && manualAfter.isNotEmpty) {
      return MediaDisplayInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        primaryTitle: manualAfter,
        originalFileName: claims.rawFileName,
        source: DisplayTitleSource.manualOverride,
        confidence: 1.0,
        episodeNumber: claims.episodeNumber,
        isSpecialOrExtra: claims.isSpecialOrExtra,
        claims: claims,
      );
    }

    final manualSeriesAfter = _lookupManualSeriesBinding(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
      claims: claims,
    );
    if (manualSeriesAfter != null) {
      return _buildManualSeriesBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        binding: manualSeriesAfter,
      );
    }

    if (resolved.isMatched) {
      return _buildBangumiInfo(
        identityKey: identityKey,
        seriesFolderKey: seriesFolderKey,
        claims: claims,
        match: resolved,
      );
    }

    return MediaDisplayInfo.filenameFallback(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
      claims: claims,
      failureReason: resolved.failureReason,
    );
  }

  /// Persists (or clears when null/empty) a user manual title override and
  /// returns the immediately effective [MediaDisplayInfo].
  Future<MediaDisplayInfo> setManualTitle({
    required String identityKey,
    required String rawPathOrFileName,
    required String? customTitle,
    String? seriesFolderKey,
  }) async {
    await _overrideStore.setManualTitle(identityKey, customTitle);
    return resolveImmediate(
      identityKey: identityKey,
      rawPathOrFileName: rawPathOrFileName,
      seriesFolderKey: seriesFolderKey,
    );
  }

  static final _generic = RegExp(
    r'^(?:(?:s(?:eason)?|r|e(?:p(?:isode)?)?|part|cour|ncop|nced|sp|ova|oad|ex|pv|bd|cm|op|ed)'
    r'\d*|s\d+e\d+|\d+p?|[a-f0-9]{8}|bluray|bdrip|hevc|h26[45]|x26[45]|webdl|webrip|'
    r'movie|specials?|extras?|recap|menu|劇場版|剧场版|特典|动画|動畫|未命名番剧|'
    r'第[一二三四五六七八九十\d]+(?:部分|季|集|期|部)|[上下]半(?:部分?|段)?)$',
    caseSensitive: false,
  );

  static final _nonWord = RegExp(r'[^\p{L}\p{N}]', unicode: true);
  static final _shortAscii = RegExp(r'^[a-z0-9]{1,3}$');
  static final _letter = RegExp(r'\p{L}', unicode: true);

  /// Apply to every automatic probe, including directory and cache fallback.
  /// Explicit user searches and manual bindings bypass this gate.
  static bool canAutoMatch(String title) {
    final stem = _normalizeForCompare(title).replaceAll(_nonWord, '');
    return stem.runes.length >= 2 && !_generic.hasMatch(stem) &&
        !_shortAscii.hasMatch(stem) && _letter.hasMatch(stem);
  }

  /// Deterministic confidence scorer exposed for direct verification.
  static double scoreCandidate({
    required String cleanQuery,
    required BangumiSubjectCandidate candidate,
    int? querySeasonNumber,
  }) {
    if (!canAutoMatch(cleanQuery) || (candidate.type != 2 && candidate.type != 0)) {
      return 0.0;
    }
    final cn = candidate.nameCn.trim();
    // The live API leaves `name_cn` empty for many valid subjects (for
    // example 428735 and 454684), so an empty translation must fall back to
    // the original name/aliases instead of rejecting the candidate.
    if (isMergedTitle(cn) || isMergedTitle(candidate.name)) {
      return 0.0;
    }

    final normalizedQuery = _normalizeVersionSymbols(cleanQuery);
    final queryVersions = _versions(normalizedQuery);
    final candidateVersions = <String>{};
    final subtitle = _comparisonSubtitle(normalizedQuery);
    final hasSeriesPrefix = subtitle != normalizedQuery;
    final qNorm = _normalizeForCompare(subtitle, symbolsNormalized: true);
    if (qNorm.isEmpty) return 0.0;

    final queryBigrams = _PreparedBigrams.tryCreate(qNorm);
    final split = MediaTitleSanitizer.splitMixedScriptTitle(cleanQuery);
    final splitSpacedNorm = split == null
        ? ''
        : _normalizeForCompare(split.spacedFullTitle);
    final splitSpacedBigrams = splitSpacedNorm.isEmpty
        ? null
        : _PreparedBigrams.tryCreate(splitSpacedNorm);
    final splitCjkNorm =
        split == null ? '' : _normalizeForCompare(split.cjkSegment);
    final splitCjkBigrams =
        splitCjkNorm.isEmpty ? null : _PreparedBigrams.tryCreate(splitCjkNorm);
    final splitLatinNorm =
        split == null ? '' : _normalizeForCompare(split.latinSegment);
    final splitLatinBigrams = splitLatinNorm.isEmpty
        ? null
        : _PreparedBigrams.tryCreate(splitLatinNorm);

    bool matchesAnyAmpersandPart(String title) {
      if (_matchesAmpersandPart(title, qNorm, hasSeriesPrefix)) return true;
      if (split == null) return false;
      return (splitCjkNorm.isNotEmpty &&
              _matchesAmpersandPart(title, splitCjkNorm, false)) ||
          (splitLatinNorm.isNotEmpty &&
              _matchesAmpersandPart(title, splitLatinNorm, false));
    }

    final concatenation =
        !_ampersandOrAnd.hasMatch(normalizedQuery) &&
        (matchesAnyAmpersandPart(cn) || matchesAnyAmpersandPart(candidate.name));

    var best = 0.0;
    int? cSeason;

    void scoreCandidateForm(String form) {
      final scorePrimary = _scoreTitleVariant(
        qNorm,
        queryBigrams,
        form,
        symbolsNormalized: true,
      );
      if (scorePrimary > best) best = scorePrimary;

      if (split == null) return;

      if (splitSpacedNorm.isNotEmpty) {
        final scoreSpaced = _scoreTitleVariant(
          splitSpacedNorm,
          splitSpacedBigrams,
          form,
          symbolsNormalized: true,
        );
        if (scoreSpaced > best) best = scoreSpaced;
      }

      if (splitCjkNorm.isNotEmpty) {
        final scoreCjk = _scoreSplitCjkVariant(
          splitCjkNorm,
          splitCjkBigrams,
          form,
        );
        if (scoreCjk > best) best = scoreCjk;
      }

      if (splitLatinNorm.isNotEmpty) {
        final scoreLatin = _scoreSplitLatinVariant(
          splitLatinNorm,
          splitLatinBigrams,
          form,
        );
        if (scoreLatin > best) best = scoreLatin;
      }
    }

    void scoreRawName(String rawName, {required bool alreadyTrimmed}) {
      final trimmedRaw = alreadyTrimmed ? rawName : rawName.trim();
      if (trimmedRaw.isEmpty || isMergedTitle(trimmedRaw)) return;
      final name = _normalizeVersionSymbols(trimmedRaw);
      final trimmedName = name.length == trimmedRaw.length
          ? name
          : name.trim();
      candidateVersions.addAll(_versions(trimmedName));
      cSeason ??= MediaTitleSanitizer.extractSeasonHint(trimmedName);

      scoreCandidateForm(
        hasSeriesPrefix
            ? trimmedName.replaceFirst(_bangDreamPrefix, '')
            : trimmedName,
      );

      final baseName = trimmedName.replaceFirst(_seasonWithSubtitle, '')
          .replaceFirst(_seasonSuffix, '');
      if (baseName != trimmedName) {
        scoreCandidateForm(
          hasSeriesPrefix
              ? baseName.replaceFirst(_bangDreamPrefix, '')
              : baseName,
        );
      }
    }

    scoreRawName(cn, alreadyTrimmed: true);
    scoreRawName(candidate.name, alreadyTrimmed: false);
    // A primary title may have franchise-level aliases from another season.
    // Keep explicit primary seasons authoritative when the work itself matches.
    final primarySeason = cSeason;
    final exactPrimary = [cn, candidate.name].any((name) =>
        _normalizeForCompare(name) == qNorm);
    final aliases = candidate.aliases;
    for (var i = 0; i < aliases.length; i++) {
      final rawAlias = aliases[i];
      scoreRawName(rawAlias, alreadyTrimmed: false);
      if (rawAlias.contains('、') || rawAlias.contains('；')) {
        for (final part in rawAlias.split(_compoundAliasSplit)) {
          scoreRawName(part, alreadyTrimmed: false);
        }
      }
    }

    if (best < defaultConfidenceThreshold) {
      final simplifiedQuery = DanmakuTextConverter.convert(
        cleanQuery,
        DanmakuScriptMode.toSimplified,
      );
      final simplifiedCn = DanmakuTextConverter.convert(
        cn,
        DanmakuScriptMode.toSimplified,
      );
      final simplifiedName = DanmakuTextConverter.convert(
        candidate.name,
        DanmakuScriptMode.toSimplified,
      );
      var aliasesChanged = false;
      final simplifiedAliases = <String>[];
      for (final rawAlias in aliases) {
        final converted = DanmakuTextConverter.convert(
          rawAlias,
          DanmakuScriptMode.toSimplified,
        );
        if (converted != rawAlias) aliasesChanged = true;
        if (converted.contains('、') || converted.contains('；')) {
          for (final part in converted.split(_compoundAliasSplit)) {
            final trimmedPart = part.trim();
            if (trimmedPart.isNotEmpty) simplifiedAliases.add(trimmedPart);
          }
        } else {
          simplifiedAliases.add(converted);
        }
      }
      final changed = simplifiedQuery != cleanQuery ||
          simplifiedCn != cn ||
          simplifiedName != candidate.name ||
          aliasesChanged;
      if (changed) {
        final simplifiedScore = scoreCandidate(
          cleanQuery: simplifiedQuery,
          candidate: BangumiSubjectCandidate(
            id: candidate.id,
            name: simplifiedName,
            nameCn: simplifiedCn,
            type: candidate.type,
            aliases: simplifiedAliases,
            coverUrl: candidate.coverUrl,
          ),
          querySeasonNumber: querySeasonNumber,
        );
        if (simplifiedScore > best) best = simplifiedScore;
      }
    }

    final unrelatedAlias = exactPrimary && (querySeasonNumber ?? 1) == 1 &&
        primarySeason == null && cSeason != null && !aliases.any((name) =>
          MediaTitleSanitizer.extractSeasonHint(name) != null &&
          _normalizeForCompare(name).contains(qNorm));
    final resolvedCSeason = unrelatedAlias ? null : cSeason;
    final namedEdition = queryVersions.contains('root-a') || queryVersions.contains('re');
    if (queryVersions.length != candidateVersions.length ||
        !queryVersions.containsAll(candidateVersions)) {
      return best * .4;
    }
    final qSeason =
        querySeasonNumber ?? MediaTitleSanitizer.extractSeasonHint(normalizedQuery);
    if (qSeason != null && qSeason >= 2) {
      // Treat an explicit ordinal alias as evidence only for the same full
      // stem. A missing season on the primary name is not a contradiction.
      final stem = _seasonStem(cleanQuery);
      if (stem.length >= 4 && (primarySeason == null || primarySeason == qSeason)) {
        for (final form in [cn, candidate.name, ...aliases]) {
          if (_aliasSeason(form) == qSeason && _seasonStem(form) == stem) {
            return concatenation ? .70 : .97;
          }
        }
      }
      if (resolvedCSeason == null && exactPrimary && split != null &&
          split.cjkSegment.length >= 2 && split.latinSegment.length >= 6 &&
          split.latinSegment.trim().contains(' ') && !concatenation) {
        return .94;
      }
      if (resolvedCSeason != qSeason && !(namedEdition && resolvedCSeason == null)) {
        best -= 0.35;
      }
    } else if (resolvedCSeason != null && resolvedCSeason >= 2 &&
        !(namedEdition && qSeason == null)) {
      best -= 0.35;
    }

    return (best - (concatenation ? 0.25 : 0)).clamp(0.0, 1.0);
  }

  static bool isMergedTitle(String title) {
    final len = title.length;
    var prevSlash = false;
    for (var i = 0; i < len; i++) {
      final c = title.codeUnitAt(i);
      final isSlash = c == 0x2F || c == 0xFF0F;
      if (isSlash && prevSlash) return true;
      prevSlash = isSlash;
    }
    return false;
  }

  static bool _matchesAmpersandPart(
    String title,
    String qNorm,
    bool hasSeriesPrefix,
  ) {
    if (!title.contains('&') && !title.contains('＆')) return false;
    final parts = _normalizeSymbols(title).split('&');
    if (parts.length <= 1) return false;
    for (var i = 0; i < parts.length; i++) {
      if (parts[i].trim().isEmpty) return false;
    }
    for (var i = 0; i < parts.length; i++) {
      final part = hasSeriesPrefix
          ? parts[i].replaceFirst(_bangDreamPrefix, '')
          : parts[i];
      if (_normalizeForCompare(part, symbolsNormalized: true) == qNorm) {
        return true;
      }
    }
    return false;
  }

  static final _ordinal = RegExp(
      r'\b(first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d{1,2}(?:st|nd|rd|th))\s+season\b',
      caseSensitive: false);
  static int? _aliasSeason(String name) {
    final ordinal = _ordinal.firstMatch(name)?[1]?.toLowerCase();
    if (ordinal == null) return MediaTitleSanitizer.extractSeasonHint(name);
    const words = ['first', 'second', 'third', 'fourth', 'fifth',
        'sixth', 'seventh', 'eighth', 'ninth', 'tenth'];
    return words.contains(ordinal) ? words.indexOf(ordinal) + 1 :
        int.tryParse(ordinal.substring(0, ordinal.length - 2));
  }

  static String _seasonStem(String name) => _normalizeForCompare(
      name.replaceAll('½', '1/2').replaceAll(_ordinal, '')
        .replaceAll(RegExp(r'[(（](?:19|20)\d\d[)）]'), '')
        .trim().replaceFirst(_seasonSuffix, ''));

  static final _rootA = RegExp(r'√\s*A\b|\bRoot\s+A\b', caseSensitive: false);
  static final _edition = RegExp(
    r'[\s.:\-](re)(?=$|[\s.:\-]|\d)|'
    r'(?:^|[\s.:\-])(ova|oad|sp)(?=$|[\s.:\-]|\d)|'
    r'\b(?:part|cour)\s*(\d+)\b',
    caseSensitive: false,
  );

  static String _normalizeVersionSymbols(String title) =>
      _normalizeSymbols(MediaTitleSanitizer.normalizeTitleSymbols(title))
          .replaceAll(_rootA, ' Root A');

  static Set<String> _versions(String title) => {
    if (MediaTitleSanitizer.hasMovieHint(title)) 'movie',
    if (_rootA.hasMatch(title)) 'root-a',
    for (final m in RegExp(r'第\s*(\d+)\s*(?:部分|クール)').allMatches(title))
      'part-${m[1]}',
    if (RegExp(r'特[别別]篇|番外篇').hasMatch(title)) 'sp',
    for (final m in _edition.allMatches(title))
      if (m[1] != null)
        m[1]!.toLowerCase()
      else if (m[2] != null)
        m[2]!.toLowerCase()
      else
        'part-${m[3]}',
  };

  static double _scoreTitleVariant(
    String qNorm,
    _PreparedBigrams? queryBigrams,
    String candidateTitle, {
    bool symbolsNormalized = false,
  }) {
    final bNorm = _normalizeForCompare(
      candidateTitle,
      symbolsNormalized: symbolsNormalized,
    );
    if (qNorm == bNorm) return 0.98;
    if (bNorm.isEmpty) return 0.0;

    final qLen = qNorm.length;
    final bLen = bNorm.length;
    final shorter = qLen <= bLen ? qNorm : bNorm;
    final longer = qLen <= bLen ? bNorm : qNorm;
    if (longer.contains(shorter)) {
      final ratio = shorter.length / longer.length;
      // A common franchise prefix alone cannot identify a subtitle.
      if (shorter.length < 6 || ratio < .82 || longer.startsWith(shorter)) {
        return .7 * ratio;
      }
      return 0.80 + 0.15 * ratio;
    }

    if (queryBigrams == null || bLen < 2) return 0.0;
    return queryBigrams.diceWith(bNorm);
  }

  static double _scoreSplitCjkVariant(
    String cjkNorm,
    _PreparedBigrams? cjkBigrams,
    String candidateTitle,
  ) {
    final bNorm = _normalizeForCompare(candidateTitle, symbolsNormalized: true);
    if (bNorm.isEmpty) return 0.0;
    if (cjkNorm.runes.length >= 4) {
      return _scoreTitleVariant(
        cjkNorm,
        cjkBigrams,
        candidateTitle,
        symbolsNormalized: true,
      );
    }
    if (cjkNorm == bNorm) return 0.95;
    return _scoreTitleVariant(
          cjkNorm,
          cjkBigrams,
          candidateTitle,
          symbolsNormalized: true,
        ) *
        0.85;
  }

  static double _scoreSplitLatinVariant(
    String latinNorm,
    _PreparedBigrams? latinBigrams,
    String candidateTitle,
  ) {
    final bNorm = _normalizeForCompare(candidateTitle, symbolsNormalized: true);
    if (bNorm.isEmpty) return 0.0;
    if (latinNorm == bNorm) return 0.96;
    final len = latinNorm.length;
    if (len <= 3) return 0.0;
    if (len <= 5) {
      if (latinBigrams == null || bNorm.length < 2) return 0.0;
      final dice = latinBigrams.diceWith(bNorm);
      return dice > 0.70 ? 0.70 : dice;
    }
    return _scoreTitleVariant(
      latinNorm,
      latinBigrams,
      candidateTitle,
      symbolsNormalized: true,
    );
  }

  Future<_SeriesMatchResult> _enqueueLookup({
    required String cacheKey,
    required String cleanQuery,
    required int? seasonNumber,
    required String? folderQuery,
    required int? excludedSubjectId,
    required Completer<void>? coverInspection,
  }) {
    final completer = Completer<_SeriesMatchResult>();
    final epoch = _cacheEpoch;
    Future<void> run() async {
      try {
        final subtitle = _comparisonSubtitle(cleanQuery);
        final generatedCandidates =
            MediaTitleSanitizer.buildSearchCandidates(cleanQuery);
        final queries = <String>[];
        void addQuery(String q) {
          if (queries.length >= 4 || queries.contains(q) || !canAutoMatch(q)) return;
          queries.add(q);
        }

        if (excludedSubjectId != null && subtitle.isNotEmpty) {
          addQuery(subtitle);
        }
        for (final candidateQuery in generatedCandidates) {
          addQuery(candidateQuery);
        }
        final base = cleanQuery.replaceFirst(_numberedSeason, '').trim();
        if (base != cleanQuery && base.length >= 2) addQuery(base);
        if (excludedSubjectId == null &&
            _versions(_normalizeVersionSymbols(cleanQuery)).isEmpty &&
            folderQuery != null &&
            subtitle == cleanQuery) {
          addQuery(folderQuery);
        }
        var result = _SeriesMatchResult.miss;
        for (final query in queries) {
          // Keep a stage/season inferred from the filename when using the
          // directory as an alternate spelling of the series title.
          result = await _lookupQuery(
            query,
            query == folderQuery || query == base ? query : cleanQuery,
            seasonNumber,
            excludedSubjectId,
            coverInspection,
          );
          if (result.isMatched || coverInspection?.isCompleted == true) break;
        }
        if (!_disposed &&
            epoch == _cacheEpoch &&
            (result.isMatched || coverInspection == null)) {
          _seriesCache[cacheKey] = result;
        }
        completer.complete(result);
      } catch (_) {
        // Network/parse errors degrade silently to filename fallback without
        // permanently poisoning the series cache.
        _lastRequestFinishedAt = _clock();
        completer.complete(const _SeriesMatchResult(
          failureReason: 'bangumi_search_failed',
        ));
      } finally {
        if (coverInspection == null &&
            identical(_inFlight[cacheKey], completer.future)) {
          _inFlight.remove(cacheKey);
        }
      }
    }
    if (coverInspection == null) {
      _serialTail = _serialTail.then((_) => run());
    } else {
      // The HTTP adapter bounds concurrent starts across cover searches.
      unawaited(run());
    }
    return completer.future;
  }

  Future<_SeriesMatchResult> _lookupQuery(
    String query,
    String scoringTitle,
    int? seasonNumber,
    int? excludedSubjectId,
    Completer<void>? coverInspection, {
    bool allowTranslation = true,
  }) async {
    if (_disposed || coverInspection?.isCompleted == true) {
      return _SeriesMatchResult.miss;
    }
    final lastRequest = _lastRequestFinishedAt;
    if (coverInspection == null && lastRequest != null && minRequestInterval > Duration.zero) {
      final remaining = minRequestInterval - _clock().difference(lastRequest);
      if (remaining > Duration.zero) {
        final pause = Completer<void>();
        final sleeper = _sleeper;
        final timer = sleeper == null ? Timer(remaining, pause.complete) : null;
        try {
          await Future.any([
            sleeper?.call(remaining) ?? pause.future,
            _disposeSignal.future,
            ?coverInspection?.future,
          ]);
        } finally {
          timer?.cancel();
        }
      }
    }
    if (_disposed || coverInspection?.isCompleted == true) {
      return _SeriesMatchResult.miss;
    }

    final client = _client;
    final candidates = coverInspection != null
        ? await _coverSearch(query, coverInspection)
        : await client.searchAnime(query);
    if (coverInspection == null) _lastRequestFinishedAt = _clock();
    if (coverInspection?.isCompleted == true) return _SeriesMatchResult.miss;
    BangumiSubjectCandidate? bestCandidate;
    var bestScore = 0.0;
    for (final candidate in candidates) {
      if (candidate.id == excludedSubjectId) continue;
      final score = scoreCandidate(
        cleanQuery: scoringTitle,
        candidate: candidate,
        querySeasonNumber: seasonNumber,
      );
      if (score > bestScore) {
        bestScore = score;
        bestCandidate = candidate;
      }
    }
    if (bestCandidate == null || bestScore < confidenceThreshold) {
      // Some :re subjects lack the English alias. Use an exact, unversioned
      // alias only to translate the query, never as the sequel's subject.
      if (allowTranslation && _reSuffix.hasMatch(scoringTitle)) {
        final base = scoringTitle.replaceFirst(_reSuffix, '').trim();
        for (final candidate in candidates) {
          final cn = MediaTitleSanitizer.sanitizeForNetworkQuery(candidate.nameCn);
          if (cn.length < 2 || cn == base ||
              scoreCandidate(cleanQuery: base, candidate: candidate) < .98) {
            continue;
          }
          return _lookupQuery(cn, '$cn:re', seasonNumber, excludedSubjectId,
              coverInspection, allowTranslation: false);
        }
      }
      return _SeriesMatchResult.miss;
    }

    final originalTitle = bestCandidate.name.trim();
    return _SeriesMatchResult(
      subjectId: bestCandidate.id,
      coverUrl: MediaDisplayInfo.normalizeCoverUrl(bestCandidate.coverUrl),
      nameCn: bestCandidate.nameCn.trim(),
      originalTitle: originalTitle.isEmpty ? null : originalTitle,
      aliases: List<String>.unmodifiable(
        bestCandidate.aliases
            .map((alias) => alias.trim())
            .where((alias) => alias.isNotEmpty),
      ),
      confidence: bestScore,
    );
  }

  ManualBangumiSeriesBinding? _lookupManualSeriesBinding({
    required String identityKey,
    required String rawPathOrFileName,
    required String? seriesFolderKey,
    required FilenameMediaClaims claims,
  }) {
    final store = manualBindingStore;
    if (store == null) return null;
    final fallbackLocator = identityKey.trim().isNotEmpty
        ? identityKey
        : rawPathOrFileName;
    final candidates = ManualBangumiSeriesBinding.candidateScopeKeys(
      seriesFolderKey: seriesFolderKey,
      normalizedSeriesTitle: claims.cleanSeriesTitle,
      fallbackLocatorKey: fallbackLocator,
    );
    for (final key in candidates) {
      final binding = store.getManualBangumiBinding(key);
      if (binding != null) return binding;
    }
    return null;
  }

  MediaDisplayInfo _buildManualSeriesBangumiInfo({
    required String identityKey,
    required String? seriesFolderKey,
    required FilenameMediaClaims claims,
    required ManualBangumiSeriesBinding binding,
  }) {
    final primary = binding.displayTitle.isNotEmpty
        ? binding.displayTitle
        : (claims.cleanSeriesTitle.isNotEmpty
            ? claims.cleanSeriesTitle
            : claims.rawFileName);
    final orig = binding.bangumiOriginalTitle.trim();
    return MediaDisplayInfo(
      identityKey: identityKey,
      seriesFolderKey: seriesFolderKey,
      primaryTitle: primary,
      originalFileName: claims.rawFileName,
      source: DisplayTitleSource.bangumiMatched,
      bangumiSubjectId: binding.bangumiSubjectId,
      coverUrl: MediaDisplayInfo.normalizeCoverUrl(binding.bangumiCoverUrl),
      originalTitle: orig.isEmpty ? null : orig,
      confidence: 1.0,
      episodeNumber: claims.episodeNumber,
      isSpecialOrExtra: claims.isSpecialOrExtra,
      claims: claims,
    );
  }

  MediaDisplayInfo _buildBangumiInfo({
    required String identityKey,
    required String? seriesFolderKey,
    required FilenameMediaClaims claims,
    required _SeriesMatchResult match,
  }) {
    final matchedName = match.nameCn?.trim() ?? '';
    final originalTitle = match.originalTitle?.trim() ?? '';
    return MediaDisplayInfo(
      identityKey: identityKey,
      seriesFolderKey: seriesFolderKey,
      primaryTitle: matchedName.isNotEmpty
          ? matchedName
          : originalTitle.isNotEmpty
              ? originalTitle
              : claims.cleanSeriesTitle,
      originalFileName: claims.rawFileName,
      source: DisplayTitleSource.bangumiMatched,
      bangumiSubjectId: match.subjectId,
      coverUrl: match.coverUrl,
      originalTitle: match.originalTitle,
      alternateTitles: match.aliases,
      confidence: match.confidence,
      episodeNumber: claims.episodeNumber,
      isSpecialOrExtra: claims.isSpecialOrExtra,
      claims: claims,
    );
  }

  static String _buildSeriesCacheKey({
    required String? seriesFolderKey,
    required String cleanTitle,
    required int? seasonNumber,
    required String? folderQuery,
  }) {
    final normalizedTitle = _normalizeForCompare(cleanTitle);
    final folder = seriesFolderKey?.trim().toLowerCase() ?? '';
    return 'f:$folder|q:$normalizedTitle|s:${seasonNumber ?? 1}'
        '|a:${_normalizeForCompare(folderQuery ?? '')}';
  }

  static int? _parentSeason(String locator) {
    if (locator.contains('://')) return null;
    final parts = locator.split(RegExp(r'[/\\]'));
    if (parts.length < 2) return null;
    return MediaTitleSanitizer.extractSeasonHint(parts[parts.length - 2]);
  }

  static String? _folderFallbackQuery(String locator, String cleanQuery) {
    final path = locator.trim().replaceAll('\\', '/');
    final separator = path.lastIndexOf('/');
    if (separator <= 0 || path.contains('://')) return null;
    final parent = MediaTitleSanitizer.stripDirectory(path.substring(0, separator));
    if (parent.contains(':')) return null;
    if (parent.startsWith('[')) return null;
    final query = MediaTitleSanitizer.sanitizeForNetworkQuery(parent);
    final normalized = _normalizeForCompare(query);
    if (RegExp(r'^(?:r[12]|s(?:eason)?\d{1,2}|第[一二三四五六七八九\d]+季)$')
            .hasMatch(normalized) ||
        !canAutoMatch(query) ||
        normalized == _normalizeForCompare(cleanQuery) ||
        const {
          'download', 'downloads', 'video', 'videos', 'anime', 'animation',
          'media', 'tv', 'movies', 'desktop', '动漫', '动画', '新番', '番剧', '视频',
        }.contains(normalized)) {
      return null;
    }
    return query;
  }

  static final _seasonWithSubtitle = RegExp(
    r'(?:\s*:?\s+season\s*\d{1,2}|\s*第[一二三四五六七八九\d]+季)\s+[-–—].+$',
    caseSensitive: false,
  );
  static final _numberedSeason = RegExp(
    r'\s+s(?:eason\s*)?\d{1,2}$', caseSensitive: false,
  );
  static final _reSuffix = RegExp(r'[\s:]+re$', caseSensitive: false);

  static final _seasonSuffix = RegExp(
    r'(?:(?:[\s_\-]+(?:s(?:eason\s*)?[2-9]|[2-9](?:nd|rd|th)\s+season|part\s*[12]|II?I?|IV|VI{0,3}|IX|X))'
    r'|(?:\s*第\s*[1-9一二三四五六七八九]\s*[季期部]))+[\s.!！。]*$',
    caseSensitive: false,
  );

  static final _bangDreamPrefix = RegExp(
    r'^bang\s+dream(?:!+\s*|\s+|$)',
    caseSensitive: false,
  );
  static final _ampersandOrAnd = RegExp(r'&|\band\b', caseSensitive: false);
  static final _compoundAliasSplit = RegExp(r'[、；]+');

  static final _compareStripRegex = RegExp(
    r'[\s\-_~·・:：,，\.。!！\?？\(\)（）\[\]【】「」『』]+',
  );
  static final _fullwidthSymbolsRegex = RegExp(r'[！-～]');
  static final _singleQuotesRegex = RegExp('[‘’]');
  static final _doubleQuotesRegex = RegExp('[“”]');
  static final _multiBangRegex = RegExp(r'!+');

  static String _comparisonSubtitle(String title) {
    final subtitle = title.replaceFirst(_bangDreamPrefix, '').trim();
    return subtitle.isEmpty ? title : subtitle;
  }

  static String _normalizeSymbols(String input) {
    final len = input.length;
    if (len == 0) return input;
    var needsEdit = false;
    var prevBang = false;
    for (var i = 0; i < len; i++) {
      final c = input.codeUnitAt(i);
      if ((c >= 0xFF01 && c <= 0xFF5E) ||
          c == 0x2018 ||
          c == 0x2019 ||
          c == 0x201C ||
          c == 0x201D ||
          c == 0x3000) {
        needsEdit = true;
        break;
      }
      if (c == 0x21) {
        if (prevBang) {
          needsEdit = true;
          break;
        }
        prevBang = true;
      } else {
        prevBang = false;
      }
    }
    if (!needsEdit) return input;

    final out = StringBuffer();
    prevBang = false;
    for (var i = 0; i < len; i++) {
      var c = input.codeUnitAt(i);
      if (c >= 0xFF01 && c <= 0xFF5E) {
        c -= 0xFEE0;
      } else if (c == 0x2018 || c == 0x2019) {
        c = 0x27;
      } else if (c == 0x201C || c == 0x201D) {
        c = 0x22;
      } else if (c == 0x3000) {
        c = 0x20;
      }
      if (c == 0x21) {
        if (prevBang) continue;
        prevBang = true;
      } else {
        prevBang = false;
      }
      out.writeCharCode(c);
    }
    return out.toString();
  }

  static String _normalizeForCompare(
    String input, {
    bool symbolsNormalized = false,
  }) {
    final len = input.length;
    if (len == 0) return '';

    final out = StringBuffer();
    var allClean = symbolsNormalized;
    for (var i = 0; i < len; i++) {
      var c = input.codeUnitAt(i);
      if (!symbolsNormalized) {
        if (c >= 0xFF01 && c <= 0xFF5E) {
          c -= 0xFEE0;
        } else if (c == 0x2018 || c == 0x2019) {
          c = 0x27;
        } else if (c == 0x201C || c == 0x201D) {
          c = 0x22;
        } else if (c == 0x3000) {
          c = 0x20;
        }
      }

      if (c >= 0x41 && c <= 0x5A) {
        c += 32;
        allClean = false;
      } else if (_isCompareStripChar(c)) {
        allClean = false;
        continue;
      } else if (c >= 0x80 && !_isKnownCaselessNonAscii(c)) {
        return _normalizeForCompareSlow(
          symbolsNormalized ? input : _normalizeSymbolsSlow(input),
        );
      }
      out.writeCharCode(c);
    }
    if (allClean) return input;
    return out.toString();
  }

  static bool _isCompareStripChar(int c) {
    if (c <= 0x20) {
      return c == 0x20 || (c >= 0x09 && c <= 0x0D);
    }
    if (c < 0x80) {
      return c == 0x21 || // !
          c == 0x28 || // (
          c == 0x29 || // )
          c == 0x2C || // ,
          c == 0x2D || // -
          c == 0x2E || // .
          c == 0x3A || // :
          c == 0x3F || // ?
          c == 0x5B || // [
          c == 0x5D || // ]
          c == 0x5F || // _
          c == 0x7E; // ~
    }
    return c == 0x00A0 ||
        c == 0x00B7 ||
        c == 0x1680 ||
        (c >= 0x2000 && c <= 0x200A) ||
        c == 0x2028 ||
        c == 0x2029 ||
        c == 0x202F ||
        c == 0x205F ||
        c == 0x3000 ||
        c == 0x3002 ||
        c == 0x300C ||
        c == 0x300D ||
        c == 0x300E ||
        c == 0x300F ||
        c == 0x3010 ||
        c == 0x3011 ||
        c == 0x30FB ||
        c == 0xFEFF ||
        c == 0xFF01 ||
        c == 0xFF08 ||
        c == 0xFF09 ||
        c == 0xFF0C ||
        c == 0xFF1A ||
        c == 0xFF1F;
  }

  static bool _isKnownCaselessNonAscii(int c) {
    return (c >= 0x4E00 && c <= 0x9FFF) || // CJK Unified
        (c >= 0x3040 && c <= 0x30FF) || // Hiragana & Katakana
        (c >= 0x3400 && c <= 0x4DBF) || // CJK Ext A
        (c >= 0xAC00 && c <= 0xD7AF) || // Hangul
        (c >= 0xF900 && c <= 0xFAFF) || // CJK Compatibility
        c == 0x2018 ||
        c == 0x2019 ||
        c == 0x201C ||
        c == 0x201D ||
        (c >= 0x3001 && c <= 0x303F);
  }

  static String _normalizeSymbolsSlow(String input) => input
      .replaceAllMapped(
        _fullwidthSymbolsRegex,
        (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0),
      )
      .replaceAll(_singleQuotesRegex, "'")
      .replaceAll(_doubleQuotesRegex, '"')
      .replaceAll('　', ' ')
      .replaceAll(_multiBangRegex, '!');

  static String _normalizeForCompareSlow(String symbolsNormalized) =>
      symbolsNormalized.toLowerCase().replaceAll(_compareStripRegex, '').trim();

  void dispose() {
    clearSeriesCache();
    if (!_disposed) _disposeSignal.complete();
  }
}

final class _PreparedBigrams {
  _PreparedBigrams._(this._slotByBigram, this._targetCounts, this._seenCounts, this._total)
    : _keys = null;

  _PreparedBigrams._small(this._keys, this._targetCounts, this._seenCounts, this._total)
    : _slotByBigram = null;

  final Map<int, int>? _slotByBigram;
  final List<int>? _keys;
  final List<int> _targetCounts;
  final List<int> _seenCounts;
  final int _total;

  static _PreparedBigrams? tryCreate(String text) {
    final len = text.length;
    if (len < 2) return null;
    final total = len - 1;
    if (total <= 12) {
      final keys = <int>[];
      final counts = <int>[];
      for (var i = 0; i < total; i++) {
        final key = (text.codeUnitAt(i) << 16) | text.codeUnitAt(i + 1);
        var found = false;
        for (var j = 0; j < keys.length; j++) {
          if (keys[j] == key) {
            counts[j]++;
            found = true;
            break;
          }
        }
        if (!found) {
          keys.add(key);
          counts.add(1);
        }
      }
      return _PreparedBigrams._small(
        keys,
        counts,
        List<int>.filled(keys.length, 0),
        total,
      );
    }

    final slotByBigram = <int, int>{};
    final counts = <int>[];
    for (var i = 0; i < total; i++) {
      final key = (text.codeUnitAt(i) << 16) | text.codeUnitAt(i + 1);
      final slot = slotByBigram[key];
      if (slot == null) {
        slotByBigram[key] = counts.length;
        counts.add(1);
      } else {
        counts[slot]++;
      }
    }
    return _PreparedBigrams._(
      slotByBigram,
      counts,
      List<int>.filled(counts.length, 0),
      total,
    );
  }

  double diceWith(String other) {
    final otherTotal = other.length - 1;
    final denominator = _total + otherTotal;
    if (denominator <= 0) return 0.0;

    final seen = _seenCounts;
    for (var i = 0; i < seen.length; i++) {
      seen[i] = 0;
    }

    var intersection = 0;
    final keys = _keys;
    if (keys != null) {
      final kLen = keys.length;
      for (var i = 0; i < otherTotal; i++) {
        final key = (other.codeUnitAt(i) << 16) | other.codeUnitAt(i + 1);
        for (var j = 0; j < kLen; j++) {
          if (keys[j] == key) {
            if (seen[j] < _targetCounts[j]) {
              seen[j]++;
              intersection++;
            }
            break;
          }
        }
      }
    } else {
      final map = _slotByBigram!;
      for (var i = 0; i < otherTotal; i++) {
        final key = (other.codeUnitAt(i) << 16) | other.codeUnitAt(i + 1);
        final slot = map[key];
        if (slot != null && seen[slot] < _targetCounts[slot]) {
          seen[slot]++;
          intersection++;
        }
      }
    }
    return (2.0 * intersection) / denominator;
  }
}

