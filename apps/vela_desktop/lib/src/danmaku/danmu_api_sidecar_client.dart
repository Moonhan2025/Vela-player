import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmaku_parser.dart';

/// Anime candidate returned by `GET /api/v2/search/anime` on the local
/// `danmu_api` sidecar.
class DanmuAnimeSearchResult {
  const DanmuAnimeSearchResult({
    required this.bangumiId,
    required this.animeTitle,
    this.typeDescription = '',
    this.episodeCount = 0,
    this.source = '',
    this.aliases = const <String>[],
  });

  final String bangumiId;
  final String animeTitle;
  final String typeDescription;
  final int episodeCount;
  final String source;
  final List<String> aliases;
}

/// Episode entry returned by `GET /api/v2/bangumi/:id` on `danmu_api`.
class DanmuEpisodeInfo {
  const DanmuEpisodeInfo({
    required this.episodeId,
    required this.episodeTitle,
    required this.episodeNumber,
    this.parsedEpisodeNumber,
  });

  final int episodeId;
  final String episodeTitle;
  final String episodeNumber;
  final int? parsedEpisodeNumber;
}

/// Out-of-process HTTP/IPC client for the AGPL-3.0 `danmu_api` sidecar.
///
/// Strictly communicates over local/remote HTTP so AGPL-3.0 code never enters
/// the Vela Flutter executable.
class DanmuApiSidecarClient {
  DanmuApiSidecarClient({
    required this.baseEndpoint,
    this.launcherPath = '',
    http.Client? httpClient,
  }) : _client = httpClient ?? http.Client();

  final String baseEndpoint;
  final String launcherPath;
  final http.Client _client;

  String get _normalizedBase =>
      baseEndpoint.trim().replaceAll(RegExp(r'/+$'), '');

  bool get isConfigured => _normalizedBase.isNotEmpty;

  /// Checks sidecar health and optionally launches the external VBS/PowerShell
  /// sidecar starter if configured locally.
  Future<bool> ensureSidecarAvailable() async {
    if (!isConfigured) return false;
    if (await _probeHealth()) return true;

    if (launcherPath.isNotEmpty && await File(launcherPath).exists()) {
      try {
        if (launcherPath.toLowerCase().endsWith('.vbs')) {
          await Process.start(
            'wscript.exe',
            <String>['//B', launcherPath],
            mode: ProcessStartMode.detached,
          );
        } else if (launcherPath.toLowerCase().endsWith('.ps1')) {
          await Process.start(
            'powershell.exe',
            <String>[
              '-NoProfile',
              '-WindowStyle',
              'Hidden',
              '-File',
              launcherPath,
            ],
            mode: ProcessStartMode.detached,
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 900));
        return await _probeHealth();
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  Future<bool> _probeHealth() async {
    try {
      final resp = await _client
          .get(Uri.parse('$_normalizedBase/api/v2/favorite/list'))
          .timeout(const Duration(milliseconds: 1500));
      return resp.statusCode >= 200 && resp.statusCode < 500;
    } catch (_) {
      return false;
    }
  }

  /// Queries `POST /api/v2/match` on the local `danmu_api` sidecar using 16MB
  /// file hash + parsed filename and fetches matched episode comments.
  Future<({String label, int episodeId, List<DanmakuComment> comments})?>
      matchAndFetch({
    required String sourceId,
    required String fileName,
    String? fileHash16Mb,
    int fileSizeBytes = 0,
    int videoDurationSeconds = 0,
    String? fallbackTitle,
    int? fallbackEpisodeNumber,
  }) async {
    if (!isConfigured) return null;

    int? episodeId;
    var label = 'danmu_api';

    try {
      final matchUri = Uri.parse('$_normalizedBase/api/v2/match');
      final body = <String, Object?>{
        'fileName': fileName,
        'fileHash': fileHash16Mb ?? '00000000000000000000000000000000',
        'fileSize': fileSizeBytes,
        'videoDuration': videoDurationSeconds,
        'matchMode':
            fileHash16Mb != null ? 'hashAndFileName' : 'fileNameOnly',
      };
      final resp = await _client
          .post(
            matchUri,
            headers: const <String, String>{
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));

      if (resp.statusCode == 200) {
        final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
        if (decoded is Map<String, Object?> && decoded['isMatched'] == true) {
          final matches = decoded['matches'];
          if (matches is List<Object?> && matches.isNotEmpty) {
            final first = matches.first;
            if (first is Map<Object?, Object?>) {
              episodeId = (first['episodeId'] as num?)?.toInt();
              final animeTitle = first['animeTitle'] as String? ?? '';
              final epTitle = first['episodeTitle'] as String? ?? '';
              if (animeTitle.isNotEmpty) {
                label =
                    epTitle.isNotEmpty ? '$animeTitle · $epTitle' : animeTitle;
              }
            }
          }
        }
      }
    } catch (_) {
      // Fall through to title search fallback.
    }

    if (episodeId == null &&
        fallbackTitle != null &&
        fallbackTitle.trim().isNotEmpty &&
        fallbackEpisodeNumber != null) {
      final searched = await _searchEpisodeId(
        title: fallbackTitle,
        episodeNumber: fallbackEpisodeNumber,
      );
      if (searched != null) {
        episodeId = searched.episodeId;
        label = searched.label;
      }
    }

    if (episodeId == null) return null;

    final comments = await fetchCommentsByEpisodeId(
      episodeId,
      sourceId: sourceId,
    );
    if (comments.isEmpty) return null;
    return (label: label, episodeId: episodeId, comments: comments);
  }

  /// Searches anime candidates via `GET /api/v2/search/anime`.
  Future<List<DanmuAnimeSearchResult>> searchAnime(String keyword) async {
    final trimmed = keyword.trim();
    if (!isConfigured || trimmed.isEmpty) {
      return const <DanmuAnimeSearchResult>[];
    }
    try {
      final searchUri = Uri.parse(
        '$_normalizedBase/api/v2/search/anime?keyword=${Uri.encodeQueryComponent(trimmed)}',
      );
      final resp = await _client
          .get(
            searchUri,
            headers: const <String, String>{'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return const <DanmuAnimeSearchResult>[];
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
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
            typeDescription: (raw['typeDescription'] as String? ??
                    raw['type'] as String? ??
                    '')
                .trim(),
            episodeCount: (raw['episodeCount'] as num?)?.toInt() ?? 0,
            source: (raw['source'] as String? ?? '').trim(),
            aliases: aliases,
          ),
        );
      }
      return results;
    } catch (_) {
      return const <DanmuAnimeSearchResult>[];
    }
  }

  /// Fetches episode list for [bangumiId] via `GET /api/v2/bangumi/:id`.
  Future<List<DanmuEpisodeInfo>> fetchBangumiEpisodes(String bangumiId) async {
    final trimmed = bangumiId.trim();
    if (!isConfigured || trimmed.isEmpty) {
      return const <DanmuEpisodeInfo>[];
    }
    try {
      final bangumiUri = Uri.parse('$_normalizedBase/api/v2/bangumi/$trimmed');
      final resp = await _client
          .get(
            bangumiUri,
            headers: const <String, String>{'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return const <DanmuEpisodeInfo>[];
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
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
        final epNumMatch = RegExp(r'\d+').firstMatch(epNumRaw);
        final parsedNum =
            epNumMatch != null ? int.tryParse(epNumMatch.group(0)!) : null;
        final epTitle = (ep['episodeTitle'] as String? ?? '').trim();
        list.add(
          DanmuEpisodeInfo(
            episodeId: epId,
            episodeTitle: epTitle.isEmpty ? '第${epNumRaw.isEmpty ? '?' : epNumRaw}话' : epTitle,
            episodeNumber: epNumRaw,
            parsedEpisodeNumber: parsedNum,
          ),
        );
      }
      return list;
    } catch (_) {
      return const <DanmuEpisodeInfo>[];
    }
  }

  Future<({int episodeId, String label})?> _searchEpisodeId({
    required String title,
    required int episodeNumber,
  }) async {
    final candidates = await searchAnime(title);
    if (candidates.isEmpty) return null;

    // Prioritize candidates matching title or alias closely, then check top 3.
    final needle = title.trim().toLowerCase();
    final ordered = List<DanmuAnimeSearchResult>.from(candidates)
      ..sort((a, b) {
        final aMatch = _matchesTitleOrAlias(a, needle) ? 0 : 1;
        final bMatch = _matchesTitleOrAlias(b, needle) ? 0 : 1;
        return aMatch.compareTo(bMatch);
      });

    for (final anime in ordered.take(3)) {
      final episodes = await fetchBangumiEpisodes(anime.bangumiId);
      for (final ep in episodes) {
        if (ep.parsedEpisodeNumber == episodeNumber) {
          return (
            episodeId: ep.episodeId,
            label: '${anime.animeTitle} · ${ep.episodeTitle}',
          );
        }
      }
    }
    return null;
  }

  static bool _matchesTitleOrAlias(DanmuAnimeSearchResult anime, String needle) {
    if (anime.animeTitle.toLowerCase().contains(needle)) return true;
    for (final alias in anime.aliases) {
      if (alias.toLowerCase().contains(needle)) return true;
    }
    return false;
  }

  Future<List<DanmakuComment>> fetchCommentsByEpisodeId(
    int episodeId, {
    required String sourceId,
  }) async {
    try {
      final uri = Uri.parse(
        '$_normalizedBase/api/v2/comment/$episodeId?withRelated=true&chConvert=0',
      );
      final resp = await _client
          .get(
            uri,
            headers: const <String, String>{'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) return const <DanmakuComment>[];
      return DanmakuParser.parseJson(
        utf8.decode(resp.bodyBytes, allowMalformed: true),
        sourceId: sourceId,
      );
    } catch (_) {
      return const <DanmakuComment>[];
    }
  }

  void dispose() {
    _client.close();
  }
}
