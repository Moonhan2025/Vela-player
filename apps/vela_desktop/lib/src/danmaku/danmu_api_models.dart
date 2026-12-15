import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

/// One danmaku API endpoint (danmu_api sidecar or a dandanplay-compatible
/// proxy configured at runtime).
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

  // Aggregators may enumerate consecutive mirrors as 1..48 although each
  // mirror labels its episodes 1..24. Never score an ordinal that contradicts
  // its own title. A separately verified cour can still use the title itself.
  int? get labelledNumber => MediaTitleSanitizer.parseEpisodeNumberFromLabel(
    '', episodeTitle: episodeTitle,
  );

  bool matchesOrdinal(int number) =>
      parsedEpisodeNumber == number && (labelledNumber ?? number) == number;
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
    this.fetchSupplement,
  });

  final String label;
  final int episodeId;
  final List<DanmakuComment> comments;
  final String serverUrl;
  final String serverLabel;
  final int? bangumiId;
  final String? bangumiTitle;

  /// Optional one-shot lookup. The caller decides whether the first pool is sparse.
  final Future<DanmuMatchFetchResult?> Function()? fetchSupplement;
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
    this.provider = '',
    this.providerEpisodeNumber,
    this.confirmedLocalized = false,
    this.courPeer,
    this.episodeNumber,
    this.durationMs,
    this.hasHashMatch = false,
  });

  final DanmuServer server;
  final int episodeId;
  final String label;
  final int? bangumiId;
  final String? bangumiTitle;
  final String provider;
  // Unlike episodeNumber, this has not been mapped to a season or cour.
  final int? providerEpisodeNumber;
  final bool confirmedLocalized;
  // Cross-numbered equivalent for a managed local tie only, never a search hit.
  final DanmuEpisodeCandidate? courPeer;
  final List<String> aliases;
  final int? episodeNumber;
  final int? durationMs;
  final bool hasHashMatch;
}

/// Outcome of one endpoint call inside a parallel fan-out. A null [value]
/// covers both transport failures and breaker-skipped endpoints.
class DanmuServerOutcome<T> {
  DanmuServerOutcome.success(this.value) : errorCode = null;

  DanmuServerOutcome.failure({this.errorCode}) : value = null;

  DanmuServerOutcome.skipped({this.errorCode}) : value = null;

  final T? value;
  final String? errorCode;
}

/// Sanitized HTTP status error raised by [DanmuApiTransport].
///
/// Extends [http.ClientException] with `'HTTP $statusCode'` message and never
/// includes query strings, direct URLs, proxy URLs, or admin tokens.
class DanmuHttpStatusException extends http.ClientException {
  DanmuHttpStatusException({
    required this.statusCode,
    required this.errorCode,
    this.endpointLabel = 'danmaku_api',
    this.countsAsBreakerFailure = true,
  }) : super('HTTP $statusCode');

  final int statusCode;
  final String errorCode;
  final String endpointLabel;
  final bool countsAsBreakerFailure;

  @override
  String toString() =>
      'DanmuHttpStatusException(endpoint=$endpointLabel, status=$statusCode, code=$errorCode)';
}

/// Raised when a server rejects a direct URL without constituting an endpoint outage.
class DanmuDirectUrlRejectedException extends DanmuHttpStatusException {
  DanmuDirectUrlRejectedException({
    required super.statusCode,
    required super.errorCode,
    super.endpointLabel = 'direct_url',
  }) : super(countsAsBreakerFailure: false);

  @override
  String toString() =>
      'DanmuDirectUrlRejectedException(status=$statusCode, code=$errorCode)';
}

/// Raised when the running sidecar does not implement Vela protected admin APIs.
class DanmuAdminCapabilityUnsupportedException implements Exception {
  const DanmuAdminCapabilityUnsupportedException([
    this.errorCode = 'admin_unsupported',
  ]);

  final String errorCode;

  @override
  String toString() => 'DanmuAdminCapabilityUnsupportedException($errorCode)';
}

/// Result of a direct-URL danmaku fetch (`GET /api/v2/comment?url=...`).
class DanmuDirectUrlFetchResult {
  const DanmuDirectUrlFetchResult({
    this.comments = const <DanmakuComment>[],
    this.platformId,
    this.canonicalTargetKey,
    this.isRebuildable = false,
    this.serverUrl = '',
    this.serverLabel = '',
    this.errorCode,
  });

  final List<DanmakuComment> comments;
  final String? platformId;
  final String? canonicalTargetKey;
  final bool isRebuildable;
  final String serverUrl;
  final String serverLabel;
  final String? errorCode;

  bool get isSuccess => errorCode == null;
}

/// Per-source provider status returned by protected sidecar admin endpoints.
class DanmuManagedSourceStatus {
  const DanmuManagedSourceStatus({
    required this.sourceKey,
    required this.displayName,
    required this.enabled,
    this.hitCount = 0,
    this.consecutiveFailures = 0,
    this.cooldownRemainingMs = 0,
    this.state = DanmakuSourceHealthState.unqueried,
    this.errorCode,
  });

  final String sourceKey;
  final String displayName;
  final bool enabled;
  final int hitCount;
  final int consecutiveFailures;
  final int cooldownRemainingMs;
  final DanmakuSourceHealthState state;
  final String? errorCode;
}

/// Snapshot payload parsed from `/_vela/admin/sources*`.
class DanmuManagedSourcesSnapshot {
  const DanmuManagedSourcesSnapshot({
    required this.apiVersion,
    required this.sources,
  });

  final int apiVersion;
  final List<DanmuManagedSourceStatus> sources;
}

/// Read-only snapshot of one endpoint's Dart-side circuit breaker.
class DanmuEndpointBreakerSnapshot {
  const DanmuEndpointBreakerSnapshot({
    required this.serverUrl,
    this.serverLabel = '',
    this.consecutiveFailures = 0,
    this.cooldownRemainingMs = 0,
    this.isOpen = false,
    this.hitCount = 0,
    this.lastOutcome = DanmakuSourceHealthState.unqueried,
    this.lastErrorCode,
  });

  final String serverUrl;
  final String serverLabel;
  final int consecutiveFailures;
  final int cooldownRemainingMs;
  final bool isOpen;
  final int hitCount;
  final DanmakuSourceHealthState lastOutcome;
  final String? lastErrorCode;
}

/// Readback report produced after running the dual-layer breaker reset flow.
class DanmuBreakerResetReport {
  const DanmuBreakerResetReport({
    required this.clientReset,
    required this.serverReset,
    required this.externalUntouched,
    required this.statuses,
    this.warningCode,
  });

  final bool clientReset;
  final bool serverReset;
  final bool externalUntouched;
  final List<DanmakuSourceStatusSnapshot> statuses;
  final String? warningCode;
}

/// Sanitized outcome of resolving the system or custom outbound proxy.
class DanmuResolvedOutboundProxy {
  const DanmuResolvedOutboundProxy({
    this.proxyUrl,
    this.warningCode,
    this.notice,
  });

  final String? proxyUrl;
  final String? warningCode;
  final String? notice;

  bool get hasProxy => proxyUrl != null && proxyUrl!.trim().isNotEmpty;
}

/// Outcome of applying an outbound proxy configuration change on the sidecar.
class DanmuProxyApplyResult {
  const DanmuProxyApplyResult({
    required this.applied,
    required this.restarted,
    required this.externalUntouched,
    this.warningCode,
    this.notice,
    this.effectiveProxyRedacted = '直连（已禁用代理）',
  });

  final bool applied;
  final bool restarted;
  final bool externalUntouched;
  final String? warningCode;
  final String? notice;
  final String effectiveProxyRedacted;
}
