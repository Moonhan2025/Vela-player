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
  });

  static const _SeriesMatchResult miss = _SeriesMatchResult();

  final int? subjectId;
  final String? nameCn;
  final String? originalTitle;
  final String? coverUrl;
  final List<String> aliases;
  final double confidence;

  bool get isMatched =>
      subjectId != null && nameCn != null && nameCn!.trim().isNotEmpty;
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
    this.confidenceThreshold = 0.78,
    this.minRequestInterval = const Duration(milliseconds: 650),
    DateTime Function()? clock,
    Future<void> Function(Duration)? sleeper,
  })  : _overrideStore = overrideStore ?? InMemoryManualTitleOverrideStore(),
        _clock = clock ?? DateTime.now,
        _sleeper = sleeper ?? Future<void>.delayed;

  final BangumiSearchClient _client;
  final ManualTitleOverrideStore _overrideStore;
  final double confidenceThreshold;
  final Duration minRequestInterval;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _sleeper;

  /// Keyed by folder, normalized title, season and fallback query so episodes
  /// can share a lookup while mixed folders keep distinct matches.
  final Map<String, _SeriesMatchResult> _seriesCache =
      <String, _SeriesMatchResult>{};
  final Map<String, Future<_SeriesMatchResult>> _inFlight =
      <String, Future<_SeriesMatchResult>>{};

  Future<void> _serialTail = Future<void>.value();
  DateTime? _lastRequestFinishedAt;
  bool _disposed = false;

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
  Future<MediaDisplayInfo> resolve({
    required String identityKey,
    required String rawPathOrFileName,
    String? seriesFolderKey,
  }) async {
    final claims = MediaTitleSanitizer.parseFilename(rawPathOrFileName);

    // 1. User manual override always wins (even for SP/OVA).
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

    final cleanQuery =
        MediaTitleSanitizer.sanitizeForNetworkQuery(claims.cleanSeriesTitle);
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
    if (cached != null) {
      return cached.isMatched
          ? _buildBangumiInfo(
              identityKey: identityKey,
              seriesFolderKey: seriesFolderKey,
              claims: claims,
              match: cached,
            )
          : MediaDisplayInfo.filenameFallback(
              identityKey: identityKey,
              rawPathOrFileName: rawPathOrFileName,
              seriesFolderKey: seriesFolderKey,
              claims: claims,
            );
    }

    final future = _inFlight.putIfAbsent(
      cacheKey,
      () => _enqueueLookup(
        cacheKey: cacheKey,
        cleanQuery: cleanQuery,
        seasonNumber: claims.seasonNumber,
        folderQuery: folderQuery,
      ),
    );

    final resolved = await future;

    // Re-check manual override in case the user renamed while network ran.
    final manualAfter = _overrideStore.getManualTitle(identityKey)?.trim();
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
    if (cn.isEmpty) return 0.0;

    final qNorm = _normalizeForCompare(cleanQuery);
    if (qNorm.isEmpty) return 0.0;

    final names = <String>[
      cn,
      candidate.name,
      ...candidate.aliases,
    ];

    var best = 0.0;
    int? cSeason;
    for (final rawName in names) {
      final name = rawName.trim().replaceAllMapped(
        RegExp(r'[０-９]'),
        (digit) => String.fromCharCode(digit[0]!.codeUnitAt(0) - 0xfee0),
      );
      cSeason ??= MediaTitleSanitizer.extractSeasonHint(name);
      final baseName = name.replaceFirst(_seasonSuffix, '');
      for (final title in {rawName, baseName}) {
        final score = _stringSimilarity(qNorm, _normalizeForCompare(title));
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

    return best.clamp(0.0, 1.0);
  }

  Future<_SeriesMatchResult> _enqueueLookup({
    required String cacheKey,
    required String cleanQuery,
    required int? seasonNumber,
    required String? folderQuery,
  }) {
    final completer = Completer<_SeriesMatchResult>();
    _serialTail = _serialTail.then((_) async {
      try {
        var result = await _lookupQuery(cleanQuery, seasonNumber);
        if (!result.isMatched && folderQuery != null && !_disposed) {
          // Keep a stage/season inferred from the filename when using the
          // directory as an alternate spelling of the series title.
          result = await _lookupQuery(folderQuery, seasonNumber ?? 1);
        }
        if (!_disposed) _seriesCache[cacheKey] = result;
        completer.complete(result);
      } catch (_) {
        // Network/parse errors degrade silently to filename fallback without
        // permanently poisoning the series cache.
        _lastRequestFinishedAt = _clock();
        completer.complete(_SeriesMatchResult.miss);
      } finally {
        _inFlight.remove(cacheKey);
      }
    });
    return completer.future;
  }

  Future<_SeriesMatchResult> _lookupQuery(String query, int? seasonNumber) async {
    if (_disposed) return _SeriesMatchResult.miss;
    final lastRequest = _lastRequestFinishedAt;
    if (lastRequest != null && minRequestInterval > Duration.zero) {
      final remaining = minRequestInterval - _clock().difference(lastRequest);
      if (remaining > Duration.zero) await _sleeper(remaining);
    }
    if (_disposed) return _SeriesMatchResult.miss;

    final candidates = await _client.searchAnime(query);
    _lastRequestFinishedAt = _clock();
    BangumiSubjectCandidate? bestCandidate;
    var bestScore = 0.0;
    for (final candidate in candidates) {
      final score = scoreCandidate(
        cleanQuery: query,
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
    return MediaDisplayInfo(
      identityKey: identityKey,
      seriesFolderKey: seriesFolderKey,
      primaryTitle: match.nameCn!,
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

  static String _normalizeForCompare(String input) {
    return input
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
    _disposed = true;
  }
}

