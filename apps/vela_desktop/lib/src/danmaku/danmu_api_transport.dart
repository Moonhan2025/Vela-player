import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmaku_parser.dart';
import 'danmu_api_models.dart';

/// Borrows the sidecar client's HTTP connection pool.
class DanmuApiTransport {
  DanmuApiTransport(this._client);

  final http.Client _client;

  static const Map<String, String> _jsonGetHeaders = <String, String>{
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  static const Map<String, String> _jsonPostHeaders = <String, String>{
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    'User-Agent': 'mpv_danmaku/1.0',
  };

  Future<bool> probeHealth(String primary) async {
    try {
      final resp = await _client
          .get(Uri.parse('$primary/api/v2/favorite/list'))
          .timeout(const Duration(milliseconds: 1500));
      return resp.statusCode >= 200 && resp.statusCode < 500;
    } catch (_) {
      return false;
    }
  }

  static int? parseBangumiId(Object? raw) {
    if (raw is num) return raw.toInt();
    if (raw is String) return int.tryParse(raw.trim());
    return null;
  }

  // Preserve the breaker's distinction between a miss and a failed call.
  // Never propagate request URLs, keywords, response bodies or socket details.
  Future<List<T>> _request<T>(
    String url,
    Duration timeout,
    List<T> Function(String) parse, {
    Map<String, Object?>? body,
  }) async {
    final http.Response resp;
    try {
      final uri = Uri.parse(url);
      final request = body == null
          ? _client.get(uri, headers: _jsonGetHeaders)
          : _client.post(uri, headers: _jsonPostHeaders, body: jsonEncode(body));
      resp = await request.timeout(timeout);
    } on TimeoutException {
      throw TimeoutException('Sidecar request timed out', timeout);
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    } on http.ClientException {
      throw http.ClientException('Sidecar request failed');
    } on IOException {
      throw http.ClientException('Sidecar network failure');
    }
    if (resp.statusCode >= 500) {
      throw http.ClientException('HTTP ${resp.statusCode}');
    }
    if (resp.statusCode != 200) return List<T>.empty();
    try {
      return parse(utf8.decode(resp.bodyBytes, allowMalformed: true));
    } on FormatException {
      throw const FormatException('Invalid sidecar data');
    }
  }

  Future<List<DanmuServerMatch>> matchOnServer(
    DanmuServer server,
    Map<String, Object?> body, {
    required Duration timeout,
  }) =>
      _request(
        '${server.url}/api/v2/match',
        timeout,
        (data) => _parseMatches(data, body),
        body: body,
      );

  static List<DanmuServerMatch> _parseMatches(
    String data,
    Map<String, Object?> body,
  ) {
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?> || decoded['isMatched'] != true) {
      return const <DanmuServerMatch>[];
    }
    final matches = decoded['matches'];
    if (matches is! List<Object?>) return const <DanmuServerMatch>[];
    final out = <DanmuServerMatch>[];
    for (final raw in matches.take(2)) {
      if (raw is! Map<Object?, Object?>) continue;
      final episodeId = (raw['episodeId'] as num?)?.toInt();
      if (episodeId == null) continue;
      out.add(
        (
          episodeId: episodeId,
          animeTitle: (raw['animeTitle'] as String? ?? '').trim(),
          episodeTitle: (raw['episodeTitle'] as String? ?? '').trim(),
          bangumiId: parseBangumiId(raw['bangumiId'] ?? raw['animeId']),
          durationMs: parseBangumiId(raw['durationMs']),
          hasHashMatch: body['matchMode'] == 'hashAndFileName' &&
              (raw['hasHashMatch'] == true || raw['matchType'] == 'hash'),
        ),
      );
    }
    return out;
  }

  Future<List<DanmuAnimeSearchResult>> searchAnimeOn(
    DanmuServer server,
    String keyword, {
    required Duration timeout,
  }) =>
      _request(
        '${server.url}/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(keyword)}',
        timeout,
        (data) => _parseAnime(data, server),
      );

  static List<DanmuAnimeSearchResult> _parseAnime(String data, DanmuServer server) {
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) {
      return const <DanmuAnimeSearchResult>[];
    }
    final animes = decoded['animes'];
    if (animes is! List<Object?>) return const <DanmuAnimeSearchResult>[];

    final results = <DanmuAnimeSearchResult>[];
    for (final raw in animes) {
      if (raw is! Map<Object?, Object?>) continue;
      final rawId = raw['bangumiId'] ?? raw['animeId'];
      final title = (raw['animeTitle'] as String? ?? '').trim();
      if (rawId == null || title.isEmpty) continue;
      final aliasesRaw = raw['aliases'];
      final aliases = aliasesRaw is List<Object?>
          ? aliasesRaw.whereType<String>().toList(growable: false)
          : const <String>[];
      results.add(
        DanmuAnimeSearchResult(
          bangumiId: '$rawId',
          animeTitle: title,
          typeDescription:
              (raw['typeDescription'] as String? ?? raw['type'] as String? ?? '')
                  .trim(),
          episodeCount: (raw['episodeCount'] as num?)?.toInt() ?? 0,
          source: (raw['source'] as String? ?? '').trim(),
          aliases: aliases,
          serverUrl: server.url,
          serverLabel: server.label,
        ),
      );
    }
    return results;
  }

  Future<List<DanmuEpisodeInfo>> fetchEpisodesOn(
    DanmuServer server,
    String bangumiId, {
    required Duration timeout,
  }) =>
      _request(
        '${server.url}/api/v2/bangumi/$bangumiId',
        timeout,
        _parseEpisodes,
      );

  static List<DanmuEpisodeInfo> _parseEpisodes(String data) {
    final decoded = jsonDecode(data);
    if (decoded is! Map<String, Object?>) {
      return const <DanmuEpisodeInfo>[];
    }
    final bangumi = decoded['bangumi'];
    if (bangumi is! Map<String, Object?>) {
      return const <DanmuEpisodeInfo>[];
    }
    final episodes = bangumi['episodes'];
    if (episodes is! List<Object?>) return const <DanmuEpisodeInfo>[];

    final list = <DanmuEpisodeInfo>[];
    for (final ep in episodes) {
      if (ep is! Map<Object?, Object?>) continue;
      final epId = (ep['episodeId'] as num?)?.toInt();
      if (epId == null) continue;
      final epNumRaw = '${ep['episodeNumber'] ?? ''}'.trim();
      final epTitle = (ep['episodeTitle'] as String? ?? '').trim();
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
    return list;
  }

  Future<List<DanmakuComment>> fetchCommentsOn(
    DanmuServer server,
    int episodeId, {
    required String sourceId,
    required Duration timeout,
  }) =>
      _request(
        '${server.url}/api/v2/comment/$episodeId?withRelated=true&chConvert=1',
        timeout,
        (data) => DanmakuParser.parseJson(data, sourceId: sourceId),
      );
}
