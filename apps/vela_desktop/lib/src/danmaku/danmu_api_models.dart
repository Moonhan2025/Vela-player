import 'package:vela_core/vela_core.dart';

/// One danmaku API endpoint (danmu_api sidecar or a dandanplay-compatible
/// proxy such as the vendored `uosc_danmaku` default `api_server` list).
typedef DanmuServer = ({String url, String label});

/// Anime candidate returned by `GET /api/v2/search/anime`.
class DanmuAnimeSearchResult {
  const DanmuAnimeSearchResult({
    required this.bangumiId,
    required this.animeTitle,
    this.typeDescription = '',
    this.episodeCount = 0,
    this.source = '',
    this.aliases = const <String>[],
    this.serverUrl = '',
    this.serverLabel = '',
  });

  final String bangumiId;
  final String animeTitle;
  final String typeDescription;
  final int episodeCount;
  final String source;
  final List<String> aliases;

  /// Endpoint that produced this candidate; required to fetch its episodes.
  final String serverUrl;
  final String serverLabel;
}

/// Episode entry returned by `GET /api/v2/bangumi/:id`.
class DanmuEpisodeInfo {
  const DanmuEpisodeInfo({
    required this.episodeId,
    required this.episodeTitle,
    required this.episodeNumber,
    this.parsedEpisodeNumber,
    this.durationMs,
  });

  final int episodeId;
  final String episodeTitle;
  final String episodeNumber;
  final int? parsedEpisodeNumber;
  final int? durationMs;
}

/// Resolved episode plus the server that owns its episode id.
class DanmuMatchFetchResult {
  const DanmuMatchFetchResult({
    required this.label,
    required this.episodeId,
    required this.comments,
    required this.serverUrl,
    required this.serverLabel,
    this.bangumiId,
    this.bangumiTitle,
  });

  final String label;
  final int episodeId;
  final List<DanmakuComment> comments;
  final String serverUrl;
  final String serverLabel;
  final int? bangumiId;
  final String? bangumiTitle;
}

/// Internal match payload shared by transport and aggregation.
typedef DanmuServerMatch = ({
  int episodeId,
  String animeTitle,
  String episodeTitle,
  int? bangumiId,
  int? durationMs,
  bool hasHashMatch,
});

/// Internal candidate for scoring across endpoints.
class DanmuEpisodeCandidate {
  const DanmuEpisodeCandidate({
    required this.server,
    required this.episodeId,
    required this.label,
    this.bangumiId,
    this.bangumiTitle,
    this.aliases = const [],
    this.episodeNumber,
    this.durationMs,
    this.hasHashMatch = false,
  });

  final DanmuServer server;
  final int episodeId;
  final String label;
  final int? bangumiId;
  final String? bangumiTitle;
  final List<String> aliases;
  final int? episodeNumber;
  final int? durationMs;
  final bool hasHashMatch;
}

/// Outcome of one endpoint call inside a parallel fan-out. A null [value]
/// covers both transport failures and breaker-skipped endpoints.
class DanmuServerOutcome<T> {
  DanmuServerOutcome.success(this.value);

  DanmuServerOutcome.failure() : value = null;

  DanmuServerOutcome.skipped() : value = null;

  final T? value;
}
