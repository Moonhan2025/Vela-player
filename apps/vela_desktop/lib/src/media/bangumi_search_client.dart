import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show Listenable, ValueNotifier, visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:vela_core/vela_core.dart';

import '../app/app_version.dart';
import '../quality/vela_http_client_factory.dart';
import '../quality/network_acceleration_policy.dart';
import '../quality/network_settings.dart';
import '../quality/windows_proxy_resolver.dart';
import '../startup/session_events.dart';
import 'bangumi_data_fallback_client.dart';
import 'bangumi_discovery_cache.dart';
import 'bangumi_series_graph.dart';
import 'episode_still_cache.dart';
import 'stream_cover_cache.dart';
import 'remote/auth/stream_transport/http_hop_client.dart' show HttpHopClient;
import 'remote/auth/stream_transport/request_context.dart' show RequestContext;
import 'remote/auth/stream_transport/transport_types.dart'
    show StreamAddressPolicy, TransportFailure;
import 'stream_episode_match.dart' show stripStreamSeasonBaseAlias;

/// Project dates and absolute ordinals together without changing the loader
/// signature or applying the catalogue's season offset a second time.
final class EpisodeStillTargets extends UnmodifiableMapView<int, DateTime?> {
  EpisodeStillTargets(Map<int, DateTime?> dates, EpisodeAlignment alignment)
      : absolute = Map.unmodifiable({
          for (final e in alignment.absoluteEpisodeNumbers.entries)
            alignment.seasonEpisodeNumbers[e.key] ?? e.value: e.value,
        }),
        super(Map<int, DateTime?>.unmodifiable(dates));

  final Map<int, int> absolute;
}

typedef BangumiSubjectLookup = ({
  BangumiSubjectCandidate? subject,
  String? failureReason,
  bool invalid,
});

enum BangumiFetchStatus { complete, partial, failed }

enum BangumiFetchIssue {
  configuration,
  cancelled,
  offline,
  httpError,
  invalidArgument,
  invalidPayload,
  totalChanged,
  duplicatePage,
  missingPage,
  pageBudget,
  timeout,
}

/// One episode entry from the full typed Bangumi episode catalogue. [rawSort]
/// and [displayNumber] are kept separate so fractional zero, duplicate sorts
/// and non-main types are neither rounded nor merged.
class BangumiEpisodeEntry {
  const BangumiEpisodeEntry({
    required this.externalId,
    required this.type,
    required this.rawSort,
    required this.displayNumber,
    required this.order,
    required this.title,
    this.airDate,
  });

  final int externalId;
  final int type;
  final num rawSort;
  final String displayNumber;
  final int order;
  final String title;
  final DateTime? airDate;

  static String formatDisplayNumber(int type, num sort) {
    final text = _formatNumber(sort);
    if (type == 0) {
      if (sort == sort.truncate()) {
        final digits = sort.toInt().toString();
        return digits.length < 2 ? '0$digits' : digits;
      }
      return text;
    }
    const prefixes = <int, String>{
      1: 'SP',
      2: 'OP',
      3: 'ED',
      4: 'PV',
      5: 'CM',
      6: 'OTH',
    };
    return '${prefixes[type] ?? 'T$type'}$text';
  }

  static String _formatNumber(num value) {
    if (value == value.truncate()) return value.toInt().toString();
    return value.toString();
  }
}

class BangumiEpisodeCatalog {
  const BangumiEpisodeCatalog({
    required this.subjectId,
    required this.episodes,
    required this.status,
    required this.issue,
    this.httpStatus,
    this.expectedTotal,
    this.fromLegacy = false,
  });

  bool weakerThan(BangumiEpisodeCatalog previous) =>
      fromLegacy && (episodes.length < previous.episodes.length ||
          episodes.where((e) => e.type == 0).length <
              previous.episodes.where((e) => e.type == 0).length);

  BangumiEpisodeCatalog truncated(int total) => BangumiEpisodeCatalog(
    subjectId: subjectId, episodes: episodes, status: BangumiFetchStatus.partial,
    issue: BangumiFetchIssue.missingPage, expectedTotal: total, fromLegacy: true,
  );

  final bool fromLegacy;
  final int subjectId;
  final List<BangumiEpisodeEntry> episodes;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;
  final int? expectedTotal;

  bool get isComplete => status == BangumiFetchStatus.complete;
  bool get isPartial => status == BangumiFetchStatus.partial;
  bool get isFailed => status == BangumiFetchStatus.failed;
}

class BangumiSubjectPage {
  const BangumiSubjectPage({
    this.searchRowCount,
    required this.items,
    required this.total,
    required this.offset,
    required this.limit,
    required this.status,
    required this.issue,
    this.httpStatus,
  });

  final List<BangumiSubjectCandidate> items;
  final int? searchRowCount;
  final int total;
  final int offset;
  final int limit;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;

  bool get isComplete => status == BangumiFetchStatus.complete;
}

class BangumiCalendarDay {
  const BangumiCalendarDay({
    required this.weekdayId,
    required this.weekdayCn,
    required this.weekdayEn,
    required this.weekdayJa,
    required this.items,
  });

  final int weekdayId;
  final String weekdayCn;
  final String weekdayEn;
  final String weekdayJa;
  final List<BangumiSubjectCandidate> items;
}

class BangumiCalendarResult {
  const BangumiCalendarResult({
    required this.days,
    required this.status,
    required this.issue,
    this.httpStatus,
  });

  final List<BangumiCalendarDay> days;
  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;

  bool get isComplete => status == BangumiFetchStatus.complete;
}

/// Rating distribution returned by Bangumi `/v0/subjects/{id}`.
class BangumiSubjectRating {
  const BangumiSubjectRating({
    required this.score,
    required this.total,
    this.rank,
    this.counts = const <int, int>{},
  });

  final double score;
  final int total;
  final int? rank;

  /// 1..10 score bucket -> vote count.
  final Map<int, int> counts;

  int countFor(int bucket) => counts[bucket] ?? 0;
}

/// Single tag entry from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectTag {
  const BangumiSubjectTag({required this.name, required this.count});

  final String name;
  final int count;
}

/// Search-only metadata stays on the desktop side of the title contract.
/// Keeping it separate prevents tags from becoming identity/search aliases.
final class _TaggedSubject extends BangumiSubjectCandidate {
  _TaggedSubject(BangumiSubjectCandidate item, this.seriesTags, [this.airDate])
    : super(
        id: item.id, name: item.name, nameCn: item.nameCn, type: item.type,
        episodeCount: item.episodeCount, aliases: item.aliases,
        coverUrl: item.coverUrl, score: item.score, rank: item.rank,
      );

  final DateTime? airDate;
  final Set<String> seriesTags;
}

extension BangumiSearchMetadata on BangumiSubjectCandidate {
  DateTime? get seriesAirDate => switch (this) {
    _TaggedSubject(:final airDate) => airDate,
    _ => null,
  };

  Set<String> get seriesTags => switch (this) {
    _TaggedSubject(:final seriesTags) => seriesTags,
    _ => const {},
  };
}

List<BangumiSubjectCandidate> mergeSearchResults(Iterable<BangumiSubjectCandidate> items) {
  final byId = <int, BangumiSubjectCandidate>{};
  for (final item in items) {
    if (item.id > 0) byId[item.id] = _mergeSearchItem(byId[item.id] ?? item, item);
  }
  return List.unmodifiable(byId.values);
}

BangumiSubjectCandidate _mergeSearchItem(BangumiSubjectCandidate item, BangumiSubjectCandidate? previous) {
  if (previous == null) return item;
  final merged = mergeBangumiAliases(item, previous);
  final tags = {...item.seriesTags, ...previous.seriesTags};
  final date = item.seriesAirDate ?? previous.seriesAirDate;
  return tags.isEmpty && date == null ? merged : _TaggedSubject(merged, Set.unmodifiable(tags), date);
}

/// Collection statistics from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectCollectionStats {
  const BangumiSubjectCollectionStats({
    this.collect = 0,
    this.doing = 0,
    this.wish = 0,
    this.onHold = 0,
    this.dropped = 0,
  });

  final int collect;
  final int doing;
  final int wish;
  final int onHold;
  final int dropped;
}

/// Rich metadata for the v1.2.0 WorkDetailView fetched from Bangumi `/v0/subjects/{id}`.
class BangumiSubjectDetail {
  BangumiSubjectDetail({
    required this.subjectId,
    this.name = '',
    this.nameCn = '',
    this.platform = '',
    this.aliases = const [],
    this.summary = '',
    this.date = '',
    this.eps = 0,
    this.studio,
    this.coverUrl,
    this.rating,
    List<BangumiSubjectTag> tags = const <BangumiSubjectTag>[],
    this.collection = const BangumiSubjectCollectionStats(),
  }) : tags = List.unmodifiable(tags);

  final int subjectId;
  final String name;
  final String nameCn;
  final String platform;
  final List<String> aliases;
  static bool _movieLabel(String value) =>
      const {'剧场版', '劇場版', '电影版', '電影版', '电影', '電影', '映画', 'movie'}.contains(value.trim().toLowerCase());

  bool get isMovie =>
      eps <= 1 &&
      (_movieLabel(platform) ||
          tags.any((tag) => _movieLabel(tag.name)) ||
          MediaTitleSanitizer.hasMovieHint(name) ||
          MediaTitleSanitizer.hasMovieHint(nameCn));

  final String summary;
  final String date;
  final int eps;
  final String? studio;
  final String? coverUrl;
  final BangumiSubjectRating? rating;
  final List<BangumiSubjectTag> tags;
  final BangumiSubjectCollectionStats collection;

  static BangumiSubjectDetail? tryParse(Map<Object?, Object?>? raw) {
    if (raw == null) return null;
    final idRaw = raw['id'];
    final subjectId = idRaw is num ? idRaw.toInt() : 0;
    if (subjectId <= 0) return null;

    final name = raw['name'] is String ? (raw['name']! as String).trim() : '';
    final nameCn = raw['name_cn'] is String
        ? (raw['name_cn']! as String).trim()
        : '';
    final platform = raw['platform'] is String
        ? (raw['platform']! as String).trim()
        : '';
    final summary = raw['summary'] is String
        ? (raw['summary']! as String).trim()
        : '';
    final date = raw['date'] is String ? (raw['date']! as String).trim() : '';
    final epsRaw = raw['total_episodes'] ?? raw['eps'];
    final eps = epsRaw is num ? epsRaw.toInt() : 0;

    String? coverUrl;
    final images = raw['images'];
    if (images is Map<Object?, Object?>) {
      for (final key in const <String>['large', 'common', 'medium', 'grid']) {
        final value = images[key];
        if (value is String && value.trim().isNotEmpty) {
          coverUrl = bangumiCoverUrl(value);
          break;
        }
      }
    }

    BangumiSubjectRating? rating;
    final ratingRaw = raw['rating'];
    if (ratingRaw is Map<Object?, Object?>) {
      final score = ratingRaw['score'] is num
          ? (ratingRaw['score']! as num).toDouble()
          : 0.0;
      final total = ratingRaw['total'] is num
          ? (ratingRaw['total']! as num).toInt()
          : 0;
      final rank = ratingRaw['rank'] is num
          ? (ratingRaw['rank']! as num).toInt()
          : null;
      final counts = <int, int>{};
      final countMap = ratingRaw['count'];
      if (countMap is Map<Object?, Object?>) {
        for (var i = 1; i <= 10; i++) {
          final v = countMap['$i'] ?? countMap[i];
          counts[i] = v is num ? v.toInt() : 0;
        }
      }
      if (score > 0 || total > 0 || counts.values.any((c) => c > 0)) {
        rating = BangumiSubjectRating(
          score: score,
          total: total,
          rank: rank != null && rank > 0 ? rank : null,
          counts: Map<int, int>.unmodifiable(counts),
        );
      }
    }

    final tags = <BangumiSubjectTag>[];
    final tagsRaw = raw['tags'];
    if (tagsRaw is List<Object?>) {
      for (final item in tagsRaw) {
        if (item is String && item.trim().isNotEmpty) {
          tags.add(BangumiSubjectTag(name: item.trim(), count: 0));
          continue;
        }
        if (item is! Map<Object?, Object?>) continue;
        final tagName = item['name'] is String
            ? (item['name']! as String).trim()
            : '';
        if (tagName.isEmpty) continue;
        final count = item['count'] is num ? (item['count']! as num).toInt() : 0;
        tags.add(BangumiSubjectTag(name: tagName, count: count));
      }
      tags.sort((a, b) => b.count.compareTo(a.count));
    }

    var collection = const BangumiSubjectCollectionStats();
    final colRaw = raw['collection'];
    if (colRaw is Map<Object?, Object?>) {
      int readInt(String key) =>
          colRaw[key] is num ? (colRaw[key]! as num).toInt() : 0;
      collection = BangumiSubjectCollectionStats(
        collect: readInt('collect'),
        doing: readInt('doing'),
        wish: readInt('wish'),
        onHold: readInt('on_hold'),
        dropped: readInt('dropped'),
      );
    }

    String? studio;
    final infobox = raw['infobox'];
    if (infobox is List<Object?>) {
      for (final entry in infobox) {
        if (entry is! Map<Object?, Object?>) continue;
        final key = entry['key'] is String ? (entry['key']! as String).trim() : '';
        if (key != '动画制作' && key != '制作') continue;
        final value = entry['value'];
        if (value is String && value.trim().isNotEmpty) {
          studio = value.trim();
          if (key == '动画制作') break;
        } else if (value is List<Object?>) {
          final parts = <String>[];
          for (final item in value) {
            if (item is Map<Object?, Object?>) {
              final v = item['v'];
              if (v is String && v.trim().isNotEmpty) parts.add(v.trim());
            } else if (item is String && item.trim().isNotEmpty) {
              parts.add(item.trim());
            }
          }
          if (parts.isNotEmpty) {
            studio = parts.join(' / ');
            if (key == '动画制作') break;
          }
        }
      }
    }

    return BangumiSubjectDetail(
      aliases: HttpBangumiSearchClient._parseCandidate(raw)?.aliases ?? const [],
      subjectId: subjectId,
      name: name,
      nameCn: nameCn,
      platform: platform,
      summary: summary,
      date: date,
      eps: eps,
      studio: studio,
      coverUrl: coverUrl,
      rating: rating,
      tags: tags,
      collection: collection,
    );
  }
}

/// Thin HTTP adapter for the official Bangumi subject search API.
///
/// Reuse audit (AGENTS.md §7): `package:http` is already a dependency and the
/// injectable-client + `.timeout()` + silent-failure pattern mirrors
/// `ReleaseUpdateChecker` (`src/app/release_update_check.dart`). The
/// `DanmuApiSidecarClient` request chain targets local danmu_api sidecar
/// servers for danmaku binding and cannot be reused for official `api.bgm.tv`
/// title lookups.
///
/// Privacy: only the path-free `cleanKeyword` produced by
/// [BangumiTitleMatcher] / `MediaTitleSanitizer` is ever transmitted; this
/// adapter never inspects or concatenates local file paths.
/// Keeps a proxy-aware [http.Client] in sync with the Windows system proxy.
///
/// The proxy configuration is re-resolved after [ttl] so toggling a proxy
/// client or switching nodes recovers without restarting the app.
/// Result of a lightweight Bangumi API connectivity probe.
class BangumiConnectivityResult {
  const BangumiConnectivityResult({
    required this.ok,
    required this.elapsedMs,
    this.statusCode,
    this.errorMessage,
    this.details = const [],
  });

  final List<String> details;
  final bool ok;
  final int elapsedMs;
  final int? statusCode;
  final String? errorMessage;
}

final class _DeadProxyFallbackClient extends http.BaseClient {
  _DeadProxyFallbackClient({
    required this.proxied,
    required this.createDirectClient,
  });

  final http.Client proxied;
  final http.Client Function() createDirectClient;
  http.Client? _direct;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final settings = VelaNetworkSettingsStore.instance;
    if (settings.loading) await settings.ensureLoaded();
    final revision = settings.bangumiScopeRevision;
    final watcher = _AbortWatcher(request is http.AbortableRequest ? request.abortTrigger : null);
    if (!settings.value.allowsBangumiUri(request.url)) throw http.RequestAbortedException(request.url);
    final clone = HttpBangumiSearchClient._cloneRequest(request);
    try {
      return await proxied.send(request);
    } on http.RequestAbortedException {
      rethrow;
    } catch (e) {
      if (clone == null || (e is! SocketException && e is! http.ClientException)) rethrow;
      if (await watcher.settled() || revision != settings.bangumiScopeRevision ||
          settings != VelaNetworkSettingsStore.instance || !settings.value.allowsBangumiUri(clone.url)) {
        throw http.RequestAbortedException(clone.url);
      }
      return (_direct ??= createDirectClient()).send(clone);
    }
  }

  @override
  void close() {
    proxied.close();
    _direct?.close();
    _direct = null;
    super.close();
  }
}

final class ProxyAwareHttpClientProvider {
  ProxyAwareHttpClientProvider({
    Future<ResolvedProxy> Function()? resolve,
    http.Client Function(ResolvedProxy proxy)? createClient,
    bool Function()? isWindows,
    DateTime Function()? clock,
    this.ttl = defaultTtl,
  }) : _resolve = resolve ?? (() => WindowsProxyResolver().resolveFromSettings()),
       _createClient = createClient ?? _defaultCreateClient,
       _isWindows = isWindows ?? (() => Platform.isWindows),
       _clock = clock ?? DateTime.now;

  static const String directSignature = 'DIRECT';
  static const Duration defaultTtl = Duration(seconds: 4);

  final Future<ResolvedProxy> Function() _resolve;
  final http.Client Function(ResolvedProxy proxy) _createClient;
  final bool Function() _isWindows;
  final DateTime Function() _clock;
  final Duration ttl;

  http.Client? _client;
  String? _signature;
  DateTime? _lastResolvedAt;
  int _lastSettingsRevision = -1;
  Future<http.Client>? _refreshing;

  bool get usesProxy {
    final signature = _signature;
    return signature != null && signature != directSignature;
  }

  @visibleForTesting
  static http.Client withDeadProxyFallback(http.Client proxy, http.Client Function() direct) =>
      _DeadProxyFallbackClient(proxied: proxy, createDirectClient: direct);

  static http.Client _defaultCreateDirectClient() {
    return IOClient(VelaHttpClientFactory.open(ResolvedProxy.direct));
  }

  static http.Client _defaultCreateClient(ResolvedProxy resolved) {
    final ioClient = IOClient(VelaHttpClientFactory.open(resolved));
    if (resolved.diagnosticMode == DiagnosticProxyMode.system &&
        !resolved.isDirect &&
        !resolved.hasError) {
      return _DeadProxyFallbackClient(
        proxied: ioClient,
        createDirectClient: _defaultCreateDirectClient,
      );
    }
    return ioClient;
  }

  Future<http.Client> acquire() {
    final existing = _client;
    final last = _lastResolvedAt;
    final currentRevision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    if (existing != null &&
        last != null &&
        _lastSettingsRevision == currentRevision &&
        _clock().difference(last) < ttl) {
      return Future<http.Client>.value(existing);
    }
    final mode = VelaNetworkSettingsStore.instance.value.proxyMode;
    if (!_isWindows() && mode == VelaProxyMode.direct) {
      if (existing != null && _signature == directSignature) {
        _lastSettingsRevision = currentRevision;
        _lastResolvedAt = _clock();
        return Future<http.Client>.value(existing);
      }
      final client = _defaultCreateDirectClient();
      _client = client;
      _signature = directSignature;
      _lastSettingsRevision = currentRevision;
      _lastResolvedAt = _clock();
      if (existing != null) {
        try {
          existing.close();
        } catch (_) {}
      }
      return Future<http.Client>.value(client);
    }
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;
    final future = _resolveAndSwap();
    _refreshing = future;
    return future.whenComplete(() {
      if (identical(_refreshing, future)) _refreshing = null;
    });
  }

  /// Forces an immediate proxy re-resolution; changed proxy settings swap in a
  /// fresh client and close the old one.
  Future<http.Client> refresh() {
    final inFlight = _refreshing;
    if (inFlight != null) return inFlight;
    final future = _resolveAndSwap();
    _refreshing = future;
    return future.whenComplete(() {
      if (identical(_refreshing, future)) _refreshing = null;
    });
  }

  Future<http.Client> _resolveAndSwap() async {
    final revisionAtStart = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    ResolvedProxy resolved;
    try {
      resolved = await _resolve();
    } catch (_) {
      resolved = ResolvedProxy.direct;
    }
    if (revisionAtStart != VelaNetworkSettingsStore.instance.bangumiScopeRevision) {
      return _resolveAndSwap();
    }
    var signature = resolved.hasError || resolved.isDirect
        ? directSignature
        : '${resolved.diagnosticMode.name}:${resolved.proxyUri}';
    final now = _clock();
    final old = _client;
    final oldSignature = _signature;
    if (old != null && oldSignature == signature) {
      _lastResolvedAt = now;
      _lastSettingsRevision = revisionAtStart;
      return old;
    }
    http.Client client;
    try {
      client = _createClient(resolved);
    } catch (_) {
      client = _defaultCreateDirectClient();
      signature = directSignature;
      if (old != null && oldSignature == signature) {
        _lastResolvedAt = now;
        _lastSettingsRevision = revisionAtStart;
        client.close();
        return old;
      }
    }
    _client = client;
    _signature = signature;
    _lastResolvedAt = now;
    _lastSettingsRevision = revisionAtStart;
    if (old != null) {
      try {
        old.close();
      } catch (_) {}
    }
    return client;
  }

  void close() {
    final client = _client;
    _client = null;
    _signature = null;
    _lastResolvedAt = null;
    _lastSettingsRevision = -1;
    _refreshing = null;
    if (client != null) {
      try {
        client.close();
      } catch (_) {}
    }
  }
}

enum _EpisodeApi { v0, next, legacy, mirror }

class HttpBangumiSearchClient implements AbortableBangumiSearchClient {
  HttpBangumiSearchClient({
    BangumiDataFallbackClient? fallback,
    Directory? stillDirectory,
    http.Client? client,
    String? baseUrl,
    this.timeout = const Duration(seconds: 15),
    DateTime Function()? clock,
    ProxyAwareHttpClientProvider? proxyClientProvider,
  })  : _fallback = fallback ?? (client == null ? BangumiDataFallbackClient.shared : null),
        _stillDisk = client == null || stillDirectory != null ? EpisodeStillCache(stillDirectory) : null,
        _client = client,
        _explicitBaseUrl = baseUrl,
        _ownsClient = client == null,
        _clock = clock ?? DateTime.now,
        _proxyProvider = client == null
            ? (proxyClientProvider ?? ProxyAwareHttpClientProvider(clock: clock))
            : null;

  final http.Client? _client;
  final String? _explicitBaseUrl;
  final bool _ownsClient;
  final DateTime Function() _clock;
  final ProxyAwareHttpClientProvider? _proxyProvider;

  /// Effective Bangumi API root; dynamically tracks [VelaNetworkSettingsStore]
  /// unless overridden explicitly for tests.
  String get baseUrl =>
      _explicitBaseUrl?.trim().replaceFirst(RegExp(r'/+$'), '') ??
      VelaNetworkSettingsStore.instance.value.effectiveBangumiBaseUrl;

  bool get officialDefault =>
      _explicitBaseUrl == null &&
      !VelaNetworkSettingsStore.instance.value.usesCustomBangumiBaseUrl &&
      Uri.tryParse(baseUrl)?.origin == VelaNetworkSettings.defaultBangumiBaseUrl &&
      const ['', '/'].contains(Uri.parse(baseUrl).path);

  bool allowsUri(Uri uri) {
    if (!VelaNetworkSettingsStore.instance.value.allowsBangumiUri(uri)) return false;
    if (officialDefault) return true;
    final root = Uri.tryParse(baseUrl);
    return root != null && VelaNetworkSettings.withinBangumiRoot(root, uri);
  }

  /// Per-request upper bound, defaulting to 15 seconds.
  final Duration timeout;

  /// Descriptive User-Agent as required by the Bangumi API usage policy.
  static const String userAgent =
      'Moonhan2025/VelaPlayer/$kAppVersion (https://github.com/Moonhan2025/Vela-player)';

  /// The exact endpoint queried; exposed so tests can assert the contract.
  Uri get searchUri => Uri.parse('$baseUrl/v0/search/subjects?limit=10');

  Future<BangumiConnectivityResult> testConnectivity({
    Duration? timeout,
  }) async {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (network.corrupt) {
      return const BangumiConnectivityResult(ok: false, elapsedMs: 0, errorMessage: 'Bangumi 配置损坏，请重新设置');
    }
    final stop = Completer<void>();
    void cancel() { if (!stop.isCompleted) stop.complete(); }
    network.bangumiChanges.addListener(cancel);
    try {
      return await Future.any([
        _probeConnectivity(stop, timeout),
        stop.future.then((_) => const BangumiConnectivityResult(ok: false, elapsedMs: 0, errorMessage: '网络设置已变更')),
      ]);
    } finally {
      network.bangumiChanges.removeListener(cancel);
      cancel();
    }
  }

  Future<BangumiConnectivityResult> _probeConnectivity(Completer<void> stop, Duration? timeout) async {
    final watch = Stopwatch()..start();
    final limit = timeout ?? this.timeout;
    final details = List.filled(4, '', growable: true);
    const labels = ['日历', '当季新番', '分集接口', '封面'];
    final failures = <String>[];
    Uri? cover;
    int? status;
    Future<void> probe(
      String label,
      http.Request request,
      void Function(http.Response) check,
    ) async {
      final slot = labels.indexOf(label);
      final timer = Stopwatch()..start();
      request.followRedirects = false;
      request.headers['User-Agent'] = userAgent;
      try {
        final response = await _ensureClient()
            .then((client) {
              if (stop.isCompleted || !allowsUri(request.url)) throw const FormatException();
              return client.send(http.AbortableRequest(request.method, request.url, abortTrigger: stop.future)
                ..followRedirects = false
                ..headers.addAll(request.headers)
                ..bodyBytes = request.bodyBytes);
            })
            .then(http.Response.fromStream)
            .timeout(limit);
        if (response.statusCode != 200) {
          status ??= response.statusCode;
          throw HttpException('HTTP ${response.statusCode}');
        }
        check(response);
        details[slot] = '$label ✓ 200 · ${timer.elapsedMilliseconds} ms';
      } catch (error) {
        final reason = switch (error) {
          TimeoutException() => 'Bangumi 服务响应超时',
          TlsException() => 'TLS 握手失败',
          SocketException(:final message) =>
            message.toLowerCase().contains('lookup') ? 'DNS 解析失败' : 'TCP 连接失败',
          HttpException(:final message) => message,
          FormatException() => '数据解析失败或为空',
          ProxyUnavailable() => '代理不可用',
          _ => '网络连接失败',
        };
        failures.add('$label $reason');
        details[slot] = '$label ✗ $reason · ${timer.elapsedMilliseconds} ms';
      }
    }

    void validate(Iterable<Object?> items) {
      final parsed = items
          .map(_parseCandidate)
          .whereType<BangumiSubjectCandidate>();
      if (parsed.isEmpty) throw const FormatException();
      for (final item in parsed) {
        final uri = Uri.tryParse(item.coverUrl ?? '');
        if (uri != null &&
            uri.userInfo.isEmpty &&
            uri.port == 443 &&
            uri.scheme == 'https' &&
            (uri.host == 'bgm.tv' || uri.host.endsWith('.bgm.tv'))) {
          cover ??= uri;
        }
      }
    }

    await Future.wait([
      probe('日历', http.Request('GET', Uri.parse('$baseUrl/calendar')), (r) {
        final data = jsonDecode(utf8.decode(r.bodyBytes));
        if (data is! List ||
            !data.every(
              (d) =>
                  d is Map &&
                  d['weekday'] is Map &&
                  d['weekday']['id'] is int &&
                  d['items'] is List,
            )) {
          throw const FormatException();
        }
        validate(data.expand((d) => d['items'] as List));
      }),
      probe(
        '当季新番',
        http.Request(
            'POST',
            Uri.parse('$baseUrl/v0/search/subjects?limit=20&offset=0'),
          )
          ..headers['Content-Type'] = 'application/json'
          ..body = jsonEncode(_seasonBody(_clock())),
        (r) {
          final data = jsonDecode(utf8.decode(r.bodyBytes));
          if (data is! Map || data['total'] is! int || data['data'] is! List) {
            throw const FormatException();
          }
          validate(data['data'] as List);
        },
      ),
      probe('分集接口', http.Request('GET', Uri.parse('$baseUrl/v0/episodes?subject_id=12&limit=1&offset=0')), (
        r,
      ) {
        final json = jsonDecode(utf8.decode(r.bodyBytes));
        if (json is! Map ||
            json['total'] is! int ||
            (json['total'] as int) <= 0 ||
            json['data'] is! List ||
            json['data'].length != 1 ||
            _parseEpisodeEntry(json['data'][0], 0) == null ||
            json['data'][0]['subject_id'] != 12) {
          throw const FormatException();
        }
      }),
    ]);
    if (!officialDefault) {
      details[3] = '封面未检测（当前仅允许访问自定义源）';
    } else if (cover != null) {
      await probe('封面', http.Request('GET', cover!), (r) {
        if (r.bodyBytes.isEmpty ||
            !(r.headers['content-type'] ?? '').startsWith('image/')) {
          throw const FormatException();
        }
      });
    } else {
      details[3] = '封面未检测（无官方图片地址）';
    }
    details.add(
      '离线放送表 · ${await BangumiDataFallbackClient.shared.localStatus()}',
    );
    return BangumiConnectivityResult(
      ok: failures.isEmpty,
      elapsedMs: watch.elapsedMilliseconds,
      statusCode: status ?? (failures.isEmpty ? 200 : null),
      errorMessage: failures.isEmpty
          ? null
          : '${details[0].contains('✓') ? '部分接口异常，' : ''}${failures.join('，')}',
      details: details,
    );
  }

  /// Resolves the owned client; honours unified [VelaNetworkSettings] and
  /// periodically refreshes (fail-open to a plain client on any error).
  Future<http.Client> _ensureClient() {
    final existing = _client;
    if (existing != null) return Future<http.Client>.value(existing);
    final provider = _proxyProvider;
    if (provider != null) return provider.acquire();
    return Future<http.Client>.error(
      StateError('HttpBangumiSearchClient has no HTTP client'),
    );
  }

  static Future<http.Client> createProxiedClient() async {
    return VelaHttpClientFactory.create(bangumi: true);
  }

  @override
  Future<List<BangumiSubjectCandidate>> searchAnime(
    String cleanKeyword, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty) return const <BangumiSubjectCandidate>[];
    final key = (baseUrl, keyword, 10, -1);
    final cached = _cachedSearch(key, bypassCache);
    if (cached != null) return cached.items;
    var items = await _searchOnce(keyword, abortTrigger);
    if (items != null && items.isEmpty) {
      final variant = _variant(keyword);
      if (variant != keyword) items = await _searchOnce(variant, abortTrigger);
    }
    if (items == null) return const [];
    final page = BangumiSubjectPage(
      items: List.unmodifiable(items), total: items.length, limit: 10,
      offset: 0, status: BangumiFetchStatus.complete, issue: null,
    );
    _rememberSearch(key, page);
    return page.items;
  }

  Future<List<BangumiSubjectCandidate>?> _searchOnce(String keyword, Future<void>? abortTrigger) async {

    final request = http.AbortableRequest(
      'POST',
      searchUri,
      abortTrigger: abortTrigger,
    )
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(<String, Object?>{
        'keyword': keyword,
        'filter': <String, Object?>{'type': <int>[2]},
      });
    final decoded = await _readResponse(request);
    final data = decoded.body?['data'];
    if (data is! List<Object?>) {
      // A transport failure must not become a persisted negative match.
      if (abortTrigger != null) throw const HttpException('Bangumi unavailable');
      return null;
    }
    return [for (final entry in data) ?_parseCandidate(entry)];
  }

  Future<Map<int, String>> episodeTitles(int id, {Future<void>? abortTrigger}) async {
    final catalog = await fetchEpisodeCatalog(id, mainOnly: true, abortTrigger: abortTrigger);
    if (!catalog.isComplete) {
      if (abortTrigger != null) throw const HttpException('Episode list unavailable');
      return {};
    }
    final result = <int, String>{};
    for (final item in catalog.episodes.where((e) => e.type == 0)) {
      final sort = item.rawSort;
      if (sort != sort.toInt() || result.containsKey(sort)) return {};
      result[sort.toInt()] = item.title;
    }
    return result;
  }

  /// Redirects are evidence of an obsolete binding. Never follow Location.
  Future<BangumiSubjectLookup> lookupAnimeSubject(int id, {Future<void>? abortTrigger}) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final rich = _detailFlights[(baseUrl, VelaNetworkSettingsStore.instance.bangumiScopeRevision, id)];
    if (rich != null) {
      final detail = await (abortTrigger == null
          ? rich
          : Future.any([rich, abortTrigger.then((_) => null)]));
      if (detail != null) {
        return (
          subject: BangumiSubjectCandidate(
            id: id,
            name: detail.name,
            nameCn: detail.nameCn,
            episodeCount: detail.eps,
            aliases: detail.aliases,
            coverUrl: detail.coverUrl,
          ),
          failureReason: null,
          invalid: false,
        );
      }
      if (await _AbortWatcher(abortTrigger).settled()) {
        return (subject: null, failureReason: 'bangumi_subject_unavailable', invalid: false);
      }
    }
    final request = http.AbortableRequest(
      'GET',
      Uri.parse('$baseUrl/v0/subjects/$id'),
      abortTrigger: abortTrigger,
    )..followRedirects = false;
    final response = await _readResponse(request);
    if (const {301, 302, 303, 307, 308}.contains(response.status)) {
      return (subject: null, failureReason: 'bangumi_subject_redirect', invalid: true);
    }
    if (response.status == 404 || response.status == 410) {
      return (subject: null, failureReason: 'bangumi_subject_missing', invalid: true);
    }
    final actualId = response.body?['id'];
    if (actualId is int && actualId != id) {
      return (subject: null, failureReason: 'bangumi_subject_id_mismatch', invalid: true);
    }
    final subject = _parseCandidate(response.body);
    return (
      subject: subject,
      failureReason: subject == null ? 'bangumi_subject_unavailable' : null,
      invalid: false,
    );
  }

  final _malIds = <(String, int), int>{};
  static int? _linkedMalId(Map<Object?, Object?> body) {
    final fields = body['infobox'];
    if (fields is! List) return null;
    final ids = <int>{};
    for (final field in fields.whereType<Map<Object?, Object?>>()) {
      final value = field['value'];
      for (final entry in value is List ? value : [value]) {
        final raw = entry is Map ? entry['v'] : entry;
        if (raw is! String) continue;
        final link = RegExp(
          r'^https?://(?:www\.)?myanimelist\.net/anime/([1-9]\d*)(?:[/?#]|$)',
        ).firstMatch(raw.trim());
        final id = int.tryParse(link?.group(1) ?? '');
        if (id != null) ids.add(id);
      }
    }
    return ids.length == 1 ? ids.single : null;
  }

  final _sessionDetailCache = <(String, int), (DateTime, BangumiSubjectDetail)>{};
  final _detailFlights = <(String, int, int), Future<BangumiSubjectDetail?>>{};

  // Rich requests must never subscribe to history's title-only projection.
  Future<BangumiSubjectDetail?> streamSubjectDetail(
    int id, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final key = (baseUrl, VelaNetworkSettingsStore.instance.bangumiScopeRevision, id);
    if (bypassCache) _detailFlights.remove(key);
    final flight = _detailFlights.putIfAbsent(key, () {
      late final Future<BangumiSubjectDetail?> pending;
      pending = fetchSubjectDetail(id, bypassCache: bypassCache)
          .then(
            (value) =>
                key.$2 == VelaNetworkSettingsStore.instance.bangumiScopeRevision && value?.subjectId == id
                ? value
                : null,
          )
          .whenComplete(() {
            if (identical(_detailFlights[key], pending)) _detailFlights.remove(key);
          });
      return pending;
    });
    return abortTrigger == null ? flight : Future.any([flight, abortTrigger.then((_) => null)]);
  }

  /// Fetches rich subject detail (summary, rating distribution, tags,
  /// collection stats, studio) with a session-level memory cache. Returns
  /// `null` silently on any error so detail view & playback never block.
  Future<BangumiSubjectDetail?> fetchSubjectDetail(
    int subjectId, {
    Future<void>? abortTrigger,
    bool bypassCache = false,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    if (subjectId <= 0) return null;
    final key = (baseUrl, subjectId);
    final cached = _sessionDetailCache[key];
    if (!bypassCache &&
        cached != null &&
        _clock().difference(cached.$1) < const Duration(minutes: 10)) {
      return cached.$2;
    }
    try {
      final request = http.AbortableRequest(
        'GET',
        Uri.parse('$baseUrl/v0/subjects/$subjectId'),
        abortTrigger: abortTrigger,
      )..followRedirects = false;
      final response = await _readResponse(request);
      if (response.status != 200 || response.body == null) return null;
      final body = response.body!;
      if (body['id'] != subjectId ||
          (body.containsKey('type') && body['type'] != 2)) {
        return null;
      }
      final detail = BangumiSubjectDetail.tryParse(body);
      if (detail != null && detail.subjectId == subjectId) {
        if (bypassCache || identical(_sessionDetailCache[key], cached)) {
          _malIds.remove(key);
          final mal = _linkedMalId(response.body!);
          if (mal != null) _malIds[key] = mal;
          if (_sessionDetailCache.length >= 256) {
            _sessionDetailCache.remove(_sessionDetailCache.keys.first);
          }
          _sessionDetailCache[key] = (_clock(), detail);
        }
      }
      return detail;
    } catch (_) {
      return null;
    }
  }

  /// Full typed episode catalogue with paging. All episode types are returned
  /// (no `type` query filter); duplicate sorts are preserved. Partial/failed
  /// results are reported explicitly and never masquerade as complete.
  Future<BangumiEpisodeCatalog> fetchEpisodeCatalog(
    int subjectId, {
    int pageSize = 100,
    int maxPages = 20,
    int? knownCount,
    int trustedTotal = 0,
    bool mainOnly = false,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final watcher = _AbortWatcher(abortTrigger);
    final settings = VelaNetworkSettingsStore.instance;
    if (settings.corrupt) {
      return BangumiEpisodeCatalog(subjectId: subjectId, episodes: const [],
          status: BangumiFetchStatus.failed, issue: BangumiFetchIssue.configuration);
    }
    final revision = settings.bangumiScopeRevision;
    final root = baseUrl;
    final hedge = officialDefault;
    final done = Completer<BangumiEpisodeCatalog>();
    final stop = Completer<void>();
    final attempts = <_EpisodeApi, BangumiEpisodeCatalog>{};
    final started = <_EpisodeApi>{};
    BangumiEpisodeCatalog? denied;
    var observedTotal = trustedTotal;
    Timer? timer;
    void finish(BangumiEpisodeCatalog result) {
      if (done.isCompleted) return;
      timer?.cancel();
      stop.complete();
      done.complete(result);
    }

    void cancel() => finish(
      BangumiEpisodeCatalog(
        subjectId: subjectId,
        episodes: const [],
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.cancelled,
      ),
    );
    late final void Function() armHedge;
    Future<void> start(_EpisodeApi api) async {
      if (done.isCompleted || denied != null || !started.add(api)) return;
      BangumiEpisodeCatalog result;
      try {
        result = await _episodePages(
          subjectId,
          api,
          root,
          pageSize: pageSize,
          maxPages: maxPages,
          knownCount: knownCount,
          abortTrigger: stop.future,
          mainOnly: mainOnly,
          observedTotal: () => observedTotal,
          observe: (count) { if (count > observedTotal) observedTotal = count; },
          onSend: api == _EpisodeApi.v0 && hedge ? armHedge : null,
        );
      } catch (_) {
        result = BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: const [],
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.invalidPayload,
        );
      }
      if (done.isCompleted) return;
      if (settings.bangumiScopeRevision != revision || watcher._cancelled) return cancel();
      attempts[api] = result;
      final status = result.httpStatus ?? 0;
      if (!hedge || result.isComplete && result.episodes.isNotEmpty) {
        finish(result);
        return;
      }
      if (const [400, 401, 403, 429].contains(status)) denied ??= result;
      if (denied != null) {
        timer?.cancel();
        if (attempts.length == started.length) finish(denied!);
        return;
      }
      if (api == _EpisodeApi.v0) {
        timer?.cancel();
        if (status >= 500 ||
            result.issue == BangumiFetchIssue.timeout ||
            result.issue == BangumiFetchIssue.offline) {
          unawaited(start(_EpisodeApi.next));
        }
      } else if (api == _EpisodeApi.next) {
        unawaited(start(_EpisodeApi.legacy));
      }
      if (attempts.length != started.length) return;
      final results = _EpisodeApi.values.map((a) => attempts[a]).nonNulls;
      if (!started.contains(_EpisodeApi.mirror) &&
          attempts.containsKey(_EpisodeApi.legacy) &&
          NetworkAccelerationPolicy(settings.value).backup != null &&
          results.any(
            (r) =>
                r.issue == BangumiFetchIssue.timeout ||
                r.issue == BangumiFetchIssue.offline ||
                (r.httpStatus ?? 0) >= 500,
          )) {
        unawaited(start(_EpisodeApi.mirror));
        return;
      }
      finish(
        results.where((r) => r.isPartial).firstOrNull ??
            results.where((r) => (r.httpStatus ?? 0) >= 500).firstOrNull ??
            results.where((r) => r.issue == BangumiFetchIssue.httpError).firstOrNull ??
            results.where((r) => r.issue == BangumiFetchIssue.timeout).firstOrNull ??
            results.first,
      );
    }

    if (await watcher.settled() || revision != settings.bangumiScopeRevision) {
      cancel();
      return done.future;
    }
    _episodeCancels.add(cancel);
    settings.bangumiChanges.addListener(cancel);
    abortTrigger?.then((_) => cancel());
    try {
      armHedge = () {
        if (!done.isCompleted) {
          timer ??= Timer(const Duration(milliseconds: 4500), () => start(_EpisodeApi.next));
        }
      };
      unawaited(start(_EpisodeApi.v0));
      return await done.future;
    } finally {
      _episodeCancels.remove(cancel);
      settings.bangumiChanges.removeListener(cancel);
      timer?.cancel();
    }
  }

  Future<BangumiEpisodeCatalog> _episodePages(
    int subjectId,
    _EpisodeApi api,
    String root, {
    required bool mainOnly,
    required int Function() observedTotal,
    required void Function(int) observe,
    void Function()? onSend,
    int? knownCount,
    int pageSize = 100,
    int maxPages = 20,
    Future<void>? abortTrigger,
  }) async {
    BangumiEpisodeCatalog failed(
      BangumiFetchIssue issue, {
      int? httpStatus,
      int? expectedTotal,
    }) =>
        BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: const <BangumiEpisodeEntry>[],
          status: BangumiFetchStatus.failed,
          issue: issue,
          httpStatus: httpStatus,
          expectedTotal: expectedTotal,
        );
    if (subjectId <= 0 || pageSize < 1 || pageSize > 100 || maxPages < 1) {
      return failed(BangumiFetchIssue.invalidArgument);
    }
    final watcher = _AbortWatcher(abortTrigger);
    final entries = <BangumiEpisodeEntry>[];
    final seenIds = <int>{};
    int? expectedTotal;
    var offset = 0;
    var pages = 0;
    while (true) {
      if (await watcher.settled()) {
        return failed(BangumiFetchIssue.cancelled, expectedTotal: expectedTotal);
      }
      if (expectedTotal != null && offset >= expectedTotal) break;
      if (pages >= maxPages) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.pageBudget,
          expectedTotal: expectedTotal,
        );
      }
      final request = http.AbortableRequest(
        'GET',
        Uri.parse(switch (api) {
          _EpisodeApi.v0 || _EpisodeApi.mirror =>
            '$root/v0/episodes?subject_id=$subjectId${mainOnly ? '&type=0' : ''}&limit=$pageSize&offset=$offset',
          _EpisodeApi.next =>
            'https://next.bgm.tv/p1/subjects/$subjectId/episodes?limit=$pageSize&offset=$offset',
          _EpisodeApi.legacy => '$root/subject/$subjectId/ep',
        }),
        abortTrigger: abortTrigger,
      );
      final response = await _readJson(
        request,
        catalog: true,
        mirror: api == _EpisodeApi.mirror,
        onSend: onSend,
      );
      if (await watcher.settled()) {
        return failed(BangumiFetchIssue.cancelled, expectedTotal: expectedTotal);
      }
      if (response.status == 0) {
        return failed(
          response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
          expectedTotal: expectedTotal,
        );
      }
      if (response.status != 200) {
        return failed(
          BangumiFetchIssue.httpError,
          httpStatus: response.status,
          expectedTotal: expectedTotal,
        );
      }
      final body = response.body;
      if (body is! Map<Object?, Object?>) {
        return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
      }
      final legacy = api == _EpisodeApi.legacy;
      final data = body[legacy ? 'eps' : 'data'];
      if (legacy && (body['id'] is! int || body['id'] != subjectId || data is! List || data.isEmpty)) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final total = legacy && data is List ? data.length : body['total'];
      if (total is! int || total < 0 || data is! List<Object?>) {
        return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
      }
      // A declared count is a lower bound for Legacy even if a row in
      // this page later fails decoding. Never reuse the malformed rows.
      if (!legacy) observe(total);
      if (expectedTotal == null) {
        expectedTotal = total;
      } else if (total != expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      if (offset > expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      pages++;
      final parsedPage = <BangumiEpisodeEntry>[];
      for (var i = 0; i < data.length; i++) {
        final row = data[i];
        if (row is! Map ||
            (api == _EpisodeApi.next && (row['subjectID'] is! int || row['subjectID'] != subjectId)) ||
            (row.containsKey('subject_id') && row['subject_id'] != subjectId)) {
          return failed(BangumiFetchIssue.invalidPayload);
        }
        final entry = _parseEpisodeEntry(
          api == _EpisodeApi.next ? {...row, 'name_cn': row['nameCN']} : row,
          entries.length + i,
        );
        if (entry == null) {
          return failed(BangumiFetchIssue.invalidPayload, expectedTotal: expectedTotal);
        }
        if (!seenIds.add(entry.externalId)) {
          return failed(BangumiFetchIssue.duplicatePage, expectedTotal: expectedTotal);
        }
        parsedPage.add(entry);
      }
      if (offset + data.length > expectedTotal) {
        return failed(BangumiFetchIssue.totalChanged, expectedTotal: expectedTotal);
      }
      entries.addAll(parsedPage);
      // A detail request may have completed while V0 and P1 were in flight.
      final detailCount = _sessionDetailCache[(root, subjectId)]?.$2.eps ?? 0;
      final minimum = (knownCount ?? 0) > detailCount ? knownCount! : detailCount;
      if (legacy &&
          (observedTotal() > entries.length || minimum > entries.where((e) => e.type == 0).length ||
              (body['total'] is int && (body['total'] as int) > entries.length))) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.missingPage,
          expectedTotal: [minimum, observedTotal(), if (body['total'] is int) body['total'] as int].reduce((a,b) => a > b ? a : b),
        );
      }
      offset += data.length;
      if (offset >= expectedTotal) break;
      if (data.length < pageSize) {
        return BangumiEpisodeCatalog(
          subjectId: subjectId,
          episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
          status: BangumiFetchStatus.partial,
          issue: BangumiFetchIssue.missingPage,
          expectedTotal: expectedTotal,
        );
      }
    }
    return BangumiEpisodeCatalog(
      subjectId: subjectId,
      episodes: List<BangumiEpisodeEntry>.unmodifiable(entries),
      fromLegacy: api == _EpisodeApi.legacy,
      status: BangumiFetchStatus.complete,
      issue: null,
      expectedTotal: expectedTotal,
    );
  }

  // A negative offset distinguishes the title matcher's unpaged endpoint.
  final _pages = <(String, String, int, int), (DateTime, BangumiSubjectPage, String)>{};

  BangumiSubjectPage? _cachedSearch((String, String, int, int) key, bool bypass) {
    final hit = _pages.remove(key);
    if (bypass || hit == null || _clock().difference(hit.$1) >= const Duration(minutes: 10)) return null;
    _pages[key] = hit;
    return hit.$2;
  }

  void _rememberSearch((String, String, int, int) key, BangumiSubjectPage page, [String? term]) {
    _pages[key] = (_clock(), page, term ?? key.$2);
    if (_pages.length > 64) _pages.remove(_pages.keys.first);
  }

  static String _variant(String keyword) {
    final base = stripStreamSeasonBaseAlias(keyword);
    if (base != null && base.isNotEmpty && base != keyword) return base;
    final simple = DanmakuTextConverter.convert(keyword, DanmakuScriptMode.toSimplified);
    return simple != keyword ? simple : DanmakuTextConverter.convert(keyword, DanmakuScriptMode.toTraditional);
  }

  Future<BangumiSubjectPage> searchAnimePage(
    String cleanKeyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) => _searchPage(cleanKeyword, bypassCache: bypassCache,
      limit: limit, offset: offset, abortTrigger: abortTrigger, baseOnly: false);

  Future<BangumiSubjectPage> searchAnimeBasePage(
    String cleanKeyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) => _searchPage(cleanKeyword, bypassCache: bypassCache,
      limit: limit, offset: offset, abortTrigger: abortTrigger, baseOnly: true);

  Future<BangumiSubjectPage> _searchPage(
    String cleanKeyword, {
    required bool baseOnly,
    required bool bypassCache,
    required int limit,
    required int offset,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final keyword = cleanKeyword.trim();
    if (keyword.isEmpty || limit < 1 || limit > 100 || offset < 0) {
      return Future<BangumiSubjectPage>.value(BangumiSubjectPage(
        items: const <BangumiSubjectCandidate>[],
        total: 0,
        offset: offset,
        limit: limit,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.invalidArgument,
      ));
    }
    final revision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    final scope = baseOnly ? 'base:$revision:$baseUrl' : baseUrl;
    final key = (scope, keyword, limit, offset);
    final hit = _cachedSearch(key, bypassCache);
    if (hit != null) return Future.value(hit);
    Future<BangumiSubjectPage> fetch(String term) => _fetchSubjectPage(
      <String, Object?>{
        'keyword': term,
        'filter': <String, Object?>{'type': <int>[2]},
      },
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
    // Subsequent pages must follow the same variant as the first page.
    final firstPage = _pages[(scope, keyword, limit, 0)];
    var term = offset > 0 && firstPage != null && !bypassCache &&
            _clock().difference(firstPage.$1) < const Duration(minutes: 10)
        ? firstPage.$3 : keyword;
    return fetch(term).then((first) async {
      var page = first;
      if (offset == 0 && first.isComplete && first.items.isEmpty) {
        if (await _AbortWatcher(abortTrigger).settled()) return first;
        term = _variant(keyword);
        if (term != keyword) page = await fetch(term);
      }
      if (baseOnly && (await _AbortWatcher(abortTrigger).settled() ||
          revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision)) {
        return BangumiSubjectPage(
          items: const [], total: 0, offset: offset, limit: limit,
          status: BangumiFetchStatus.failed, issue: BangumiFetchIssue.cancelled,
        );
      }
      if (page.isComplete) {
        if (offset == 0) {
          if (!baseOnly && page.items.isNotEmpty) {
            page = await _withSeasonLinks(page, abortTrigger);
            if (await _AbortWatcher(abortTrigger).settled()) {
              return BangumiSubjectPage(
                items: const [],
                total: 0,
                offset: offset,
                limit: limit,
                status: BangumiFetchStatus.failed,
                issue: BangumiFetchIssue.cancelled,
              );
            }
          }
          _pages.removeWhere(
            (k, _) => k.$1 == key.$1 && k.$2 == keyword && k.$3 == limit && k.$4 > 0,
          );
        }
        _rememberSearch(key, page, term);
      }
      return page;
    });
  }

  final _graphs = <(String, int, int, int), BangumiSeriesGraph>{};
  final _seriesFlights = <(String, int, int, int), SeriesFlight>{};

  (String, int, int, int) _graphKey(int id) =>
      (baseUrl, VelaNetworkSettingsStore.instance.bangumiScopeRevision, id, 1);

  BangumiSeriesGraph? cachedSeriesGraph(int subjectId) {
    final key = _graphKey(subjectId);
    final hit = _graphs[key];
    if (hit == null || _clock().difference(hit.fetchedAt) >= const Duration(minutes: 10)) {
      _graphs.remove(key);
      return null;
    }
    return hit;
  }

  Future<BangumiSeriesGraph?> fetchSeriesGraph(
    BangumiSubjectCandidate root, {
    bool bypassCache = false,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    if (await _AbortWatcher(abortTrigger).settled()) return null;
    if (root.id <= 0 || root.type != 2 ||
        (root.name.trim().isEmpty && root.nameCn.trim().isEmpty)) {
      return null;
    }
    final key = _graphKey(root.id);
    final hit = cachedSeriesGraph(root.id);
    if (!bypassCache && hit != null) return hit;
    final pending = _seriesFlights[key];
    if (pending != null && !pending.stop.isCompleted) return pending.observe(abortTrigger);
    final flight = _seriesFlights[key] = SeriesFlight();
    final abort = flight.stop.future;
    bool cancelled() => flight.stop.isCompleted || key != _graphKey(root.id);
    final network = VelaNetworkSettingsStore.instance.bangumiChanges;
    void invalidate() {
      if (!flight.stop.isCompleted && key != _graphKey(root.id)) flight.stop.complete();
    }
    network.addListener(invalidate);
    flight.result = buildSeriesGraph(
      root: root,
      clock: _clock,
      cancelled: cancelled,
      merge: _mergeSearchItem,
      parse: _parseCandidate,
      date: (item) => item.seriesAirDate,
      adjacent: (id) async {
        final response = await _readJson(http.AbortableRequest(
          'GET', Uri.parse('$baseUrl/v0/subjects/$id/subjects'), abortTrigger: abort,
        )..followRedirects = false);
        return response.status == 200 && response.body is List ? response.body as List : null;
      },
      heat: () async {
        final name = root.nameCn.trim().isEmpty ? root.name.trim() : root.nameCn.trim();
        final page = await _fetchSubjectPage({
          'keyword': stripStreamSeasonBaseAlias(name) ?? name,
          'sort': 'heat',
          'filter': {'type': [2]},
        }, limit: 20, offset: 0, abortTrigger: abort, graphHeat: true);
        return page.isComplete ? page.items : null;
      },
    ).then((graph) async {
      await Future<void>.microtask(() {});
      if (cancelled()) return null;
      if (graph != null && graph.complete) {
        _graphs[key] = graph;
        if (_graphs.length > 64) _graphs.remove(_graphs.keys.first);
      }
      return graph;
    }).catchError((Object _) => null).whenComplete(() {
      network.removeListener(invalidate);
      if (identical(_seriesFlights[key], flight)) _seriesFlights.remove(key);
    });
    return flight.observe(abortTrigger);
  }

  Future<BangumiSubjectPage> _withSeasonLinks(BangumiSubjectPage page, Future<void>? abort) async {
    final first = page.items.where((item) => item.type == 2).firstOrNull;
    if (first == null || await _AbortWatcher(abort).settled()) return page;
    final stop = Completer<void>();
    final signal = Future.any<void>([stop.future, ?abort]);
    final timer = Timer(const Duration(milliseconds: 900), stop.complete);
    try {
      final request = http.AbortableRequest(
        'GET',
        Uri.parse('$baseUrl/v0/subjects/${first.id}/subjects'),
        abortTrigger: signal,
      )..followRedirects = false;
      final rows = await Future.any<Object?>([
        _readJson(request).then((r) => r.status == 200 ? r.body : null),
        signal.then((_) => null),
      ]);
      if (rows is! List) return page;
      final byId = <int, BangumiSubjectCandidate>{};
      for (final item in page.items) {
        byId[item.id] = _mergeSearchItem(item, byId[item.id]);
      }
      for (final row in rows.whereType<Map<Object?, Object?>>()) {
        if (row['type'] != 2 ||
            !const {
              '续集',
              '續集',
              '前传',
              '前傳',
              'prequel',
              'sequel',
            }.contains(row['relation']?.toString().trim().toLowerCase())) {
          continue;
        }
        final item = _parseCandidate(row);
        if (item == null || (item.name.trim().isEmpty && item.nameCn.isEmpty)) continue;
        byId[item.id] = _mergeSearchItem(byId[item.id] ?? item, item);
      }
      return BangumiSubjectPage(
        items: List.unmodifiable(byId.values),
        searchRowCount: page.items.length,
        total: page.total,
        offset: page.offset,
        limit: page.limit,
        status: page.status,
        issue: page.issue,
        httpStatus: page.httpStatus,
      );
    } catch (_) {
      return page;
    } finally {
      timer.cancel();
      if (!stop.isCompleted) stop.complete();
    }
  }

  /// On-demand current-season discovery (quarter derived from [now]/clock).
  Map<String, Object?> _seasonBody(DateTime date) {
    final startMonth = ((date.month - 1) ~/ 3) * 3 + 1;
    final start = DateTime.utc(date.year, startMonth, 1);
    final end = DateTime.utc(date.year, startMonth + 3, 1);
    return <String, Object?>{
      'keyword': '',
      'sort': 'heat',
      'filter': <String, Object?>{
        'type': <int>[2],
        'air_date': <String>['>=${_formatDate(start)}', '<${_formatDate(end)}'],
      },
    };
  }

  Future<BangumiSubjectPage> fetchCurrentSeason({
    int limit = 20,
    int offset = 0,
    DateTime? now,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    if (limit < 1 || limit > 100 || offset < 0) {
      return BangumiSubjectPage(
        items: const <BangumiSubjectCandidate>[],
        total: 0,
        offset: offset,
        limit: limit,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.invalidArgument,
      );
    }
    final page = await _fetchSubjectPage(
      _seasonBody(now ?? _clock()),
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
    if (page.status != BangumiFetchStatus.complete) {
      return page;
    }
    final clean = <BangumiSubjectCandidate>[];
    final coverlessUnknown = <BangumiSubjectCandidate>[];
    for (final item in page.items) {
      final hasCover = item.coverUrl != null && item.coverUrl!.trim().isNotEmpty;
      if (item.episodeCount == 0 && !hasCover) {
        continue;
      }
      if (!hasCover && (item.episodeCount ?? 0) <= 0) {
        coverlessUnknown.add(item);
      } else {
        clean.add(item);
      }
    }
    final ordered = <BangumiSubjectCandidate>[...clean, ...coverlessUnknown];
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(ordered),
      total: page.total,
      offset: page.offset,
      limit: page.limit,
      status: offset == 0 && ordered.isEmpty
          ? BangumiFetchStatus.failed
          : page.status,
      issue: offset == 0 && ordered.isEmpty
          ? BangumiFetchIssue.invalidPayload
          : page.issue,
      httpStatus: page.httpStatus,
    );
  }

  /// On-demand popular anime discovery.
  Future<BangumiSubjectPage> fetchPopular({
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    if (limit < 1 || limit > 100 || offset < 0) {
      return Future<BangumiSubjectPage>.value(BangumiSubjectPage(
        items: const <BangumiSubjectCandidate>[],
        total: 0,
        offset: offset,
        limit: limit,
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.invalidArgument,
      ));
    }
    return _fetchSubjectPage(
      <String, Object?>{
        'keyword': '',
        'sort': 'heat',
        'filter': <String, Object?>{'type': <int>[2]},
      },
      limit: limit,
      offset: offset,
      abortTrigger: abortTrigger,
    );
  }

  /// On-demand weekly calendar discovery.
  Future<BangumiCalendarResult> fetchCalendar({
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    BangumiCalendarResult failed(BangumiFetchIssue issue, {int? httpStatus}) =>
        BangumiCalendarResult(
          days: const <BangumiCalendarDay>[],
          status: BangumiFetchStatus.failed,
          issue: issue,
          httpStatus: httpStatus,
        );
    final watcher = _AbortWatcher(abortTrigger);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    final request = http.AbortableRequest(
      'GET',
      Uri.parse('$baseUrl/calendar'),
      abortTrigger: abortTrigger,
    );
    final response = await _readJson(request);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    if (response.status == 0) {
      return failed(
        response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
      );
    }
    if (response.status != 200) {
      return failed(BangumiFetchIssue.httpError, httpStatus: response.status);
    }
    final body = response.body;
    if (body is! List<Object?>) return failed(BangumiFetchIssue.invalidPayload);
    final days = <BangumiCalendarDay>[];
    for (final rawDay in body) {
      if (rawDay is! Map<Object?, Object?>) return failed(BangumiFetchIssue.invalidPayload);
      final weekday = rawDay['weekday'];
      final itemsRaw = rawDay['items'];
      if (weekday is! Map<Object?, Object?> || itemsRaw is! List<Object?>) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final weekdayId = weekday['id'];
      if (weekdayId is! int || weekdayId < 1 || weekdayId > 7) {
        return failed(BangumiFetchIssue.invalidPayload);
      }
      final items = <BangumiSubjectCandidate>[];
      for (final rawItem in itemsRaw) {
        final candidate = _parseCandidate(rawItem);
        if (candidate != null) items.add(candidate);
      }
      final cn = weekday['cn'];
      final en = weekday['en'];
      final ja = weekday['ja'];
      days.add(BangumiCalendarDay(
        weekdayId: weekdayId,
        weekdayCn: cn is String ? cn : '',
        weekdayEn: en is String ? en : '',
        weekdayJa: ja is String ? ja : '',
        items: List<BangumiSubjectCandidate>.unmodifiable(items),
      ));
    }
    if (!days.any((day) => day.items.isNotEmpty)) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    return BangumiCalendarResult(
      days: List<BangumiCalendarDay>.unmodifiable(days),
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }

  Future<BangumiSubjectPage> _fetchSubjectPage(
    Map<String, Object?> body, {
    bool graphHeat = false,
    required int limit,
    required int offset,
    Future<void>? abortTrigger,
  }) async {
    BangumiSubjectPage failed(BangumiFetchIssue issue, {int? httpStatus}) =>
        BangumiSubjectPage(
          items: const <BangumiSubjectCandidate>[],
          total: 0,
          offset: offset,
          limit: limit,
          status: BangumiFetchStatus.failed,
          issue: issue,
          httpStatus: httpStatus,
        );
    if (limit < 1 || limit > 100 || offset < 0) {
      return failed(BangumiFetchIssue.invalidArgument);
    }
    final watcher = _AbortWatcher(abortTrigger);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    final request = http.AbortableRequest(
      'POST',
      Uri.parse('$baseUrl/v0/search/subjects?limit=$limit&offset=$offset'),
      abortTrigger: abortTrigger,
    )
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode(<String, Object?>{'keyword': '', ...body});
    final response = await _readJson(request);
    if (await watcher.settled()) return failed(BangumiFetchIssue.cancelled);
    if (response.status == 0) {
      return failed(
        response.body is BangumiFetchIssue ? response.body as BangumiFetchIssue : BangumiFetchIssue.offline,
      );
    }
    if (response.status != 200) {
      return failed(BangumiFetchIssue.httpError, httpStatus: response.status);
    }
    final decoded = response.body;
    if (decoded is! Map<Object?, Object?>) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    final data = decoded['data'];
    final total = decoded['total'];
    if (data is! List<Object?> || total is! int || total < 0) {
      return failed(BangumiFetchIssue.invalidPayload);
    }
    final items = <BangumiSubjectCandidate>[];
    for (final raw in graphHeat ? data.take(20) : data) {
      if (graphHeat && (raw is! Map || raw['type'] != 2)) continue;
      final candidate = _parseCandidate(raw);
      if (candidate != null) items.add(candidate);
    }
    return BangumiSubjectPage(
      items: List<BangumiSubjectCandidate>.unmodifiable(items),
      searchRowCount: data.length,
      total: total,
      offset: offset,
      limit: limit,
      status: BangumiFetchStatus.complete,
      issue: null,
    );
  }

  BangumiEpisodeEntry? _parseEpisodeEntry(Object? raw, int order) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = raw['id'];
    final type = raw['type'];
    final sort = raw['sort'];
    final name = raw['name'];
    final nameCnRaw = raw['name_cn'];
    if (id is! int || id <= 0) return null;
    if (type is! int || type < 0) return null;
    if (sort is! num || !sort.isFinite || sort < 0) return null;
    if (name is! String) return null;
    if (nameCnRaw != null && nameCnRaw is! String) return null;
    final nameCn = nameCnRaw is String ? nameCnRaw : '';
    return BangumiEpisodeEntry(
      externalId: id,
      airDate: _stillDate(raw['airdate']),
      type: type,
      rawSort: sort,
      displayNumber: BangumiEpisodeEntry.formatDisplayNumber(type, sort),
      order: order,
      title: nameCn.isNotEmpty ? nameCn : name,
    );
  }

  static String _formatDate(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  // Share the production budget between search, subject and episode requests.
  static var _budget = _BangumiBudget();
  static int _budgetRevision = -1;
  static String? _lastRequest;
  static DateTime? _searchUnavailableUntil;
  static bool get searchUnavailable =>
      _budgetRevision == VelaNetworkSettingsStore.instance.bangumiScopeRevision &&
      (_searchUnavailableUntil?.isAfter(DateTime.now()) ?? false);
  static String get requestDiagnostics => _lastRequest ?? 'idle';
  final _testBudget = _BangumiBudget(spacing: Duration.zero);

  Future<({int status, Map<Object?, Object?>? body})> _readResponse(
    http.BaseRequest request,
  ) async {
    ({int status, Object? body}) raw;
    try {
      raw = await _readJson(request, rethrowTransportErrors: true);
    } on http.RequestAbortedException {
      return (status: 0, body: null);
    } on SocketException {
      raw = await _retryJsonAfterProxyRefresh(request);
    } on http.ClientException {
      raw = await _retryJsonAfterProxyRefresh(request);
    }
    final body = raw.body;
    return (
      status: raw.status,
      body: body is Map<Object?, Object?> ? body : null,
    );
  }

  Future<({int status, Object? body})> _retryJsonAfterProxyRefresh(
    http.BaseRequest request,
  ) async {
    final provider = _proxyProvider;
    if (!_ownsClient || provider == null || !provider.usesProxy) {
      return (status: 0, body: null);
    }
    await provider.refresh();
    final retry = _cloneRequest(request);
    if (retry == null) return (status: 0, body: null);
    return _readJson(retry);
  }

  Future<({int status, Object? body})> _readJson(
    http.BaseRequest request, {
    bool rethrowTransportErrors = false,
    bool catalog = false,
    bool mirror = false,
    void Function()? onSend,
  }) async {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) await network.ensureLoaded();
    if (network.corrupt) return (status: 0, body: BangumiFetchIssue.configuration);
    final revision = network.bangumiScopeRevision;
    if (_budgetRevision != revision) {
      _budgetRevision = revision;
      _budget = _BangumiBudget();
      _searchUnavailableUntil = null;
    }
    final budget = _ownsClient ? _budget : _testBudget;
    final abort = request is http.AbortableRequest ? request.abortTrigger : null;
    if (!await budget.enter(abort)) {
      return (status: budget.throttled ? 429 : 0, body: null);
    }
    try {
      ({int status, Object? body}) result;
      try {
        if (revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision || !allowsUri(request.url)) {
          return (status: 0, body: null);
        }
        if (catalog) {
          final pageAbort = Completer<void>();
          void cancel() {
            if (!pageAbort.isCompleted) pageAbort.complete();
          }

          abort?.then((_) => cancel());
          final page = http.AbortableRequest('GET', request.url, abortTrigger: pageAbort.future);
          try {
            result = await Future.any([
              if (mirror)
                _sendWithFallback(page, budget, pageAbort.future, mirrorOnly: true)
              else
                _send(page, budget, onSend: onSend),
              if (abort != null) abort.then((_) => (status: 0, body: null)),
            ]);
          } finally {
            cancel();
          }
        } else {
          result = await _sendWithFallback(request, budget, abort);
        }
      } on SocketException {
        if (rethrowTransportErrors) rethrow;
        result = (status: 0, body: null);
      } on http.ClientException {
        if (rethrowTransportErrors) rethrow;
        result = (status: 0, body: null);
      }
      if (revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision ||
          (catalog && await _AbortWatcher(abort).settled())) {
        return (status: 0, body: null);
      }
      if (_ownsClient) {
        final endpoint = request.method == 'POST' ? 'search' :
            request.url.path.endsWith('/episodes') ? 'episodes' : 'subject';
        final code = result.status == 0 ? 'transport-or-invalid' : 'http-${result.status}';
        _lastRequest = '$endpoint/$code';
        SessionEvents.network(switch (endpoint) {
          'search' => NetworkStage.search,
          'episodes' => NetworkStage.episodes,
          _ => NetworkStage.subject,
        }, result.status);
        if (endpoint == 'search') {
          // No alternate search on a genuine empty result, 4xx or throttle.
          _searchUnavailableUntil = result.status == 0 || result.status >= 500
              ? DateTime.now().add(const Duration(minutes: 2))
              : null;
        }
      }
      budget.observe(result.status);
      return result;
    } finally {
      budget.leave();
    }
  }

  Future<({int status, Object? body})> _sendWithFallback(
    http.BaseRequest request,
    _BangumiBudget budget,
    Future<void>? abort, {
    bool mirrorOnly = false,
  }) async {
    final backup = NetworkAccelerationPolicy(VelaNetworkSettingsStore.instance.value).backup;
    if (backup == null ||
        _explicitBaseUrl != null ||
        request.url.origin != VelaNetworkSettings.defaultBangumiBaseUrl) {
      if (mirrorOnly) return (status: 0, body: null);
      return _send(request, budget);
    }
    final watcher = _AbortWatcher(abort);
    ({int status, Object? body}) primary = (status: 0, body: null);
    if (!mirrorOnly) {
      try {
        primary = await _send(request, budget, reportTransport: true);
        if (primary.status < 500 || primary.status >= 600) return primary;
      } catch (error) {
        if (error is http.RequestAbortedException) return (status: 0, body: null);
        if (error is! TimeoutException && error is! IOException && error is! http.ClientException) {
          rethrow;
        }
        primary = (status: 0, body: error is TimeoutException ? BangumiFetchIssue.timeout : null);
      }
    }
    if (await watcher.settled()) return primary;
    final url = Uri.parse('$backup${request.url.path}'
        '${request.url.hasQuery ? '?${request.url.query}' : ''}');
    final retry = http.AbortableRequest(request.method, url, abortTrigger: abort)
      ..followRedirects = false;
    if (request is http.Request) {
      final type = request.headers['content-type'];
      if (type != null) retry.headers['Content-Type'] = type;
      retry.bodyBytes = request.bodyBytes;
    }
    final context = RequestContext(null);
    IOClient? pinned;
    try {
      if (_ownsClient) {
        // Pin the verified public address for direct TLS and proxy CONNECT.
        final hop = HttpHopClient(const StreamAddressPolicy.production(), null, null);
        final target = await hop.resolveHopTarget(url, context, repository: true)
            .timeout(timeout);
        if (target.pinned == null || await watcher.settled()) return primary;
        pinned = IOClient(hop.createHopClient(
          target: target,
          context: context,
          requestTimeout: timeout,
          autoUncompress: true,
        ));
      }
      final result = await _send(retry, budget, clientOverride: pinned);
      return mirrorOnly || result.status == 200 ? result : primary;
    } on TransportFailure {
      return primary;
    } on IOException {
      return primary;
    } on TimeoutException {
      return primary;
    } on http.ClientException {
      return primary;
    } finally {
      pinned?.close();
      context.abort();
    }
  }

  static http.BaseRequest? _cloneRequest(http.BaseRequest request) {
    if (request is http.AbortableRequest) {
      return http.AbortableRequest(
        request.method,
        request.url,
        abortTrigger: request.abortTrigger,
      )
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes
        ..followRedirects = request.followRedirects
        ..maxRedirects = request.maxRedirects
        ..persistentConnection = request.persistentConnection;
    }
    if (request is http.Request) {
      return http.Request(request.method, request.url)
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes
        ..followRedirects = request.followRedirects
        ..maxRedirects = request.maxRedirects
        ..persistentConnection = request.persistentConnection;
    }
    return null;
  }

  Future<({int status, Object? body})> _send(
    http.BaseRequest request, _BangumiBudget budget, {
    bool reportTransport = false,
    void Function()? onSend,
    http.Client? clientOverride,
  }) async {
    request.headers.addAll(const {
      'User-Agent': userAgent,
      'Accept': 'application/json',
    });
    try {
      final client = clientOverride ?? await _ensureClient();
      if (request is http.AbortableRequest && await _AbortWatcher(request.abortTrigger).settled()) {
        return (status: 0, body: null);
      }
      if (!allowsUri(request.url)) return (status: 0, body: null);
      request.followRedirects = false;
      onSend?.call();
      return await client
          .send(request)
          .then((response) async {
            if (response.statusCode != 200) {
              if (response.statusCode == 429) budget.throttle(response.headers['retry-after']);
              unawaited(response.stream.listen((_) {}).cancel());
              return (status: response.statusCode, body: null);
            }
            final bytes = await response.stream.toBytes();
            final decoded = jsonDecode(
              utf8.decode(bytes),
              reviver: officialDefault
                  ? null
                  : (key, value) {
                      if (key == 'images' && value is Map) {
                        value.removeWhere((_, url) {
                          final target = url is String ? Uri.tryParse(url) : null;
                          return target == null || !allowsUri(target);
                        });
                      }
                      return value;
                    },
            );
            return (status: 200, body: decoded);
          })
          .timeout(timeout);
    } on SocketException {
      rethrow;
    } on http.ClientException {
      rethrow;
    } on FormatException {
      if (request.url.host == 'graphql.anilist.co' ||
          request.url.host == 'api.ani.zip') {
        rethrow;
      }
      return (status: 200, body: null);
    } catch (error) {
      if (reportTransport && (error is TimeoutException || error is IOException)) rethrow;
      if (error is TimeoutException) return (status: 0, body: BangumiFetchIssue.timeout);
      return (status: 0, body: null);
    }
  }

  static BangumiSubjectCandidate? _parseCandidate(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    final id = raw['id'];
    final name = raw['name'];
    if (id is! int || id <= 0 || name is! String) return null;
    final nameCn = switch (raw['name_cn']) {
      final String value => value.trim(),
      _ => '',
    };
    final aliases = <String>{};
    void addAlias(Object? value) {
      if (value is! String) return;
      final alias = value.trim();
      if (alias.isEmpty) return;
      if (alias.contains('、') || alias.contains('；')) {
        for (final part in alias.split(RegExp(r'[、；]+'))) {
          final trimmedPart = part.trim();
          if (trimmedPart.isNotEmpty) aliases.add(trimmedPart);
        }
      } else {
        aliases.add(alias);
      }
    }

    final legacyAliases = raw['aliases'];
    if (legacyAliases is List<Object?>) {
      legacyAliases.forEach(addAlias);
    }
    final infobox = raw['infobox'];
    if (infobox is List<Object?>) {
      for (final field in infobox.whereType<Map<Object?, Object?>>()) {
        final key = field['key'];
        if (key is! String ||
            !const {'别名', '別名', '英文名', '中文名', '其他名称', '罗马字'}.contains(key.trim())) {
          continue;
        }
        final value = field['value'];
        if (value is List<Object?>) {
          for (final item in value) {
            addAlias(item is Map ? item['v'] : item);
          }
        } else {
          addAlias(value);
        }
      }
    }
    final images = raw['images'];
    String? coverUrl;
    if (images is Map<Object?, Object?>) {
      for (final size in const ['large', 'medium', 'common', 'grid']) {
        final image = images[size];
        coverUrl = MediaDisplayInfo.normalizeCoverUrl(bangumiCoverUrl(image));
        if (coverUrl != null) break;
      }
    }
    double? score;
    int? rank;
    final rating = raw['rating'];
    if (rating is Map<Object?, Object?>) {
      final rawScore = rating['score'];
      if (rawScore is num && rawScore.isFinite && rawScore > 0) {
        score = rawScore.toDouble();
      }
      final rawRank = rating['rank'];
      if (rawRank is int && rawRank > 0) {rank = rawRank;}
    }
    if (rank == null) {
      final topRank = raw['rank'];
      if (topRank is int && topRank > 0) rank = topRank;
    }
    final candidate = BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      episodeCount: raw['eps'] is int ? raw['eps'] as int : null,
      type: raw['type'] is int ? raw['type'] as int : 2,
      aliases: List<String>.unmodifiable(aliases),
      coverUrl: coverUrl,
      score: score,
      rank: rank,
    );
    final series = <String>{};
    for (final key in const ['tags', 'meta_tags', 'metaTags']) {
      final values = raw[key];
      if (values is! List) continue;
      for (final entry in values) {
        final value = entry is Map ? entry['name'] : entry;
        if (value is! String) continue;
        final tag = value.trim();
        if (tag.length > 2 && tag.endsWith('系列')) series.add(tag);
      }
    }
    final date = _stillDate(raw['date'] ?? raw['air_date']);
    return series.isEmpty && date == null ? candidate :
        _TaggedSubject(candidate, Set.unmodifiable(series), date);
  }

  static const _stillEvidenceVersion = 9;
  final BangumiDataFallbackClient? _fallback;
  final EpisodeStillCache? _stillDisk;
  final _episodeStillsCache = <int, ({StillMapping mapping, List<DateTime> rawDates})>{};
  final _stillGenerations = <int, int>{};

  void _rememberStill(int subjectId, StillMapping mapping, List<DateTime> rawDates) {
    _episodeStillsCache[subjectId] = (mapping: mapping, rawDates: rawDates);
    if (_episodeStillsCache.length > 256) {
      _episodeStillsCache.remove(_episodeStillsCache.keys.first);
    }
  }

  void clearEpisodeStillsCache(int subjectId) {
    _stillGenerations[subjectId] = (_stillGenerations[subjectId] ?? 0) + 1;
    _episodeStillsCache.remove(subjectId);
    _stillDisk?.clear(baseUrl, subjectId);
  }

  static DateTime? _stillDate(Object? value) {
    if (value is! String || value.length < 10) return null;
    final day = value.substring(0, 10);
    final parsed = DateTime.tryParse(day);
    return parsed != null && _formatDate(parsed) == day
        ? DateTime.utc(parsed.year, parsed.month, parsed.day)
        : null;
  }

  static const _aniListQuery = r'''
    query ($title: String) {
      Page(perPage: 10) {
        media(search: $title, type: ANIME) {
          id idMal seasonYear startDate { year month day } format episodes status synonyms
          title { native romaji english }
        }
      }
    }
  ''';

  static String _seasonTitle(String title) {
    final text = MediaTitleSanitizer.normalizeTitleSymbols(title)
        .replaceAll('Ⅱ', 'II').replaceAll('Ⅲ', 'III');
    final number = seriesSeason(text);
    if (number == null) return text;
    return text.replaceFirst(RegExp(
      r'(?:第\s*[一二三四五六七八九十0-9]+\s*[季期]|\b(?:s|season\s*)\d+|\b\d+(?:st|nd|rd|th)\s+season|[ .-](?:I{1,3}|IV|VI{0,3}|IX|X))$',
      caseSensitive: false,
    ), ' S$number');
  }

  static String _normalizeStillTitle(String raw) =>
      DanmakuTextConverter.convert(
        _seasonTitle(raw),
        DanmakuScriptMode.toSimplified,
      ).toLowerCase().replaceAll(
        RegExp(r'[\s\u3000\-_:：·・!！?？,，。.~～「」『』()（）\[\]]+'),
        '',
      );

  // Keep third-party POST failures out of the Bangumi search circuit breaker.
  final _stillBudget = _BangumiBudget(spacing: Duration.zero);

  Future<Object?> _stillJson(http.AbortableRequest request) async {
    if (!await _stillBudget.enter(request.abortTrigger)) return null;
    try {
      return (await _send(request, _stillBudget)).body;
    } on SocketException {
      return (await _retryJsonAfterProxyRefresh(request)).body;
    } on http.ClientException {
      return (await _retryJsonAfterProxyRefresh(request)).body;
    } finally {
      _stillBudget.leave();
    }
  }

  Future<({int id, int? count, bool finished})?> _resolveAniListId(
    String original,
    Set<String> candidates,
    Set<String> names,
    Set<String> primaryNames,
    int? targetSeason,
    DateTime? premiere,
    int? year,
    int? count,
    String? format,
    _AbortWatcher watcher,
    Future<void>? abortTrigger,
  ) async {
    final scores = <int, ({int score, int? count, bool finished})>{};
    var unavailable = false;
    final season = targetSeason ?? seriesSeason(candidates.first);
    for (final query in candidates.take(8)) {
      if (await watcher.settled()) return null;
      final request =
          http.AbortableRequest(
              'POST',
              Uri.https('graphql.anilist.co'),
              abortTrigger: abortTrigger,
            )
            ..headers['Content-Type'] = 'application/json; charset=utf-8'
            ..body = jsonEncode({
              'query': _aniListQuery,
              'variables': {'title': query},
            });
      Object? body;
      try {
        body = await _stillJson(request);
      } on FormatException {
        unavailable = true;
        continue;
      }
      if (body is Map && body['errors'] != null) {
        unavailable = true;
        continue;
      }
      if (body case {'data': {'Page': {'media': final List<Object?> media}}}) {
        var exactNative = false;
        final confident = <int>{};
        for (final item in media) {
          if (item is! Map || item['id'] is! int) continue;
          final id = item['id'] as int;
          final titles = item['title'];
          final aliases = item['synonyms'];
          final start = item['startDate'];
          final aired =
              item['seasonYear'] ?? (start is Map ? start['year'] : null);
          final type = item['format'];
          const separate = {'MOVIE', 'MUSIC'};
          if (id <= 0 ||
              (type != format &&
                  type != null &&
                  (separate.contains(type) || separate.contains(format)))) {
            continue;
          }
          final eps = item['episodes'] is int ? item['episodes'] as int : null;
          final finished = item['status'] == 'FINISHED';
          bool matches(Iterable<Object?> values) => values
              .whereType<String>()
              .map(_normalizeStillTitle)
              .any(names.contains);
          if (season != null && titles is Map) {
            final conflictingSeason = titles.values
                .whereType<String>()
                .map(seriesSeason)
                .whereType<int>()
                .any((other) => other != season);
            if (conflictingSeason) continue;
          }
          final primary = titles is Map && matches(titles.values);
          if (!primary && !(aliases is List && matches(aliases))) continue;
          final sameYear = year != null && aired == year;
          final sameCount = count != null && count > 0 && eps == count;
          var proximity = 0;
          if ((premiere, start) case (
            DateTime first,
            {'year': int y, 'month': int m, 'day': int d},
          )) {
            final gap = DateTime.utc(y, m, d).difference(first).inDays.abs();
            proximity = gap <= 1
                ? 3
                : gap <= 14
                ? 2
                : gap <= 45
                ? 1
                : -2;
          }
          if (year != null &&
              aired is int &&
              !sameYear &&
              ((year - aired).abs() > 1 || proximity <= 0 || !sameCount)) {
            continue;
          }
          if (count != null &&
              count > 0 &&
              eps != null &&
              (count - eps).abs() > 1 &&
              proximity <= 0) {
            continue;
          }
          if (!primary && !sameYear && !sameCount && proximity <= 0) continue;
          final score =
              (primary ? 6 : 4) +
              (sameYear ? 4 : 0) +
              (sameCount ? 3 : 0) +
              (format != null && type == format ? 1 : 0) +
              proximity;
          if (score >= 6) {
            scores[id] = (score: score, count: eps, finished: finished);
            if (query == original && titles is Map && titles['native'] == original) {
              exactNative = true;
            }
            const tv = {'TV', 'ONA', 'TV_SHORT'};
            final compatible = format == null || type == format ||
                (tv.contains(format) && tv.contains(type));
            if (primary && compatible && sameYear && score >= 13 &&
                (sameCount || proximity == 3) &&
                titles.values.whereType<String>().map(_normalizeStillTitle).any(primaryNames.contains) &&
                (season == null || titles.values.whereType<String>().map(seriesSeason).contains(season))) {
              confident.add(id);
            }
          }
        }
        final originalEarlyStop = exactNative && scores.length == 1;
        final highConfidenceEarlyStop = confident.any((id) => scores.entries.every((e) =>
            e.key == id || scores[id]!.score - e.value.score >= 2));
        if (originalEarlyStop || highConfidenceEarlyStop) break;
      } else {
        unavailable = true;
      }
    }
    if (scores.isEmpty) {
      if (unavailable) throw const FormatException('AniList unavailable');
      return null;
    }
    final best = scores.entries.reduce(
      (a, b) => a.value.score > b.value.score ? a : b,
    );
    if (scores.entries.any(
      (e) => e.key != best.key && best.value.score - e.value.score < 2,
    )) {
      throw const FormatException('Ambiguous AniList identity');
    }
    return (
      id: best.key,
      count: best.value.count,
      finished: best.value.finished,
    );
  }

  // Re-project cached rows on every catalogue change. A date can move a
  // picture across numbers only when it identifies both episodes uniquely.
  static Map<int, String> _alignStills(
    Map<int, EpisodeStillRow> rows,
    Map<int, DateTime?> dates,
    int? finishedCount, {
    required List<DateTime> rawDates,
    required bool continuous,
    required bool sameSeason,
    required int? expected,
    required int? targetSeason,
  }) {
    final absolute = dates is EpisodeStillTargets ? dates.absolute : const <int, int>{};
    // Numbering evidence belongs to the raw directory, including missing
    // images. Establish the barrier before projecting usable pictures.
    int? divergence;
    for (final n in {...dates.keys, ...absolute.keys}) {
      final row = rows[n];
      if (row != null && ((row.absoluteEpisodeNumber != null && absolute[n] != null &&
              row.absoluteEpisodeNumber != absolute[n]) ||
          (row.episodeNumber != null && row.episodeNumber != n))) {
        if (divergence == null || n < divergence) divergence = n;
      }
    }
    rows = Map.of(rows)..removeWhere((_, row) => row.url.isEmpty);
    int? previous;
    for (final key in rows.keys.toList()..sort()) {
      final number = rows[key]!.absoluteEpisodeNumber;
      if (number == null) continue;
      if (previous != null && number <= previous) return const {};
      previous = number;
    }
    bool absoluteAgrees(int key, int n) {
      final number = rows[key]!.absoluteEpisodeNumber;
      return number == null || absolute[n] == null || absolute[n] == number;
    }
    // Recompute coverage for each projection, including old cached snapshots.
    // Raw API keys can include trailers or placeholders for another season.
    bool inRange(int n) => finishedCount == null || (dates.length == finishedCount
        ? dates.containsKey(n) : n > 0 && n <= finishedCount);
    bool compatible(int key, int n) {
      final row = rows[key]!;
      return absoluteAgrees(key, n) && (targetSeason == null || row.seasonNumber == null ||
          row.seasonNumber == targetSeason) &&
          (row.episodeNumber == null || row.episodeNumber == n);
    }
    final localRows = <int>{
      for (final entry in rows.entries)
        if (inRange(entry.key) && compatible(entry.key, entry.key) &&
            (entry.value.absoluteEpisodeNumber == null ||
                entry.value.absoluteEpisodeNumber == (absolute[entry.key] ?? entry.key)))
          entry.key,
    };
    final short = finishedCount != null && localRows.length < finishedCount;
    if (dates.isEmpty) {
      if (short) return const {};
      return Map.unmodifiable({for (final n in localRows) if (compatible(n, n)) n: rows[n]!.url});
    }
    final result = <int, String>{};
    final used = <int>{};
    int day(DateTime d) =>
        DateTime.utc(d.year, d.month, d.day).millisecondsSinceEpoch ~/
        Duration.millisecondsPerDay;
    // Zero marks a non-unique bucket, including bulk releases.
    Map<int, int> index(Map<int, DateTime?> input) {
      final buckets = <int, int>{};
      input.forEach((n, date) {
        if (date != null) {
          buckets.update(day(date), (_) => 0, ifAbsent: () => n);
        }
      });
      return buckets;
    }

    int? unique(Map<int, int> buckets, int center) {
      int? hit;
      for (var d = center - 1; d <= center + 1; d++) {
        final n = buckets[d];
        if (n == null) continue;
        if (n <= 0 || hit != null) return null;
        hit = n;
      }
      return hit;
    }

    // A single raw row starts without an eligible image (-1). Only a
    // retained row can supply its key. Repeated dates stay ambiguous (0).
    final source = <int, int>{};
    for (final date in rawDates) {
      source.update(day(date), (_) => 0, ifAbsent: () => -1);
    }
    rows.forEach((n, row) {
      final date = row.date;
      if (date != null && source[day(date)] == -1) source[day(date)] = n;
    });
    final target = index(dates);
    // Learn stable web/TV offsets from corresponding episode numbers.
    final votes = <int, int>{};
    var paired = 0;
    for (final entry in dates.entries) {
      final direct = rows[entry.key]?.date;
      if (direct == null || entry.value == null) continue;
      paired++;
      final delta = day(direct) - day(entry.value!);
      if (delta.abs() <= 14) votes[delta] = (votes[delta] ?? 0) + 1;
    }
    final shift =
        votes.entries
            .where(
              (e) =>
                  e.value >= 3 &&
                  e.value * 5 >= paired * 4 &&
                  rows.length == dates.length &&
                  paired == dates.length,
            )
            .firstOrNull
            ?.key ??
        0;
    for (final n in dates.keys) {
      final date = dates[n];
      if (date == null) continue;
      final center = day(date) + shift;
      final direct = rows[n]?.date;
      final key = unique(source, center);
      if (key != null && rows.containsKey(key) && compatible(key, n) && unique(target, day(rows[key]!.date!) - shift) == n) {
        used.add(key);
        result[n] = rows[key]!.url;
      }
      if ((result.containsKey(n) && key != n) ||
          (direct != null && (day(direct) - center).abs() > 14)) {
        if (divergence == null || n < divergence) divergence = n;
      }
    }
    // Apply at most one translation to complete, independently anchored runs.
    if (continuous && shift == 0 && rows.length >= 2 && rows.length == expected &&
        dates.length == rows.length && dates.keys.every((n) => n > 0)) {
      final a = rows.keys.toList()..sort();
      final b = dates.keys.toList()..sort();
      final delta = b.first - a.first;
      if (delta != 0 && a.last - a.first == a.length - 1 &&
          b.last - b.first == b.length - 1) {
        var anchors = 0;
        // Both structured sequences must advance by one with the API keys.
        // For a cumulative target, the source may carry local episode numbers.
        final offsets = <int>{};
        final absoluteOffsets = <int>{};
        for (final key in a) {
          final row = rows[key]!;
          if (row.episodeNumber case final number?) offsets.add(number - key);
          if (row.absoluteEpisodeNumber case final number?) absoluteOffsets.add(number - key);
        }
        var conflict = a.any((key) => !absoluteAgrees(key, key + delta)) ||
            offsets.length > 1 || absoluteOffsets.length > 1 ||
            (offsets.isNotEmpty && offsets.single != delta &&
                !(a.first == 1 && offsets.single == 0)) ||
            a.any((key) => targetSeason != null && rows[key]!.seasonNumber != null &&
                rows[key]!.seasonNumber != targetSeason);
        for (final n in b) {
          final targetDate = dates[n];
          if (targetDate == null) continue;
          final center = day(targetDate);
          final key = unique(source, center);
          if (key != null && rows.containsKey(key) && unique(target, day(rows[key]!.date!)) == n) {
            if (key + delta != n) conflict = true;
            anchors++;
          }
          final mapped = rows[n - delta]?.date;
          if (mapped != null && (day(mapped) - center).abs() > 14) conflict = true;
        }
        final structured = sameSeason && (a.first == 1 || b.first == 1);
        if (!conflict && (structured || anchors >= 2)) {
          return Map.unmodifiable({for (final n in b) n: rows[n - delta]!.url});
        }
      }
    }
    // A finished shorter sequence may omit an inserted episode anywhere.
    // Without a date anchor, the numeric suffix cannot identify that cut.
    if (short) {
      // An isolated foreign row inside an otherwise numbered season is
      // a hole, not a renumbered short run. Keep only its proven prefix.
      if (localRows.contains(finishedCount)) {
        for (var n = 1; n <= finishedCount; n++) {
          if (!localRows.contains(n) || rows[n]!.episodeNumber != n ||
              !compatible(n, n) || (divergence != null && n >= divergence)) {
            break;
          }
          if (!used.contains(n)) result.putIfAbsent(n, () => rows[n]!.url);
        }
      }
      return Map.unmodifiable(result);
    }
    for (final n in dates.keys) {
      final row = rows[n];
      if (row == null || !compatible(n, n) || used.contains(n) || result.containsKey(n)) continue;
      if (divergence != null && n >= divergence &&
          !(absolute[n] != null && row.absoluteEpisodeNumber == absolute[n])) {
        continue;
      }
      result[n] = row.url;
    }
    return Map.unmodifiable(result);
  }

  Future<Map<int, String>> fetchEpisodeStills(
    int subjectId, {
    String? name,
    String? nameCn,
    List<String> aliases = const [],
    int? year,
    int? episodeCount,
    String? format,
    Map<int, DateTime?> airDates = const {},
    bool catalogComplete = false,
    int? seasonNumber,
    Future<void>? abortTrigger,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    if (!officialDefault || subjectId <= 0) return const {};
    final watcher = _AbortWatcher(abortTrigger);
    final base = baseUrl;
    final revision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    final generation = _stillGenerations[subjectId];
    final official = _malIds[(base, subjectId)];
    bool valid() => !watcher._cancelled && generation == _stillGenerations[subjectId] &&
        revision == VelaNetworkSettingsStore.instance.bangumiScopeRevision && baseUrl == base &&
        _malIds[(base, subjectId)] == official;
    if (await watcher.settled()) return const {};
    final offline = official == null
        ? await _fallback?.offlineExternalIds(subjectId)
        : null;
    if (!valid()) return const {};
    final malId = official ?? offline?.malId;
    final aniDbId = malId == null ? offline?.aniDbId : null;
    final seasons = {
      ?seasonNumber,
      ?seriesSeason(name ?? ''),
      ?seriesSeason(nameCn ?? ''),
    };
    final targetSeason = seasons.singleOrNull;
    if (seasons.length > 1 || (targetSeason ?? 1) <= 0) return const {};
    final direct = malId != null || aniDbId != null;
    final evidence = jsonEncode([
      _stillEvidenceVersion, base, subjectId,
      official, offline?.malId, offline?.aniDbId,
      // Direct IDs identify raw rows. Only AniList needs projection evidence.
      if (!direct) ...[
      seasonNumber,
      name,
      nameCn,
      aliases,
      year,
      episodeCount,
      format,
      airDates[1]?.toIso8601String(),
      ],
    ]);
    Map<int, String> project(StillMapping mapping, List<DateTime> rawDates) {
      final snapshot = mapping.snapshot;
      // Direct identifiers bypass AniList. The current target, not the
      // parameters of the first cache fill, decides whether gaps are safe.
      final finished = catalogComplete
          ? episodeCount ?? airDates.length
          : snapshot.finishedCount == airDates.length ? snapshot.finishedCount : null;
      return _alignStills(
        snapshot.rows, airDates, finished,
        rawDates: rawDates,
        continuous: catalogComplete && mapping.continuous &&
            seasons.length <= 1 && (targetSeason ?? 1) > 0 &&
            (targetSeason == null || mapping.season == null || targetSeason == mapping.season),
        targetSeason: targetSeason,
        sameSeason: targetSeason != null && targetSeason == mapping.season,
        expected: episodeCount ?? snapshot.finishedCount ?? airDates.length,
      );
    }
    final cached = _episodeStillsCache[subjectId];
    if (cached != null && cached.mapping.snapshot.evidence == evidence &&
        _clock().isBefore(cached.mapping.snapshot.expires)) {
      return project(cached.mapping, cached.rawDates);
    }
    final disk = await _stillDisk?.read(base, subjectId, evidence, _clock());
    if (!valid()) return const {};
    if (disk != null) {
      final rawDates = disk.snapshot.rows.values.map((row) => row.date).nonNulls.toList();
      _rememberStill(subjectId, disk, rawDates);
      return project(disk, rawDates);
    }
    final original = name?.trim() ?? '';
    final clean = original
        .replaceAll(RegExp(r'[～〜~：:―—]|\s[-－]\s'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final candidates = {
      original,
      clean,
      nameCn?.trim() ?? '',
      ...aliases.map((a) => a.trim()),
    }..remove('');
    if (candidates.isEmpty && !direct) return const {};
    try {
      final match = direct ? null : await _resolveAniListId(
        original,
        candidates,
        candidates.map(_normalizeStillTitle).toSet()
          ..remove(''),
        {original, clean, nameCn?.trim() ?? ''}.map(_normalizeStillTitle).toSet()..remove(''),
        targetSeason,
        airDates[1],
        year,
        episodeCount,
        format,
        watcher,
        abortTrigger,
      );
      if (await watcher.settled() || !valid()) return const {};
      final rows = <int, EpisodeStillRow>{};
      final rawDates = <DateTime>[];
      var allRowsRetained = true;
      var lastNumber = 0;
      var continuous = true;
      final sourceSeasons = <int?>{};
      final episodeNumbers = <int>{};
      final absoluteNumbers = <int>{};
      bool validNumber(Object? raw, Set<int> seen) {
        if (raw == null) return true;
        final value = int.tryParse('$raw');
        return value != null && value > 0 && '$value' == '$raw' && seen.add(value);
      }
      if (direct || match != null) {
        final body = await _stillJson(
          http.AbortableRequest(
            'GET',
            Uri.https('api.ani.zip', '/mappings', {
              if (malId != null) 'mal_id': '$malId'
              else if (aniDbId != null) 'anidb_id': '$aniDbId'
              else 'anilist_id': match!.id.toString(),
            }),
            abortTrigger: abortTrigger,
          ),
        );
        if (await watcher.settled() || body is! Map || body['episodes'] is! Map) {
          return const {};
        }
        final mappings = body['mappings'];
        if (mappings != null && mappings is! Map) return const {};
        bool agrees(String field, int? expected, {bool required = false}) {
          if (expected == null) return true;
          final actual = mappings is Map ? mappings[field] : null;
          return actual == null ? !required : '$actual' == '$expected';
        }
        if (!agrees('mal_id', malId, required: official == null) ||
            !agrees('anidb_id', offline?.aniDbId, required: aniDbId != null) ||
            !agrees('anilist_id', match?.id)) { return const {}; }
        // Count every raw date before discarding malformed numbers or missing
        // images. Even a row that cannot supply a still can disprove uniqueness.
        final episodes = body['episodes'] as Map;
        for (final entry in episodes.entries) {
          final key = entry.key;
          final value = entry.value;
          if (value is! Map) continue;
          final date = _stillDate(value['airDate'] ?? value['airdate']);
          if (date != null) rawDates.add(date);
          if (key is! String || !RegExp(r'^[1-9]\d*$').hasMatch(key)) continue;
          final number = int.tryParse(key);
          final rawSeason = value['seasonNumber'];
          final season = int.tryParse('$rawSeason');
          if (number == null || (rawSeason != null &&
              (season == null || season <= 0 || '$season' != '$rawSeason'))) {
            continue;
          }
          if (!validNumber(value['episodeNumber'], episodeNumbers) ||
              !validNumber(value['absoluteEpisodeNumber'], absoluteNumbers)) {
            continuous = false;
            continue;
          }
          sourceSeasons.add(season);
          if (number > lastNumber) lastNumber = number;
          final image = value['image'];
          if (image is! String || !EpisodeStillCache.validUrl(image.trim())) {
            continuous = false;
            rows[number] = (
              url: '', date: date, seasonNumber: season,
              episodeNumber: int.tryParse('${value['episodeNumber']}'),
              absoluteEpisodeNumber: int.tryParse('${value['absoluteEpisodeNumber']}'),
            );
            continue;
          }
          final uri = Uri.parse(image.trim());
          final rawPath = image.trim().split(RegExp(r'[?#]')).first;
          final safe = rawPath.endsWith(uri.path) &&
              !RegExp(r'/(?:[.]|%2e){1,2}/', caseSensitive: false).hasMatch(rawPath);
          rows[number] = (
            url: safe ? StreamCoverCache.normalizeEpisodeStillUri(uri).toString() : image.trim(),
            date: date,
            seasonNumber: season,
            episodeNumber: int.tryParse('${value['episodeNumber']}'),
            absoluteEpisodeNumber: int.tryParse('${value['absoluteEpisodeNumber']}'),
          );
        }
        allRowsRetained = rows.length == episodes.length;
        continuous = continuous && sourceSeasons.length == 1 && allRowsRetained;
        if (rows.isEmpty && episodes.isNotEmpty) return const {};
      }
      if (!valid()) return const {};
      final expected = episodeCount ?? match?.count;
      final finishedCount = match?.finished == true ? expected : null;
      final complete =
          match?.finished == true &&
          expected != null &&
          expected > 0 &&
          (match?.count == null || match?.count == expected) &&
          continuous && rows.length == expected &&
          rows.keys.every((n) => n <= expected);
      final ttl = rows.isEmpty
          ? const Duration(minutes: 15)
          : complete
          ? const Duration(days: 7)
          : const Duration(hours: 1);
      final StillMapping mapping = (
        snapshot: (
          evidence: evidence,
          expires: _clock().add(ttl),
          rows: Map<int, EpisodeStillRow>.unmodifiable(rows),
          finishedCount: finishedCount,
          lastNumber: lastNumber,
        ),
        continuous: continuous,
        season: sourceSeasons.singleOrNull,
      );
      _rememberStill(subjectId, mapping, rawDates);
      // Disk rows require a valid URL. Never persist a lossy projection
      // which would drop a conflict when this subject is opened again.
      if (allRowsRetained && rows.values.every((row) => row.url.isNotEmpty)) {
        await _stillDisk?.write(base, subjectId, mapping,
            () => valid() && identical(_episodeStillsCache[subjectId]?.mapping, mapping));
      }
      return valid() ? project(mapping, rawDates) : const {};
    } catch (_) {
      return const {};
    }
  }

  final _episodeCancels = <void Function()>{};

  /// Releases the client owned by this adapter (no-op for injected clients).
  void close() {
    for (final cancel in _episodeCancels) {
      cancel();
    }
    for (final flight in _seriesFlights.values) {
      if (!flight.stop.isCompleted) flight.stop.complete();
    }
    _proxyProvider?.close();
    if (_ownsClient) _client?.close();
  }
}

final class _BangumiBudget {
  _BangumiBudget({this.spacing = const Duration(milliseconds: 420)});
  final Duration spacing;
  Future<void> _turn = Future.value();
  DateTime _next = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _blocked = DateTime.fromMillisecondsSinceEpoch(0);
  int _active = 0;
  int _failures = 0;
  Completer<void>? _available;

  Future<bool> enter(Future<void>? abort) {
    final ready = Completer<bool>();
    var cancelled = false;
    abort?.then((_) => cancelled = true);
    _turn = _turn.then((_) async {
      while (!cancelled && _active >= (_failures >= 2 ? 1 : 2)) {
        await Future.any([(_available ??= Completer<void>()).future, ?abort]);
      }
      final delay = _next.difference(DateTime.now());
      if (!cancelled && delay > Duration.zero) {
        await Future.any([Future<void>.delayed(delay), ?abort]);
      }
      if (cancelled || DateTime.now().isBefore(_blocked)) {
        ready.complete(false);
        return;
      }
      _active++;
      _next = DateTime.now().add(spacing * (1 << _failures));
      ready.complete(true);
    });
    return ready.future;
  }

  bool get throttled => DateTime.now().isBefore(_blocked);

  void throttle(String? value) {
    final now = DateTime.now();
    final seconds = int.tryParse(value ?? '');
    var until = now.add(Duration(seconds: seconds ?? 5));
    if (value != null && seconds == null) {
      try { until = HttpDate.parse(value); } catch (_) {}
    }
    if (until.isAfter(_blocked)) _blocked = until;
  }

  void observe(int status) {
    if (status == 429 || status == 0 || status >= 500) {
      _failures = (_failures + 1).clamp(0, 3);
    } else if (status == 200 && _failures > 0) {
      _failures--;
    }
  }

  void leave() {
    _active--;
    _available?.complete();
    _available = null;
  }
}

final class _AbortWatcher {
  _AbortWatcher(Future<void>? trigger) : _trigger = trigger {
    trigger?.then((_) => _cancelled = true);
  }

  final Future<void>? _trigger;
  bool _cancelled = false;

  Future<bool> settled() async {
    if (_trigger == null) return false;
    if (_cancelled) return true;
    await Future<void>.microtask(() {});
    return _cancelled;
  }
}

class BangumiDiscoverySnapshot<T> {
  const BangumiDiscoverySnapshot({
    required this.value,
    required this.fetchedAt,
    required this.expiresAt,
  });

  final T value;
  final DateTime fetchedAt;
  final DateTime expiresAt;

  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);
}

class BangumiDiscoveryRefresh<T> {
  const BangumiDiscoveryRefresh({
    required this.status,
    required this.issue,
    required this.httpStatus,
    required this.snapshot,
    required this.attemptedValue,
    required this.preservedPrevious,
    required this.stale,
  });

  final BangumiFetchStatus status;
  final BangumiFetchIssue? issue;
  final int? httpStatus;
  final BangumiDiscoverySnapshot<T>? snapshot;
  final T? attemptedValue;
  final bool preservedPrevious;
  final bool stale;

  bool get isComplete => status == BangumiFetchStatus.complete;
  T? get value => snapshot?.value;
}

typedef BangumiDiscoveryScope = (int, int, String, int, int);

/// On-demand TTL cache for discovery reads. Nothing is fetched at startup;
/// expired snapshots stay readable, and partial/failed refreshes never
/// overwrite a previously stored complete value.
class BangumiDiscoveryStore {
  BangumiDiscoveryStore({
    required this.client,
    DateTime Function()? clock,
    this.ttl = const Duration(minutes: 30),
    this.diskCache,
  }) : _clock = clock ?? DateTime.now;

  final HttpBangumiSearchClient client;
  final DateTime Function() _clock;
  final Duration ttl;
  final BangumiDiscoveryCache? diskCache;
  final _memory = <String, Object>{};
  Object? _memoryScope;
  Map<String, Object> get _cache {
    final current = scope;
    if (_memoryScope != current) {
      _memory.clear();
      _memoryScope = current;
    }
    return _memory;
  }

  int _epoch = 0;
  int _nextRefresh = 0;
  final _commits = <String, int>{};
  BangumiDiscoveryScope get scope => (
    _epoch, VelaNetworkSettingsStore.instance.bangumiScopeRevision, _policy,
    diskCache?.generation ?? 0, BangumiDiscoveryCache.instance.generation,
  );

  String get _feedPolicy => BangumiDiscoveryCache.sourcePolicyHash(
    baseUrl: client.baseUrl,
    official: client.officialDefault,
  );

  String get _policy =>
      deriveThumbnailCacheKey('episode-catalog-v1:all:${client.officialDefault}:${client.baseUrl}');
  String _episodeKey(int id) =>
      'episodes:${diskCache?.directory.absolute.path}:$_policy:${diskCache?.generation}:$id';
  final _pending =
      <
        String,
        ({
          Completer<void> stop,
          Set<Object> readers,
          Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> result,
        })
      >{};

  Future<BangumiDiscoverySnapshot<BangumiEpisodeCatalog>?> readCachedEpisodeCatalog(int subjectId) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final key = _episodeKey(subjectId);
    final initial = scope;
    final memory = readEpisodeCatalog(subjectId);
    if (memory != null && !memory.isExpiredAt(_clock()) && _clock().difference(memory.fetchedAt) < ttl) {
      return memory;
    }
    final epoch = _epoch;
    final revision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    final disk = await diskCache?.readEpisodes(subjectId, _policy);
    if (epoch != _epoch || initial != scope ||
        key != _episodeKey(subjectId) ||
        revision != VelaNetworkSettingsStore.instance.bangumiScopeRevision) {
      return null;
    }
    final latest = readEpisodeCatalog(subjectId);
    if (disk == null || (latest != null && !latest.fetchedAt.isBefore(disk.cachedAt))) return latest;
    final value = BangumiDiscoverySnapshot(
      value: disk.value,
      fetchedAt: disk.cachedAt,
      expiresAt: disk.expiresAt,
    );
    _rememberEpisodes(key, value);
    return value;
  }

  void _rememberEpisodes(String key, BangumiDiscoverySnapshot<BangumiEpisodeCatalog> value) {
    _cache.remove(key);
    _cache[key] = value;
    final keys = _cache.keys.where((k) => k.startsWith('episodes:')).toList();
    if (keys.length > 256) _cache.remove(keys.first);
  }

  final _memoryChanges = ValueNotifier<int>(0);
  Listenable get memoryChanges => _memoryChanges;

  void clearMemoryCache() {
    _epoch++;
    for (final task in _pending.values) {
      if (!task.stop.isCompleted) task.stop.complete();
    }
    _pending.clear();
    _commits.clear();
    _cache.clear();
    client._episodeStillsCache.clear();
    _memoryChanges.value++;
  }

  BangumiDiscoverySnapshot<BangumiEpisodeCatalog>? readEpisodeCatalog(int subjectId) {
    final key = _episodeKey(subjectId);
    final value = _cache[key] as BangumiDiscoverySnapshot<BangumiEpisodeCatalog>?;
    if (value != null && _clock().difference(value.fetchedAt) >= const Duration(days: 30)) {
      _cache.remove(key);
      return null;
    }
    return value;
  }

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readCurrentSeason({
    int limit = 20,
    int offset = 0,
  }) =>
      _cache[_seasonKey(_clock(), limit, offset)]
          as BangumiDiscoverySnapshot<BangumiSubjectPage>?;

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readPopular({
    int limit = 20,
    int offset = 0,
  }) =>
      _cache['popular:$limit:$offset'] as BangumiDiscoverySnapshot<BangumiSubjectPage>?;

  BangumiDiscoverySnapshot<BangumiCalendarResult>? readCalendar() =>
      _cache['calendar'] as BangumiDiscoverySnapshot<BangumiCalendarResult>?;

  BangumiDiscoverySnapshot<BangumiSubjectPage>? readSearchPage(
    String keyword, {
    int limit = 20,
    int offset = 0,
  }) =>
      _cache[_searchKey(keyword, limit, offset)]
          as BangumiDiscoverySnapshot<BangumiSubjectPage>?;

  Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> refreshEpisodeCatalog(
    int subjectId, {
    int pageSize = 100,
    int maxPages = 20,
    int? knownCount,
    Future<void>? abortTrigger,
  }) {
    final network = VelaNetworkSettingsStore.instance;
    if (network.loading) {
      return network.ensureLoaded().then((_) => refreshEpisodeCatalog(subjectId,
        pageSize: pageSize, maxPages: maxPages, knownCount: knownCount, abortTrigger: abortTrigger));
    }
    final key = _episodeKey(subjectId);
    final epoch = _epoch;
    final revision = VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    final sequence = ++_nextRefresh;
    final initial = scope;
    final flight = '$key:$revision:$pageSize:$maxPages:$knownCount';
    final stop = Completer<void>();
    bool current() =>
        !stop.isCompleted &&
        sequence >= (_commits[key] ?? 0) &&
        epoch == _epoch && initial == scope &&
        key == _episodeKey(subjectId) &&
        revision == VelaNetworkSettingsStore.instance.bangumiScopeRevision;
    Future<BangumiDiscoveryRefresh<BangumiEpisodeCatalog>> run() async {
      final previous = readEpisodeCatalog(subjectId) ?? await readCachedEpisodeCatalog(subjectId);
      final prior = previous?.value.episodes ?? const <BangumiEpisodeEntry>[];
      final mains = prior.where((e) => e.type == 0).length;
      var result = current()
          ? await client.fetchEpisodeCatalog(
              subjectId,
              pageSize: pageSize,
              maxPages: maxPages,
              knownCount: mains > (knownCount ?? 0) ? mains : knownCount,
              trustedTotal: prior.length,
              abortTrigger: stop.future,
            )
          : null;
      const cancelled = BangumiDiscoveryRefresh<BangumiEpisodeCatalog>(
        status: BangumiFetchStatus.failed,
        issue: BangumiFetchIssue.cancelled,
        httpStatus: null,
        snapshot: null,
        attemptedValue: null,
        preservedPrevious: false,
        stale: false,
      );
      if (!current() || result == null) return cancelled;
      final now = _clock();
      // Another flight may have committed while Legacy was in progress.
      final latest = readEpisodeCatalog(subjectId) ?? previous;
      if (latest != null && result.weakerThan(latest.value)) {
        result = result.truncated(latest.value.episodes.length);
      }
      var snapshot = latest;
      var save = result.isComplete && result.episodes.isNotEmpty;
      if (save) {
        _commits[key] = sequence;
        snapshot = BangumiDiscoverySnapshot(value: result, fetchedAt: now, expiresAt: now.add(ttl));
        _rememberEpisodes(key, snapshot);
        final retained = await diskCache?.writeEpisodes(result, _policy, now, current);
        if (!current()) return cancelled;
        if (retained != null) {
          result = result.truncated(retained.value.episodes.length);
          snapshot = BangumiDiscoverySnapshot(
            value: retained.value, fetchedAt: retained.cachedAt, expiresAt: retained.expiresAt,
          );
          _rememberEpisodes(key, snapshot);
          save = false;
        }
      }
      return BangumiDiscoveryRefresh(
        status: result.status,
        issue: result.issue,
        httpStatus: result.httpStatus,
        snapshot: snapshot,
        attemptedValue: result.isFailed ? null : result,
        preservedPrevious: !save && snapshot != null,
        stale: !save && snapshot?.isExpiredAt(now) == true,
      );
    }

    final task = _pending.putIfAbsent(
      flight,
      () => (
        stop: stop,
        readers: <Object>{},
        result: run().whenComplete(() {
          if (identical(_pending[flight]?.stop, stop)) _pending.remove(flight);
          if (!_pending.keys.any((k) => k.startsWith('$key:'))) _commits.remove(key);
        }),
      ),
    );
    final reader = Object();
    task.readers.add(reader);
    if (abortTrigger == null) return task.result;
    return Future.any([
      task.result,
      abortTrigger.then((_) {
        task.readers.remove(reader);
        if (task.readers.isEmpty && identical(_pending[flight]?.stop, task.stop)) {
          _pending.remove(flight);
          if (!task.stop.isCompleted) task.stop.complete();
        }
        final prior = readEpisodeCatalog(subjectId);
        return BangumiDiscoveryRefresh<BangumiEpisodeCatalog>(
          status: BangumiFetchStatus.failed,
          issue: BangumiFetchIssue.cancelled,
          httpStatus: null,
          snapshot: prior,
          attemptedValue: null,
          preservedPrevious: prior != null,
          stale: prior?.isExpiredAt(_clock()) ?? false,
        );
      }),
    ]);
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshCurrentSeason({
    int limit = 20,
    int offset = 0,
    DateTime? now,
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final date = now ?? _clock();
    final cache = diskCache;
    final key = _seasonKey(date, limit, offset);
    return _refresh<BangumiSubjectPage>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : () => cache.readSubjectPage(key, policy: _feedPolicy),
      writeDisk: cache == null ? null : (value, stamp) =>
          cache.writeSubjectPage(key, value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () async {
        final result = await client.fetchCurrentSeason(
          limit: limit,
          offset: offset,
          now: date,
          abortTrigger: abortTrigger,
        );
        return (
          attemptedValue: result.status == BangumiFetchStatus.failed ? null : result,
          status: result.status,
          issue: result.issue,
          httpStatus: result.httpStatus,
        );
      },
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshPopular({
    int limit = 20,
    int offset = 0,
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final cache = diskCache;
    final key = 'popular:$limit:$offset';
    return _refresh<BangumiSubjectPage>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : () => cache.readSubjectPage(key, policy: _feedPolicy),
      writeDisk: cache == null ? null : (value, stamp) =>
          cache.writeSubjectPage(key, value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () async {
        final result = await client.fetchPopular(
          limit: limit,
          offset: offset,
          abortTrigger: abortTrigger,
        );
        return (
          attemptedValue: result.status == BangumiFetchStatus.failed ? null : result,
          status: result.status,
          issue: result.issue,
          httpStatus: result.httpStatus,
        );
      },
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiCalendarResult>> refreshCalendar({
    bool forceRefresh = false,
    Future<void>? abortTrigger,
  }) {
    final cache = diskCache;
    const key = 'calendar';
    return _refresh<BangumiCalendarResult>(
      key: key,
      forceRefresh: forceRefresh,
      readDisk: cache == null ? null : () => cache.readCalendar(key, policy: _feedPolicy),
      writeDisk: cache == null ? null : (value, stamp) =>
          cache.writeCalendar(key, value, policy: _feedPolicy, requestStamp: stamp),
      fetch: () async {
        final result = await client.fetchCalendar(abortTrigger: abortTrigger);
        return (
          attemptedValue: result.isComplete ? result : null,
          status: result.status,
          issue: result.issue,
          httpStatus: result.httpStatus,
        );
      },
    );
  }

  Future<BangumiDiscoveryRefresh<BangumiSubjectPage>> refreshSearchPage(
    String keyword, {
    bool bypassCache = false,
    int limit = 20,
    int offset = 0,
    Future<void>? abortTrigger,
  }) {
    return _refresh<BangumiSubjectPage>(
      key: _searchKey(keyword, limit, offset),
      fetch: () async {
        final result = await client.searchAnimeBasePage(
          keyword,
          bypassCache: bypassCache,
          limit: limit,
          offset: offset,
          abortTrigger: abortTrigger,
        );
        return (
          attemptedValue: result.status == BangumiFetchStatus.failed ? null : result,
          status: result.status,
          issue: result.issue,
          httpStatus: result.httpStatus,
        );
      },
    );
  }

  Future<BangumiDiscoveryRefresh<T>> _refresh<T>({
    required String key,
    bool forceRefresh = false,
    Future<BangumiDiscoveryCacheEntry<T>?> Function()? readDisk,
    Future<void> Function(T value, int stamp)? writeDisk,
    required Future<
        ({
          T? attemptedValue,
          BangumiFetchStatus status,
          BangumiFetchIssue? issue,
          int? httpStatus,
        })> Function() fetch,
  }) async {
    if (VelaNetworkSettingsStore.instance.loading) await VelaNetworkSettingsStore.instance.ensureLoaded();
    final requestStamp = writeDisk == null ? null : diskCache!.captureFeedStamp();
    final initial = scope;
    BangumiDiscoveryRefresh<T> cancelled() => BangumiDiscoveryRefresh<T>(
      status: BangumiFetchStatus.failed,
      issue: BangumiFetchIssue.cancelled,
      httpStatus: null,
      snapshot: null,
      attemptedValue: null,
      preservedPrevious: false,
      stale: false,
    );
    var previous = _cache[key] as BangumiDiscoverySnapshot<T>?;
    final nowBeforeFetch = _clock();
    if (readDisk != null && !forceRefresh) {
      if (previous != null && !previous.isExpiredAt(nowBeforeFetch)) {
        return BangumiDiscoveryRefresh<T>(
          status: BangumiFetchStatus.complete,
          issue: null,
          httpStatus: 200,
          snapshot: previous,
          attemptedValue: previous.value,
          preservedPrevious: true,
          stale: false,
        );
      }
      final diskEntry = await readDisk();
      if (initial != scope) {
        return cancelled();
      }
      if (diskEntry != null) {
        final diskSnapshot = BangumiDiscoverySnapshot<T>(
          value: diskEntry.value,
          fetchedAt: diskEntry.cachedAt,
          expiresAt: diskEntry.expiresAt,
        );
        previous ??= diskSnapshot;
        if (!diskEntry.isExpiredAt(nowBeforeFetch)) {
          _cache[key] = diskSnapshot;
          return BangumiDiscoveryRefresh<T>(
            status: BangumiFetchStatus.complete,
            issue: null,
            httpStatus: 200,
            snapshot: diskSnapshot,
            attemptedValue: diskSnapshot.value,
            preservedPrevious: true,
            stale: false,
          );
        }
      }
    }
    final attempt = await fetch();
    final now = _clock();
    if (initial != scope) {
      return cancelled();
    }
    if (attempt.status == BangumiFetchStatus.complete &&
        attempt.attemptedValue != null) {
      final value = attempt.attemptedValue as T;
      final effectiveTtl = writeDisk != null ? (diskCache?.ttl ?? ttl) : ttl;
      final snapshot = BangumiDiscoverySnapshot<T>(
        value: value,
        fetchedAt: now,
        expiresAt: now.add(effectiveTtl),
      );
      if (writeDisk != null) {
        await writeDisk(value, requestStamp!);
        if (initial != scope) return cancelled();
      }
      _cache[key] = snapshot;
      return BangumiDiscoveryRefresh<T>(
        status: attempt.status,
        issue: attempt.issue,
        httpStatus: attempt.httpStatus,
        snapshot: snapshot,
        attemptedValue: attempt.attemptedValue,
        preservedPrevious: false,
        stale: false,
      );
    }
    if (previous == null && readDisk != null) {
      final diskEntry = await readDisk();
      if (initial != scope) return cancelled();
      if (diskEntry != null) {
        previous = BangumiDiscoverySnapshot<T>(
          value: diskEntry.value,
          fetchedAt: diskEntry.cachedAt,
          expiresAt: diskEntry.expiresAt,
        );
      }
    }
    return BangumiDiscoveryRefresh<T>(
      status: attempt.status,
      issue: attempt.issue,
      httpStatus: attempt.httpStatus,
      snapshot: previous,
      attemptedValue: attempt.attemptedValue,
      preservedPrevious: previous != null,
      stale: previous != null && previous.isExpiredAt(now),
    );
  }

  static String _seasonKey(DateTime date, int limit, int offset) {
    final quarter = ((date.month - 1) ~/ 3) + 1;
    return 'season:${date.year}-$quarter:$limit:$offset';
  }

  static String _searchKey(String keyword, int limit, int offset) =>
      'search:${keyword.trim().toLowerCase()}:$limit:$offset';
}
