import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmaku_parser.dart';
import 'danmu_api_models.dart';
import 'danmu_request_policy.dart' show DanmuRateLimitException, DanmuTlsException;
import 'danmu_search_terms.dart';
import 'danmu_stream_guard.dart';

/// The last observer to leave closes the underlying request. A cancelled
/// dialog cannot cancel a matching preload.
final class _PendingSearch {
  final abort = Completer<void>();
  late final Future<List<DanmuAnimeSearchResult>> result;
  int observers = 0;
  DanmuPartialEvidence? evidence;
  bool partial = false;
  bool timedOut = false;
}

/// Borrows the sidecar client's HTTP connection pool.
class DanmuApiTransport {
  DanmuApiTransport(this._client, {this._endpointFor});

  final http.Client _client;
  final String Function(String)? _endpointFor;
  String _endpoint(String url) => _endpointFor?.call(url) ?? url;

  static const Map<String, String> _jsonGetHeaders = <String, String>{
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  static const Map<String, String> _jsonPostHeaders = <String, String>{
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  Future<bool> probeHealth(String primary, {
    bool requireApi = true,
    void Function()? onRateLimited,
  }) async {
    try {
      final resp = await _sendUri(Uri.parse('$primary/api/v2/favorite/list'), requireApi ? const Duration(milliseconds: 1500) : const Duration(seconds: 5), followRedirects: false);
      if (resp.statusCode == 429) onRateLimited?.call();
      // Remote dandanplay-compatible providers may omit the favorites API.
      if (!requireApi && resp.statusCode == 404) return true;
      if (resp.statusCode != 200) return false;
      final data = await DanmakuParser.decodeJson(resp.bodyBytes, allowMalformed: false);
      return data is List || (data is Map &&
          (data['favorites'] is List || data['success'] == true ||
           (!requireApi && data['animes'] is List)));
    } catch (_) {
      return false;
    }
  }

  static int? parseBangumiId(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  static const Duration _defaultAdminTimeout = Duration(seconds: 4);
  static final RegExp _safeErrorCodePattern =
      RegExp(r'^[a-zA-Z0-9_.:-]{1,64}$');

  Future<http.Response> _sendUri(
    Uri uri,
    Duration? timeout, {
    bool post = false,
    bool followRedirects = true,
    Future<void>? cancelled,
    Map<String, String>? headers,
    Map<String, Object?>? body,
  }) async {
    try {
      final abort = Completer<void>();
      final request = http.AbortableRequest(post ? 'POST' : 'GET', uri, abortTrigger: abort.future)
        ..followRedirects = followRedirects
        ..headers.addAll(headers ?? (post ? _jsonPostHeaders : _jsonGetHeaders));
      if (post) request.body = jsonEncode(body ?? const <String, Object?>{});
      return await DanmuStreamGuard.read(
        _client.send(request), abort: abort, timeout: timeout, cancelled: cancelled,
      );
    } on TimeoutException {
      throw TimeoutException('Sidecar request timed out', timeout);
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    } on http.ClientException {
      throw http.ClientException('Sidecar request failed');
    } on TlsException {
      throw DanmuTlsException();
    } on IOException {
      throw http.ClientException('Sidecar network failure');
    }
  }

  // Preserve the breaker's distinction between a miss and a failed call.
  // Never propagate request URLs, keywords, response bodies or socket details.
  Future<List<T>> _request<T>(
    String url,
    Duration? timeout,
    FutureOr<List<T>> Function(Uint8List) parse, {
    Future<void>? cancelled,
    bool Function()? isCurrent,
    Map<String, Object?>? body,
  }) async {
    final Uri uri;
    try {
      uri = Uri.parse(url);
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    }
    var stale = false;
    cancelled?.then((_) => stale = true);
    final resp = await _sendUri(
      uri,
      timeout,
      post: body != null,
      cancelled: cancelled,
      body: body,
    );
    if (resp.statusCode == 408 || resp.statusCode == 504) {
      throw TimeoutException('Sidecar request timed out', timeout);
    }
    if (resp.statusCode == 429) {
      throw DanmuRateLimitException(resp.headers['retry-after']);
    }
    if (resp.statusCode != 200) {
      throw DanmuHttpStatusException(
        statusCode: resp.statusCode,
        countsAsBreakerFailure: resp.statusCode >= 500,
        errorCode: 'http_${resp.statusCode}',
      );
    }
    try {
      if (stale || isCurrent?.call() == false) throw http.RequestAbortedException();
      final result = await parse(resp.bodyBytes);
      if (stale || isCurrent?.call() == false) throw http.RequestAbortedException();
      return result;
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    }
  }

  Future<List<DanmuServerMatch>> matchOnServer(
    DanmuServer server,
    Map<String, Object?> body, {
    Future<void>? cancelled,
    required Duration timeout,
  }) =>
      _request(
        '${_endpoint(server.url)}/api/v2/match',
        timeout,
        (data) async => _parseMatches(await DanmakuParser.decodeJson(data), body),
        cancelled: cancelled,
        body: body,
      );

  static final _poster = RegExp(
    r'^https://assets\.anixplayer\.net/image/poster/(?:small|medium|large)/'
    r'([1-9][0-9]*)-[0-9a-fA-F]{32}\.jpg$',
  );

  // Check the unmodified wire value. Never forward credentials, query
  // parameters, custom ports or a poster belonging to a different release.
  static String? _posterHint(Map<Object?, Object?> raw, {bool direct = false}) {
    final url = raw['imageUrl'];
    final id = raw['animeId'];
    if (url is! String || id is! int || _poster.firstMatch(url)?[1] != '$id') {
      return null;
    }
    if (raw['bangumiId'] != null && '${raw['bangumiId']}' != '$id') return null;
    // The sidecar's direct match DTO omits source but keeps the provider suffix.
    if ((!direct || raw['source'] != null) && raw['source'] != 'dandan') return null;
    final title = raw['animeTitle'];
    return title is String && title.endsWith('from dandan') ? url : null;
  }

  static List<DanmuServerMatch> _parseMatches(
    Object? decoded,
    Map<String, Object?> body,
  ) {
    if (decoded is! Map<String, Object?> || decoded['isMatched'] != true) {
      return const <DanmuServerMatch>[];
    }
    final matches = decoded['matches'];
    if (matches is! List<Object?>) return const <DanmuServerMatch>[];
    final out = <DanmuServerMatch>[];
    for (final raw in matches.take(2)) {
      if (raw is! Map<Object?, Object?>) continue;
      final episodeId = parseBangumiId(raw['episodeId']);
      if (episodeId == null || episodeId <= 0) continue;
      out.add(
        (
          episodeId: episodeId,
          animeTitle: (raw['animeTitle']?.toString() ?? '').trim(),
          episodeTitle: (raw['episodeTitle']?.toString() ?? '').trim(),
          catalogId: (raw['bangumiId'] ?? raw['animeId'])?.toString(),
          bangumiId: parseBangumiId(raw['bangumiId'] ?? raw['animeId']),
          posterHintUrl: _posterHint(raw, direct: true),
          durationMs: parseBangumiId(raw['durationMs']),
          hasHashMatch: body['matchMode'] == 'hashAndFileName' &&
              (raw['hasHashMatch'] == true || raw['matchType'] == 'hash'),
        ),
      );
    }
    return out;
  }

  final _pending = <(String, String, int), _PendingSearch>{};

  // A direct next-episode read has no reserve list. Avoid repeating the
  // same aggregate search for an alternate feed if it just returned only
  // this catalogue. Never reuse hits to resolve an episode or manual query.
  ({(String, String, int) key, String id, Stopwatch age})? _singleFeed;

  bool recentlyOnlyFeed(String serverUrl, String title, int generation, String id) {
    final last = _singleFeed;
    return last != null && last.key == (_endpoint(serverUrl), title, generation) &&
        last.id == id && last.age.elapsed < const Duration(seconds: 15);
  }

  // A successful cold probe retires this endpoint's old breaker. New calls
  // must not join an older request even if the lifecycle generation is equal.
  void retireSearches(String endpoint) {
    _singleFeed = null;
    _pending.removeWhere((key, _) => key.$1.toLowerCase() == endpoint.toLowerCase());
  }

  Future<List<DanmuAnimeSearchResult>> searchAnimeOn(
    DanmuServer server,
    String keyword, {
    required Duration timeout,
    Future<void>? cancelled,
    int generation = 0,
    void Function(bool timedOut)? onPartial,
    void Function(DanmuPartialEvidence evidence)? onPartialEvidence,
  }) async {
    final endpoint = _endpoint(server.url);
    final key = (endpoint, keyword, generation);
    final pending = _pending.putIfAbsent(key, () {
      final entry = _PendingSearch();
      entry.result = _request(
        '$endpoint/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(keyword)}',
        null,
        (data) async => _parseAnime(await DanmakuParser.decodeJson(data), server, entry, keyword, generation),
        cancelled: entry.abort.future,
      );
      return entry;
    });
    pending.observers++;
    try {
      final result = cancelled == null ? pending.result : Future.any<List<DanmuAnimeSearchResult>>([
        pending.result,
        cancelled.then((_) => throw http.RequestAbortedException()),
      ]);
      final hits = await result.timeout(timeout);
      if (pending.evidence case final evidence?) {
        onPartial?.call(pending.timedOut);
        onPartialEvidence?.call(evidence);
      }
      if (identical(_pending[key], pending)) {
        _singleFeed = !pending.partial && hits.length == 1
            ? (key: key, id: hits.single.bangumiId, age: Stopwatch()..start())
            : null;
      }
      return hits;
    } finally {
      if (--pending.observers == 0) {
        if (identical(_pending[key], pending)) _pending.remove(key);
        pending.abort.complete();
      }
    }
  }

  static List<DanmuAnimeSearchResult> _parseAnime(Object? decoded, DanmuServer server,
      _PendingSearch entry, String keyword, int generation) {
    if (decoded is! Map<String, Object?> || decoded['success'] == false) {
      throw const FormatException('Search failed');
    }
    final timeouts = decoded['timedOutSources'];
    entry.timedOut = decoded['timedOut'] == true ||
        (timeouts is List<Object?> && timeouts.isNotEmpty);
    entry.partial = entry.timedOut || decoded['partial'] == true;
    if (entry.partial) {
      const known = {'dandan', 'bilibili', 'bahamut', 'tencent', 'iqiyi',
        'youku', 'imgo', 'renren', 'animeko'};
      final feeds = timeouts is List
          ? timeouts.map((v) => v is String ? DanmuSearchTerms.normalizeFeed(v) : '').toSet()
          : <String>{};
      entry.evidence = (
        serverUrl: server.url,
        keyword: keyword,
        generation: generation,
        timedOutSources: Set.unmodifiable(feeds.where(known.contains)),
        unidentifiedFailure: feeds.isEmpty || !feeds.every(known.contains),
      );
    }
    final animes = decoded['animes'];
    if (animes is! List<Object?>) return const [];

    final results = <DanmuAnimeSearchResult>[];
    for (final raw in animes) {
      if (raw is! Map<Object?, Object?>) continue;
      final rawId = raw['bangumiId'] ?? raw['animeId'];
      final title = (raw['animeTitle']?.toString() ?? '').trim();
      if (rawId == null || title.isEmpty) continue;
      final aliasesRaw = raw['aliases'];
      final aliases = aliasesRaw is List<Object?>
          ? aliasesRaw.whereType<String>().toList(growable: false)
          : const <String>[];
      results.add(
        DanmuAnimeSearchResult(
          bangumiId: '$rawId',
          animeTitle: title,
          posterHintUrl: _posterHint(raw),
          typeDescription: _catalogueType(raw),
          episodeCount: parseBangumiId(raw['episodeCount']) ?? 0,
          source: (raw['source']?.toString() ?? '').trim(),
          aliases: aliases,
          serverUrl: server.url,
          serverLabel: server.label,
        ),
      );
    }
    return results;
  }

  // Both fields may independently qualify the release. Keep a boundary
  // between them so exact type recognition can inspect each original value.
  static String _catalogueType(Map<Object?, Object?> data) => {
    for (final key in ['typeDescription', 'type'])
      if (data[key]?.toString().trim() case final String value when value.isNotEmpty) value,
  }.join('\n');

  Future<List<DanmuEpisodeInfo>> fetchEpisodesOn(
    DanmuServer server,
    String bangumiId, {
    String? expectedTitle,
    void Function(String type)? onCatalogueType,
    void Function(String title)? onCatalogueTitle,
    required Duration timeout,
    Future<void>? cancelled,
  }) {
    if (!DanmakuSeriesBinding.validCatalogId(bangumiId)) {
      return Future.value(const []);
    }
    return _request(
        '${_endpoint(server.url)}/api/v2/bangumi/${Uri.encodeComponent(bangumiId)}',
        timeout,
        (data) async => _parseEpisodes(await DanmakuParser.decodeJson(data), expectedTitle, onCatalogueType, onCatalogueTitle),
        cancelled: cancelled,
      );
  }

  static List<DanmuEpisodeInfo> _parseEpisodes(Object? decoded, String? expectedTitle,
      void Function(String type)? onCatalogueType, void Function(String title)? onCatalogueTitle) {
    if (decoded is! Map<String, Object?>) {
      return const <DanmuEpisodeInfo>[];
    }
    final bangumi = decoded['bangumi'];
    if (bangumi is! Map<String, Object?>) {
      return const <DanmuEpisodeInfo>[];
    }
    final title = bangumi['animeTitle']?.toString().trim() ?? '';
    onCatalogueTitle?.call(title);
    if (expectedTitle != null && expectedTitle.isNotEmpty && title.isNotEmpty &&
        !DanmuSearchTerms.sameCatalogue(expectedTitle, title,
            source: bangumi['source']?.toString() ?? '')) {
      return const [];
    }
    final type = _catalogueType(bangumi);
    if (type.isNotEmpty) onCatalogueType?.call(type);
    final episodes = bangumi['episodes'];
    if (episodes is! List<Object?>) return const <DanmuEpisodeInfo>[];

    final list = <DanmuEpisodeInfo>[];
    for (final ep in episodes) {
      if (ep is! Map<Object?, Object?>) continue;
      final epId = parseBangumiId(ep['episodeId']);
      if (epId == null || epId <= 0) continue;
      final epNumRaw = '${ep['episodeNumber'] ?? ''}'.trim();
      final epTitle = (ep['episodeTitle']?.toString() ?? '').trim();
      final parsedNum = MediaTitleSanitizer.parseEpisodeNumberFromLabel(
        epNumRaw,
        episodeTitle: epTitle,
      );
      list.add(
        DanmuEpisodeInfo(
          episodeId: epId,
          episodeTitle: epTitle.isEmpty
              ? '第${epNumRaw.isEmpty ? '?' : epNumRaw}话'
              : epTitle,
          episodeNumber: epNumRaw,
          parsedEpisodeNumber: parsedNum,
          durationMs: parseBangumiId(ep['durationMs']),
        ),
      );
    }
    if (episodes.isNotEmpty && list.isEmpty) {
      throw const FormatException('Invalid episode list');
    }
    return list;
  }

  // Keep provider text intact for original-script display. Comparison and
  // presentation conversions run independently in the timeline worker.
  Future<List<DanmakuComment>> fetchCommentsOn(
    DanmuServer server,
    int episodeId, {
    Future<void>? cancelled,
    bool Function()? isCurrent,
    required String sourceId,
    required Duration timeout,
  }) => _request(
    '${_endpoint(server.url)}/api/v2/comment/$episodeId?withRelated=true&chConvert=0',
    timeout,
    (data) => DanmakuParser.parseBytes(data, sourceId: sourceId, allowMalformed: true),
    cancelled: cancelled,
    isCurrent: isCurrent,
  );

  /// Fetches danmaku for an already-validated public HTTPS [validatedUrl] via
  /// `GET /api/v2/comment?url=...&format=json`.
  ///
  /// Uses [Uri.replace] `queryParameters` so [validatedUrl] is percent-encoded
  /// exactly once, and throws only sanitized exceptions without the raw URL.
  Future<List<DanmakuComment>> fetchCommentsByDirectUrl(
    DanmuServer server,
    String validatedUrl, {
    Future<void>? cancelled,
    required String sourceId,
    required Duration timeout,
  }) async {
    final validation = DanmakuDirectUrlPolicy.validate(validatedUrl);
    if (!validation.isAllowed || validation.normalizedUrl == null) {
      throw DanmuDirectUrlRejectedException(
        statusCode: 400,
        errorCode: _sanitizeErrorCode(validation.errorCode) ?? 'invalid_direct_url',
      );
    }
    final Uri uri;
    try {
      final base = Uri.parse('${_endpoint(server.url)}/api/v2/comment');
      uri = base.replace(
        queryParameters: <String, String>{
          ...base.queryParameters,
          'url': validation.normalizedUrl!,
          'format': 'json',
        },
      );
    } on FormatException {
      throw const FormatException('Invalid sidecar direct URL request');
    }

    var stale = false;
    cancelled?.then((_) => stale = true);
    final resp = await _sendUri(uri, timeout, cancelled: cancelled);
    if (resp.statusCode >= 500) {
      throw DanmuHttpStatusException(
        statusCode: resp.statusCode,
        errorCode: 'http_${resp.statusCode}',
        endpointLabel: 'direct_url',
      );
    }
    if (resp.statusCode == 400 ||
        resp.statusCode == 404 ||
        resp.statusCode == 403 ||
        resp.statusCode == 429) {
      final code = _extractSanitizedErrorCodeFromBody(resp.bodyBytes) ??
          'http_${resp.statusCode}';
      if (resp.statusCode == 429) {
        throw DanmuRateLimitException(resp.headers['retry-after'], directCode: code);
      }
      throw DanmuDirectUrlRejectedException(
        statusCode: resp.statusCode,
        errorCode: code,
      );
    }
    if (resp.statusCode != 200) {
      return const <DanmakuComment>[];
    }
    try {
      if (stale) throw http.RequestAbortedException();
      final result = await DanmakuParser.parseBytes(
        resp.bodyBytes, sourceId: sourceId, allowMalformed: true,
      );
      if (stale) throw http.RequestAbortedException();
      return result;
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    }
  }

  Future<DanmuManagedSourcesSnapshot> fetchManagedSourceStatuses(
    String primary,
    String adminToken, {
    Future<void>? cancelled,
    Duration timeout = _defaultAdminTimeout,
  }) =>
      _sendAdminJson(
        primary: primary,
        adminToken: adminToken,
        adminPath: '/_vela/admin/sources',
        cancelled: cancelled,
        timeout: timeout,
      );

  Future<DanmuManagedSourcesSnapshot> setManagedSourceEnabled(
    String primary,
    String adminToken,
    String sourceKey,
    bool enabled, {
    Duration timeout = _defaultAdminTimeout,
  }) =>
      _sendAdminJson(
        primary: primary,
        adminToken: adminToken,
        adminPath: '/_vela/admin/sources/toggle',
        timeout: timeout,
        post: true,
        body: <String, Object?>{
          'sourceKey': sourceKey.trim(),
          'enabled': enabled,
        },
      );

  Future<DanmuManagedSourcesSnapshot> resetManagedSourceBreakers(
    String primary,
    String adminToken, {
    String? sourceKey,
    Duration timeout = _defaultAdminTimeout,
  }) {
    final trimmed = sourceKey?.trim() ?? '';
    return _sendAdminJson(
      primary: primary,
      adminToken: adminToken,
      adminPath: '/_vela/admin/sources/reset',
      timeout: timeout,
      post: true,
      body: trimmed.isEmpty
          ? const <String, Object?>{}
          : <String, Object?>{'sourceKey': trimmed},
    );
  }

  Future<DanmuManagedSourcesSnapshot> _sendAdminJson({
    required String primary,
    required String adminToken,
    required String adminPath,
    Future<void>? cancelled,
    required Duration timeout,
    bool post = false,
    Map<String, Object?>? body,
  }) async {
    final baseUri = Uri.tryParse(_endpoint(primary.trim()));
    if (baseUri == null || !baseUri.hasScheme || baseUri.host.isEmpty) {
      throw const FormatException('Invalid sidecar endpoint');
    }
    final prefix = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    final uri = baseUri.replace(
      path: '$prefix$adminPath',
      query: null,
      fragment: null,
    );
    final headers = <String, String>{
      ...(post ? _jsonPostHeaders : _jsonGetHeaders),
      'X-Vela-Admin-Token': adminToken,
    };
    final resp = await _sendUri(
      uri,
      timeout,
      post: post,
      cancelled: cancelled,
      followRedirects: false,
      headers: headers,
      body: body,
    );
    if (resp.statusCode == 404) {
      throw const DanmuAdminCapabilityUnsupportedException('admin_endpoint_404');
    }
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw DanmuHttpStatusException(
        statusCode: resp.statusCode,
        errorCode: 'admin_unauthorized_${resp.statusCode}',
        endpointLabel: 'admin',
        countsAsBreakerFailure: false,
      );
    }
    if (resp.statusCode >= 500) {
      throw DanmuHttpStatusException(
        statusCode: resp.statusCode,
        errorCode: 'http_${resp.statusCode}',
        endpointLabel: 'admin',
        countsAsBreakerFailure: false,
      );
    }
    if (resp.statusCode != 200) {
      throw DanmuHttpStatusException(
        statusCode: resp.statusCode,
        errorCode: 'admin_http_${resp.statusCode}',
        endpointLabel: 'admin',
        countsAsBreakerFailure: false,
      );
    }
    try {
      return _parseManagedSourcesSnapshot(await DanmakuParser.decodeJson(resp.bodyBytes));
    } on DanmuAdminCapabilityUnsupportedException {
      rethrow;
    } on FormatException {
      throw const FormatException('Invalid sidecar admin payload');
    }
  }

  static DanmuManagedSourcesSnapshot _parseManagedSourcesSnapshot(Object? decoded) {
    if (decoded is! Map<Object?, Object?>) {
      throw const DanmuAdminCapabilityUnsupportedException('admin_schema_invalid');
    }
    final apiVersion = (decoded['apiVersion'] as num?)?.toInt();
    final rawSources = decoded['sources'];
    if (apiVersion == null || apiVersion < 1 || rawSources is! List<Object?>) {
      throw const DanmuAdminCapabilityUnsupportedException('admin_schema_invalid');
    }
    final sources = <DanmuManagedSourceStatus>[];
    for (final raw in rawSources) {
      if (raw is! Map<Object?, Object?>) continue;
      final key = '${raw['sourceKey'] ?? ''}'.trim();
      if (key.isEmpty) continue;
      final display = '${raw['displayName'] ?? ''}'.trim();
      final rawHits = (raw['hitCount'] as num?)?.toInt() ?? 0;
      final rawFailures = (raw['consecutiveFailures'] as num?)?.toInt() ?? 0;
      final rawCooldown = (raw['cooldownRemainingMs'] as num?)?.toInt() ?? 0;
      final errorCode = _sanitizeErrorCode('${raw['errorCode'] ?? ''}');
      sources.add(
        DanmuManagedSourceStatus(
          sourceKey: key,
          displayName: display.isEmpty ? key : display,
          enabled: raw['enabled'] != false,
          hitCount: rawHits < 0 ? 0 : rawHits,
          consecutiveFailures: rawFailures < 0 ? 0 : rawFailures,
          cooldownRemainingMs: rawCooldown < 0 ? 0 : rawCooldown,
          state: _parseHealthState('${raw['state'] ?? ''}'),
          errorCode: errorCode,
        ),
      );
    }
    return DanmuManagedSourcesSnapshot(
      apiVersion: apiVersion,
      sources: sources,
    );
  }

  static DanmakuSourceHealthState _parseHealthState(String raw) {
    switch (raw.trim()) {
      case 'querying':
        return DanmakuSourceHealthState.querying;
      case 'hit':
        return DanmakuSourceHealthState.hit;
      case 'notFound':
        return DanmakuSourceHealthState.notFound;
      case 'timeout':
        return DanmakuSourceHealthState.timeout;
      case 'cooldown':
        return DanmakuSourceHealthState.cooldown;
      case 'disabled':
        return DanmakuSourceHealthState.disabled;
      case 'unavailable':
        return DanmakuSourceHealthState.unavailable;
      default:
        return DanmakuSourceHealthState.unqueried;
    }
  }

  static String? _sanitizeErrorCode(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == 'null') return null;
    return _safeErrorCodePattern.hasMatch(trimmed) ? trimmed : 'source_error';
  }

  static String? _extractSanitizedErrorCodeFromBody(List<int> bodyBytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bodyBytes, allowMalformed: true));
      if (decoded is Map<Object?, Object?>) {
        final raw = decoded['errorCode'];
        if (raw is String) return _sanitizeErrorCode(raw);
        if (raw is num) return 'http_${raw.toInt()}';
      }
    } catch (_) {
      // Ignore unparseable body and return generic HTTP code.
    }
    return null;
  }
}
