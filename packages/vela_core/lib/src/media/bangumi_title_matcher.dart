import 'dart:async';

import 'package:meta/meta.dart';

import '../text/text_similarity.dart';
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
    this.aliases = const <String>[],
    this.coverUrl,
  });

  final int id;
  final String name;
  final String nameCn;

  /// Bangumi subject type (`2` = Anime).
  final int type;
  final List<String> aliases;
  final String? coverUrl;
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
    this.confidenceThreshold = defaultConfidenceThreshold,
    this.minRequestInterval = const Duration(milliseconds: 650),
    DateTime Function()? clock,
    this._sleeper,
  })  : _overrideStore = overrideStore ?? InMemoryManualTitleOverrideStore(),
        _clock = clock ?? DateTime.now;

  final BangumiSearchClient _client;
  static const defaultConfidenceThreshold = 0.78;
  final ManualTitleOverrideStore _overrideStore;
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
  final _disposeSignal = Completer<void>();
  bool get _disposed => _disposeSignal.isCompleted;

  /// Synchronous best-effort snapshot (manual override > cached Bangumi >
  /// filename fallback). Never blocks playback startup.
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
      seasonNumber: claims.seasonNumber,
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

    // 1. User manual override always wins (even for SP/OVA).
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

    // 2. SP / OVA / Extra strictly fall back to original filename without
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
    if (cleanQuery.runes.length < 2 || _disposed) {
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
      seasonNumber: claims.seasonNumber,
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
      seasonNumber: claims.seasonNumber,
      folderQuery: folderQuery,
      excludedSubjectId: excludedSubjectId,
      coverInspection: coverInspection,
    );
    final future = coverInspection == null
        ? _inFlight.putIfAbsent(cacheKey, lookup)
        : lookup();

    final resolved = await future;

    // Re-check manual override in case the user renamed while network ran.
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

  /// Deterministic confidence scorer exposed for direct verification.
  static double scoreCandidate({
    required String cleanQuery,
    required BangumiSubjectCandidate candidate,
    int? querySeasonNumber,
  }) {
    if (candidate.type != 2 && candidate.type != 0) return 0.0;
    final cn = candidate.nameCn.trim();
    // The live API leaves `name_cn` empty for many valid subjects (for
    // example 428735 and 454684), so an empty translation must fall back to
    // the original name/aliases instead of rejecting the candidate.
    if (isMergedTitle(cn) || isMergedTitle(candidate.name)) {
      return 0.0;
    }

    final normalizedQuery = _normalizeSymbols(cleanQuery);
    final subtitle = _comparisonSubtitle(normalizedQuery);
    final hasSeriesPrefix = subtitle != normalizedQuery;
    final qNorm = _normalizeForCompare(subtitle);
    if (qNorm.isEmpty) return 0.0;

    final names = <String>[
      cn,
      candidate.name,
      ...candidate.aliases,
    ];

    final primaryNames = [cn, candidate.name];
    final concatenation = !_ampersandOrAnd.hasMatch(normalizedQuery) &&
        primaryNames.any((title) {
          final parts = _normalizeSymbols(title).split('&');
          return parts.length > 1 && parts.every((part) => part.trim().isNotEmpty) &&
              parts.any((part) => _normalizeForCompare(
                hasSeriesPrefix ? part.replaceFirst(_bangDreamPrefix, '') : part,
              ) == qNorm);
        });
    var best = 0.0;
    int? cSeason;
    for (final rawName in names) {
      if (rawName.trim().isEmpty || isMergedTitle(rawName)) continue;
      final name = _normalizeSymbols(rawName).trim();
      cSeason ??= MediaTitleSanitizer.extractSeasonHint(name);
      final baseName = name.replaceFirst(_seasonSuffix, '');
      for (final title in {name, baseName}) {
        final scoredTitle = hasSeriesPrefix
            ? title.replaceFirst(_bangDreamPrefix, '')
            : title;
        final score = _stringSimilarity(qNorm, _normalizeForCompare(scoredTitle));
        if (score > best) best = score;
      }
    }

    final qSeason =
        querySeasonNumber ?? MediaTitleSanitizer.extractSeasonHint(cleanQuery);
    if (qSeason != null && qSeason >= 2) {
      if (cSeason == null || cSeason != qSeason) {
        best -= 0.35;
      }
    } else if (cSeason != null && cSeason >= 2) {
      best -= 0.35;
    }

    return (best - (concatenation ? 0.25 : 0)).clamp(0.0, 1.0);
  }

  static bool isMergedTitle(String title) =>
      _normalizeSymbols(title).contains('//');

  Future<_SeriesMatchResult> _enqueueLookup({
    required String cacheKey,
    required String cleanQuery,
    required int? seasonNumber,
    required String? folderQuery,
    required int? excludedSubjectId,
    required Completer<void>? coverInspection,
  }) {
    final completer = Completer<_SeriesMatchResult>();
    _serialTail = _serialTail.then((_) async {
      try {
        final subtitle = _comparisonSubtitle(cleanQuery);
        final queries = <String>{
          if (excludedSubjectId != null && subtitle.isNotEmpty) subtitle,
          cleanQuery,
          if (excludedSubjectId == null && folderQuery != null &&
              subtitle == cleanQuery)
            folderQuery,
        };
        var result = _SeriesMatchResult.miss;
        for (final query in queries) {
          // Keep a stage/season inferred from the filename when using the
          // directory as an alternate spelling of the series title.
          result = await _lookupQuery(
            query,
            query == subtitle ? cleanQuery : query,
            query == folderQuery ? seasonNumber ?? 1 : seasonNumber,
            excludedSubjectId,
            coverInspection,
          );
          if (result.isMatched || coverInspection?.isCompleted == true) break;
        }
        if (!_disposed && (result.isMatched || coverInspection == null)) {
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
        if (coverInspection == null) _inFlight.remove(cacheKey);
      }
    });
    return completer.future;
  }

  Future<_SeriesMatchResult> _lookupQuery(
    String query,
    String scoringTitle,
    int? seasonNumber,
    int? excludedSubjectId,
    Completer<void>? coverInspection,
  ) async {
    if (_disposed || coverInspection?.isCompleted == true) {
      return _SeriesMatchResult.miss;
    }
    final lastRequest = _lastRequestFinishedAt;
    if (lastRequest != null && minRequestInterval > Duration.zero) {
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
    final candidates = await (client is AbortableBangumiSearchClient
        ? client.searchAnime(query, abortTrigger: coverInspection?.future)
        : client.searchAnime(query));
    _lastRequestFinishedAt = _clock();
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

  static String? _folderFallbackQuery(String locator, String cleanQuery) {
    final path = locator.trim().replaceAll('\\', '/');
    final separator = path.lastIndexOf('/');
    if (separator <= 0 || path.contains('://')) return null;
    final parent = MediaTitleSanitizer.stripDirectory(path.substring(0, separator));
    if (parent.contains(':')) return null;
    final query = MediaTitleSanitizer.sanitizeForNetworkQuery(parent);
    final normalized = _normalizeForCompare(query);
    if (normalized.runes.length < 2 ||
        normalized == _normalizeForCompare(cleanQuery) ||
        const {
          'download', 'downloads', 'video', 'videos', 'anime', 'animation',
          'media', 'tv', 'movies', 'desktop', '动漫', '动画', '新番', '番剧', '视频',
        }.contains(normalized)) {
      return null;
    }
    return query;
  }

  static final _seasonSuffix = RegExp(
    r'(?:(?:[\s_\-]+(?:season\s*[2-9]|[2-9](?:nd|rd|th)\s+season|part\s*[12]))'
    r'|(?:\s*第\s*[1-9一二三四五六七八九]\s*[季期部]))+[\s.!！。]*$',
    caseSensitive: false,
  );

  static final _bangDreamPrefix = RegExp(
    r'^bang\s+dream(?:!+\s*|\s+|$)',
    caseSensitive: false,
  );
  static final _ampersandOrAnd = RegExp(r'&|\band\b', caseSensitive: false);

  static String _comparisonSubtitle(String title) {
    final subtitle = title.replaceFirst(_bangDreamPrefix, '').trim();
    return subtitle.isEmpty ? title : subtitle;
  }

  static String _normalizeSymbols(String input) => input
      .replaceAllMapped(
        RegExp(r'[！-～]'),
        (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0),
      )
      .replaceAll(RegExp('[‘’]'), "'")
      .replaceAll(RegExp('[“”]'), '"')
      .replaceAll('　', ' ')
      .replaceAll(RegExp(r'!+'), '!');

  static String _normalizeForCompare(String input) {
    return _normalizeSymbols(input)
        .toLowerCase()
        .replaceAll(RegExp(r'[\s\-_~·・:：,，\.。!！\?？\(\)（）\[\]【】「」『』]+'), '')
        .trim();
  }

  static double _stringSimilarity(String a, String b) {
    if (a == b) return 0.98;
    if (a.isEmpty || b.isEmpty) return 0.0;

    final shorter = a.length <= b.length ? a : b;
    final longer = a.length <= b.length ? b : a;
    if (longer.contains(shorter)) {
      final ratio = shorter.length / longer.length;
      if (shorter.length >= 2 && ratio >= 0.6) {
        return 0.80 + 0.15 * ratio;
      }
    }

    if (a.length < 2 || b.length < 2) {
      return 0.0;
    }

    return bigramDice(textBigrams(a), a.length - 1, textBigrams(b), b.length - 1);
  }

  void dispose() {
    if (!_disposed) _disposeSignal.complete();
  }
}

