import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'danmu_search_terms.dart';

/// One danmaku API endpoint (danmu_api sidecar or a dandanplay-compatible
/// proxy configured at runtime).
typedef DanmuServer = ({String url, String label});

typedef DanmuPartialEvidence = ({
  String serverUrl,
  String keyword,
  int generation,
  Set<String> timedOutSources,
  bool unidentifiedFailure,
});

/// Anime candidate returned by `GET /api/v2/search/anime`.
class DanmuAnimeSearchResult {
  const DanmuAnimeSearchResult({
    required this.bangumiId,
    required this.animeTitle,
    this.typeDescription = '',
    this.episodeCount = 0,
    this.source = '',
    this.posterHintUrl,
    this.aliases = const <String>[],
    this.serverUrl = '',
    this.serverLabel = '',
  });

  final String bangumiId;
  final String animeTitle;
  final String typeDescription;
  final int episodeCount;
  final String source;
  final String? posterHintUrl;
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
  ({int? number, bool conflict}) get ordinalEvidence =>
      DanmuSearchTerms.episodeEvidence(episodeTitle);

  int? get labelledNumber => ordinalEvidence.number;

  /// Resolve a structured episode against one independent or merged run.
  /// An offset is evidence only if supplied by the caller or a unique anchor.
  static DanmuEpisodeInfo? resolveNumbering({
    required List<DanmuEpisodeInfo> episodes,
    required int season,
    required int local,
    required int? absolute,
    required int? preceding,
    required bool complete,
    required bool merged,
  }) {
    if (local <= 0) return null;
    final main = episodes.where((ep) => ep.parsedEpisodeNumber != null &&
        !DanmuSearchTerms.nonTvEpisode(ep.episodeTitle, season: season)).toList();
    final anchors = merged ? main.where((ep) =>
        ep.labelledNumber == 1 && DanmuSearchTerms.seasonOf(ep.episodeTitle) == season)
        .toList() : const <DanmuEpisodeInfo>[];
    if (anchors.length > 1) return null;
    final anchor = anchors.isEmpty ? null : anchors.single.parsedEpisodeNumber! - 1;
    if (anchor != null && (anchor <= 0 || (preceding != null && preceding != anchor))) {
      return null;
    }
    final offset = preceding ?? anchor;
    if (absolute != null && offset != null && absolute != local + offset) return null;
    final target = absolute ?? (offset == null ? null : local + offset);
    final canTranslate = offset != null || (complete && absolute != null);
    if (merged && (!canTranslate || target == null)) return null;

    final startsLocally = !merged && main.any((ep) => ep.parsedEpisodeNumber == 1);
    final hits = main.where((ep) {
      final ordinal = ep.parsedEpisodeNumber!;
      if (!merged && ordinal == local) {
        if (target != null && ep.labelledNumber == target) return true;
        return (absolute == null || canTranslate) && ep.matchesOrdinal(local);
      }
      if (startsLocally || target == null || ordinal != target) return false;
      return ep.matchesOrdinal(target) || (anchor != null && ep.labelledNumber == local);
    });
    return hits.length == 1 ? hits.single : null;
  }

  bool matchesOrdinal(int number) {
    if (parsedEpisodeNumber != number) return false;
    final evidence = ordinalEvidence;
    return !evidence.conflict && (evidence.number ?? number) == number;
  }
}

/// Pre-filter evidence from the fetched pool. Coverage is unknown until the
/// media duration is known. Never use this to infer a work's identity.
typedef DanmuPoolQuality = ({
  int rawCount,
  int effectiveCount,
  int duplicateCount,
  int invalidCount,
  double? coverage,
  int latencyMs,
  int priorFailures,
});

/// Resolved episode plus the server that owns its episode id.
class DanmuMatchFetchResult {
  const DanmuMatchFetchResult({
    required this.label,
    required this.episodeId,
    required this.comments,
    required this.serverUrl,
    required this.serverLabel,
    this.bangumiId,
    this.catalogId,
    this.bangumiTitle,
    this.providerEpisodeNumber,
    this.sidecarSessionId,
    this.typeDescription = '',
    this.verifiedFeature = false,
    this.trusted = false,
    this.fetchSupplement,
    this.promotion,
    this.quality,
    this.posterHintUrl,
  });

  final String label;
  final int episodeId;
  final List<DanmakuComment> comments;
  final String serverUrl;
  final String serverLabel;
  final int? bangumiId;
  final String? catalogId;
  final String? bangumiTitle;

  final Object? sidecarSessionId;
  final int? providerEpisodeNumber;

  /// Only unique automatic matches or confirmed bindings may be reused.
  final bool trusted;
  final String typeDescription;
  final bool verifiedFeature;

  /// Optional one-shot lookup. The caller decides whether the first pool is sparse.
  final Future<DanmuMatchFetchResult?> Function()? fetchSupplement;
  final DanmuPoolQuality? quality;

  /// Unknown-duration preload only. Both pools retain their raw timelines.
  final ({DanmuMatchFetchResult original, int? durationMs})? promotion;

  /// Optional display fallback from the verified primary, never a subject ID.
  final String? posterHintUrl;
}

/// Internal match payload shared by transport and aggregation.
typedef DanmuServerMatch = ({
  int episodeId,
  String animeTitle,
  String episodeTitle,
  int? bangumiId,
  String? catalogId,
  String? posterHintUrl,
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
    this.catalogId,
    this.bangumiTitle,
    this.aliases = const [],
    this.typeDescription = '',
    this.verifiedFeature = false,
    this.provider = '',
    this.posterHintUrl,
    this.providerEpisodeNumber,
    this.mappedOrdinal = false,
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
  final String? catalogId;
  final String? bangumiTitle;
  final String typeDescription;
  final bool verifiedFeature;
  final String provider;
  final String? posterHintUrl;
  // Unlike episodeNumber, this has not been mapped to a season or cour.
  final int? providerEpisodeNumber;
  final bool mappedOrdinal;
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
