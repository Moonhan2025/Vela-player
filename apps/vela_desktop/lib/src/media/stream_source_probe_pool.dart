import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../quality/network_settings.dart';
import '../quality/windows_proxy_resolver.dart';
import 'remote/auth/safe_redirect_guard.dart' show RestrictedAddressReason;
import 'remote/auth/stream_transport.dart';
import 'stream_episode_match.dart';
import 'stream_rule_adapter.dart';
import 'stream_search_query_planner.dart';
import 'stream_rule_resolution.dart';

/// Lifecycle status of a single rule inside [StreamSourceProbePool].
enum StreamSourceProbeStatus { probing, hit, empty, failed }

/// Streaming status snapshot emitted for a single rule during multi-source
/// probing.
@immutable
final class StreamSourceProbeUpdate {
  StreamSourceProbeUpdate({
    required this.ruleId,
    required this.ruleName,
    required this.ruleVersion,
    required this.priorityIndex,
    required this.status,
    List<StreamRuleSearchItem> items = const <StreamRuleSearchItem>[],
    this.matchedKeyword,
    this.elapsedMs = 0,
    this.failureReason,
  }) : items = List<StreamRuleSearchItem>.unmodifiable(items);

  final String ruleId;
  final String ruleName;
  final String ruleVersion;
  final int priorityIndex;
  final StreamSourceProbeStatus status;
  final List<StreamRuleSearchItem> items;
  final String? matchedKeyword;
  final int elapsedMs;
  final String? failureReason;

  bool get isDone => status != StreamSourceProbeStatus.probing;
}

/// Dynamic sort order for probe results:
/// `hit` -> `probing` -> `empty` -> `failed`, preserving rule priority order
/// within the same status bucket.
int compareStreamSourceProbeUpdates(
  StreamSourceProbeUpdate a,
  StreamSourceProbeUpdate b,
) {
  final rankA = _probeStatusRank(a.status);
  final rankB = _probeStatusRank(b.status);
  if (rankA != rankB) {
    return rankA.compareTo(rankB);
  }
  return a.priorityIndex.compareTo(b.priorityIndex);
}

int _probeStatusRank(StreamSourceProbeStatus status) => switch (status) {
  StreamSourceProbeStatus.hit => 0,
  StreamSourceProbeStatus.probing => 1,
  StreamSourceProbeStatus.empty => 2,
  StreamSourceProbeStatus.failed => 3,
};

enum SourceHealth {
  available('可用'),
  slow('慢'),
  restricted('受限'),
  dead('失效');

  const SourceHealth(this.label);
  final String label;
}

typedef SourceHealthResult = ({
  SourceHealth status,
  int elapsedMs,
  String reason,
  RestrictedAddressReason? restriction,
});

/// Reusable bounded-concurrency multi-source search pool.
///
/// Pure media layer with zero UI coupling and zero WebView2 usage during
/// search probing: HTTP 403/503 or challenge pages fail fast with a concise
/// reason instead of launching hidden WebView2 controllers.
final class StreamSourceProbePool {
  const StreamSourceProbePool({
    this.maxConcurrency = defaultMaxConcurrency,
    this.requestTimeout = defaultRequestTimeout,
    this.httpClient,
    this.transport,
    this.addressPolicy = const StreamAddressPolicy.desktop(),
    this.resolveProxyForTesting,
    this.resolveHostForTesting,
  });

  static const int defaultMaxConcurrency = 6;
  static const Duration defaultRequestTimeout = Duration(seconds: 12);
  static const int defaultMaxKeywords = StreamSearchQueryPlanner.keywordLimit;

  final int maxConcurrency;
  final Duration requestTimeout;
  final StreamRuleHttpClient? httpClient;
  final StreamTransport? transport;
  final StreamAddressPolicy addressPolicy;
  final Future<List<InternetAddress>> Function(String)? resolveHostForTesting;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;

  // Check the declared landing page only. Never run rule code or follow links.
  Future<Map<String, SourceHealthResult>> checkHealth(
    Map<String, Uri?> targets, {
    required StreamRequestCancellation cancellation,
    Future<int> Function(Uri, StreamRequestCancellation)? requestForTesting,
  }) async {
    final results = <String, SourceHealthResult>{};
    final queue = targets.entries.iterator;
    final active = <StreamRequestCancellation>{};
    unawaited(
      cancellation.whenCancelled.then((_) {
        for (final token in active.toList()) {
          token.cancel();
        }
      }),
    );
    Future<int> request(String id, Uri uri, StreamRequestCancellation token) async {
      if (requestForTesting != null) return requestForTesting(uri, token);
      final literal = InternetAddress.tryParse(uri.host);
      if (literal != null) throw RestrictedAddressReason.classify([literal]);
      var restriction = RestrictedAddressReason.privateNetwork;
      final client = StreamTransport(
        // Observe exactly the answer checked by the transport. Never filter,
        // retry or resolve a second time to explain a blocked address.
        resolveHostForTesting: (host) async {
          final addresses =
              await (resolveHostForTesting ?? InternetAddress.lookup)(host);
          restriction = RestrictedAddressReason.classify(addresses);
          return addresses;
        },
        allowedHosts: {uri.host},
        requiresProxy: VelaNetworkSettingsStore.instance.value.routeForRule(id) ==
            StreamSourceNetworkRoute.proxy,
        timeout: requestTimeout,
        addressPolicy: StreamAddressPolicy.desktop(
          allowTunFakeIp: false,
          // Preserve the no-redirect DNS pinning policy even when following
          // the global proxy. Each probe owns a fresh transport.
          useSystemProxy:
              addressPolicy.useRepositoryProxy &&
              VelaNetworkSettingsStore.instance.value.effectiveRouteForRule(id) !=
                  VelaProxyMode.direct,
        ),
        resolveProxyForTesting: resolveProxyForTesting ?? () => WindowsProxyResolver().resolveForRule(id),
      );
      try {
        final response = await client.getNoRedirect(
          uri,
          maxBytes: 512 * 1024,
          cancellation: token,
        );
        if (response.ok) {
          final page = response.response!;
          if (streamRuleLooksLikeChallenge(page.headers, page.text, statusCode: page.statusCode)) return 403;
          return page.statusCode;
        }
        if (response.status == StreamFetchStatus.httpError &&
            response.statusCode != null) {
          return response.statusCode!;
        }
        if (response.status == StreamFetchStatus.blockedAddress) {
          throw restriction;
        }
        throw response.status;
      } finally {
        client.close();
      }
    }

    Future<void> worker() async {
      while (!cancellation.isCancelled && queue.moveNext()) {
        final entry = queue.current;
        final watch = Stopwatch()..start();
        final token = StreamRequestCancellation();
        active.add(token);
        var status = SourceHealth.restricted;
        var reason = '';
        RestrictedAddressReason? restriction;
        try {
          final uri = entry.value;
          if (uri == null ||
              uri.scheme != 'https' ||
              uri.host.isEmpty ||
              uri.port != 443 ||
              uri.userInfo.isNotEmpty) {
            reason = '缺少可安全访问的 HTTPS 站点地址';
          } else {
            final code = await Future.any([
              request(entry.key, uri, token),
              token.whenCancelled.then<int>(
                (_) => throw StreamFetchStatus.cancelled,
              ),
            ]).timeout(requestTimeout);
            if (code >= 200 && code < 300) {
              status = watch.elapsedMilliseconds >= 1500
                  ? SourceHealth.slow
                  : SourceHealth.available;
            } else {
              if (code == 404 || code == 410 || code >= 500 && code != 503) {
                status = SourceHealth.dead;
              }
              reason = code == 403 ? '站点拒绝访问或要求验证' : '站点返回 $code';
            }
          }
        } on RestrictedAddressReason catch (blocked) {
          restriction = blocked;
          reason = blocked.message;
        } on ArgumentError {
          reason = '站点域名不符合安全访问要求';
        } on TimeoutException {
          status = SourceHealth.dead;
          reason = '连接超时';
        } on StreamFetchStatus catch (error) {
          if ({
            StreamFetchStatus.timeout,
            StreamFetchStatus.unreachable,
            StreamFetchStatus.tlsError,
          }.contains(error)) {
            status = SourceHealth.dead;
          }
          reason = error.safeMessage;
        } catch (_) {
          status = SourceHealth.dead;
          reason = '无法连接站点';
        } finally {
          active.remove(token);
          token.cancel();
        }
        if (!cancellation.isCancelled) {
          results[entry.key] = (
            status: status,
            elapsedMs: watch.elapsedMilliseconds,
            reason: reason,
            restriction: restriction,
          );
        }
      }
    }

    await Future.wait(
      List.generate(maxConcurrency.clamp(1, 32), (_) => worker()),
    );
    return results;
  }

  /// Normalizes and deduplicates probe keywords, capping at [maxKeywords].
  static List<String> normalizeKeywords(
    Iterable<String?> rawKeywords, {
    int maxKeywords = defaultMaxKeywords,
  }) {
    final limit = maxKeywords < 1 ? 1 : maxKeywords;
    final seen = <String>{};
    final out = <String>[];
    for (final raw in StreamSearchQueryPlanner.beforeLimit(rawKeywords, limit)) {
      final trimmed = raw == null
          ? null
          : StreamSearchQueryPlanner.sanitize(raw);
      if (trimmed == null || trimmed.isEmpty) continue;
      if (seen.add(trimmed)) {
        out.add(trimmed);
        if (out.length >= limit) break;
      }
    }
    return List<String>.unmodifiable(out);
  }

  /// Probes all [rules] concurrently with a fixed worker pool ceiling and
  /// streams per-rule [StreamSourceProbeUpdate] transitions as they occur.
  Stream<StreamSourceProbeUpdate> probeAll({
    required List<CompiledStreamRule> rules,
    required List<String> keywords,
    StreamRequestCancellation? cancellation,
    int? maxConcurrency,
    StreamEpisodeQuery? target,
  }) {
    final controller = StreamController<StreamSourceProbeUpdate>();
    final effectiveCancel = StreamRequestCancellation();
    if (cancellation != null) {
      if (cancellation.isCancelled) {
        effectiveCancel.cancel();
      } else {
        unawaited(
          cancellation.whenCancelled.then((_) => effectiveCancel.cancel()),
        );
      }
    }
    controller.onCancel = effectiveCancel.cancel;

    final normalized = normalizeKeywords(keywords);
    final normalizedKeywords = keywords is StreamWorkAliases
        ? StreamWorkAliases(normalized, originalTitle: keywords.originalTitle) : normalized;
    final concurrency = (maxConcurrency ?? this.maxConcurrency).clamp(1, 32);

    void safeAdd(StreamSourceProbeUpdate update) {
      if (!controller.isClosed && !effectiveCancel.isCancelled) {
        controller.add(update);
      }
    }

    Future<void> run() async {
      if (rules.isEmpty || effectiveCancel.isCancelled) {
        if (!controller.isClosed) await controller.close();
        return;
      }
      var nextIndex = 0;
      final workerCount = rules.length < concurrency
          ? rules.length
          : concurrency;

      Future<void> worker() async {
        while (!effectiveCancel.isCancelled) {
          final index = nextIndex;
          if (index >= rules.length) return;
          nextIndex = index + 1;

          final rule = rules[index];
          safeAdd(
            StreamSourceProbeUpdate(
              ruleId: rule.document.id,
              ruleName: _ruleDisplayName(rule),
              ruleVersion: rule.document.version,
              priorityIndex: index,
              status: StreamSourceProbeStatus.probing,
            ),
          );
          final update = await probeSingle(
            rule,
            keywords: normalizedKeywords,
            target: target ?? StreamEpisodeQuery(aliases: keywords),
            priorityIndex: index,
            cancellation: effectiveCancel,
          );
          safeAdd(update);
        }
      }

      try {
        await Future.wait<void>(
          List<Future<void>>.generate(workerCount, (_) => worker()),
        );
      } finally {
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    }

    unawaited(run());
    return controller.stream;
  }

  /// Plan variants for up to [defaultMaxKeywords] input titles. Stop at
  /// the first relevant response or failure, without starting WebView2.
  Future<StreamSourceProbeUpdate> probeSingle(
    CompiledStreamRule rule, {
    required List<String> keywords,
    int priorityIndex = 0,
    StreamEpisodeQuery? target,
    StreamRequestCancellation? cancellation,
  }) async {
    final watch = Stopwatch()..start();
    final ruleId = rule.document.id;
    final ruleName = _ruleDisplayName(rule);
    final ruleVersion = rule.document.version;

    StreamSourceProbeUpdate finish({
      required StreamSourceProbeStatus status,
      List<StreamRuleSearchItem> items = const <StreamRuleSearchItem>[],
      String? matchedKeyword,
      String? failureReason,
    }) {
      watch.stop();
      return StreamSourceProbeUpdate(
        ruleId: ruleId,
        ruleName: ruleName,
        ruleVersion: ruleVersion,
        priorityIndex: priorityIndex,
        status: status,
        items: items,
        matchedKeyword: matchedKeyword,
        elapsedMs: watch.elapsedMilliseconds,
        failureReason: failureReason,
      );
    }

    final approvedHosts = _approvedHostsForRule(rule);
    if (!rule.compatible ||
        (!rule.playReady && !rule.requiresWebview) ||
        !rule.stages.containsKey(StreamRuleStageKind.search) ||
        approvedHosts.isEmpty) {
      return finish(
        status: StreamSourceProbeStatus.failed,
        failureReason: '解析失败',
      );
    }

    final names = normalizeKeywords(keywords);
    if (names.isEmpty) {
      return finish(status: StreamSourceProbeStatus.empty);
    }

    const adapter = StreamRuleAdapter();

    final aliases = target?.aliases;
    final plan = StreamSearchQueryPlanner.plan(
      title: names.first,
      originalTitle: keywords is StreamWorkAliases ? keywords.originalTitle :
          aliases is StreamWorkAliases ? aliases.originalTitle : null,
      aliases: names.skip(1).toList(),
    );
    final search = rule.stages[StreamRuleStageKind.search]!;
    final paged = RegExp(r'@page\b|\{\s*page\s*\}').hasMatch(
      [search.urlTemplate, search.queryTemplate, search.bodyTemplate].join(' '),
    );
    final attempts = [
      (plan.first, 1),
      if (paged) (plan.first, 2),
      for (final name in plan.skip(1)) (name, 1),
    ];
    final work = target ?? StreamEpisodeQuery(aliases: keywords);
    List<StreamRuleSearchItem>? fallback;
    String? fallbackKeyword;
    for (final (keyword, page) in attempts.take(defaultMaxKeywords)) {
      if (cancellation?.isCancelled ?? false) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '已取消',
        );
      }

      final StreamRuleTransportRequest request;
      try {
        request = adapter.buildSearchRequest(
          rule,
          keyword: keyword,
          page: page,
        );
      } on StreamRuleFormatException {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '解析失败',
        );
      } catch (_) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '解析失败',
        );
      }

      final outboundError = _validateOutboundUri(request.uri, approvedHosts);
      if (outboundError != null) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '站点拦截',
        );
      }

      final fetchResult = await StreamSearchFlights.send(
        scope: (httpClient ?? transport ?? this, requestTimeout),
        rule: rule,
        query: keyword,
        page: page,
        cancellation: cancellation,
        fetch: (token) => _fetch(rule, request, approvedHosts, token),
      );

      if (!fetchResult.ok || fetchResult.response == null) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: _reasonForFetchFailure(
            fetchResult.status,
            statusCode: fetchResult.statusCode,
          ),
        );
      }

      final response = fetchResult.response!;
      if (response.statusCode == 403 || response.statusCode == 503) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '需要验证/被拦截',
        );
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '网络异常',
        );
      }
      if (streamRuleBlockCode(response.headers, response.bodyText, statusCode: response.statusCode) != null) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '需要验证/被拦截',
        );
      }

      final List<StreamRuleSearchItem> items;
      try {
        items = adapter.parseSearchResponse(rule, response);
      } on StreamRuleFormatException catch (error) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: error.code == 'challenge_detected'
              ? '需要验证/被拦截'
              : '解析失败',
        );
      } catch (_) {
        return finish(
          status: StreamSourceProbeStatus.failed,
          failureReason: '解析失败',
        );
      }

      if (items.isNotEmpty) {
        final result = matchStreamSearchResults(
          work: work,
          candidates: items.map(streamSearchCandidate).toList(),
        );
        if (result.tier == StreamMatchTier.rejected) {
          fallback ??= items;
          fallbackKeyword ??= keyword;
          continue;
        }
        return finish(
          status: StreamSourceProbeStatus.hit,
          items: items,
          matchedKeyword: keyword,
        );
      }
    }

    if (fallback != null) {
      return finish(
        status: StreamSourceProbeStatus.hit,
        items: fallback,
        matchedKeyword: fallbackKeyword,
      );
    }
    return finish(status: StreamSourceProbeStatus.empty);
  }

  Future<StreamRuleHttpResult> _fetch(
    CompiledStreamRule rule,
    StreamRuleTransportRequest request,
    Set<String> approvedHosts,
    StreamRequestCancellation token,
  ) async {
    final route = addressPolicy.routeFor(rule) ?? StreamRuleRoute(rule);
    final supplied = transport;
    final reuse = supplied != null && (!route.requiresProxy || identical(supplied.ruleRoute, route));
    final ownsTransport = httpClient == null && !reuse;
    final localTransport = ownsTransport
        ? StreamTransport(
            allowedHosts: approvedHosts,
            ruleRoute: resolveProxyForTesting == null && (addressPolicy.useSystemProxy || route.requiresProxy)
                ? route : null,
            requiresProxy: route.requiresProxy,
            resolveHostForTesting: resolveHostForTesting,
            addressPolicy: addressPolicy,
            resolveProxyForTesting: resolveProxyForTesting,
          )
        : supplied;
    final client = httpClient ?? StreamTransportRuleHttpClient(localTransport!);
    try {
      return await _sendWithTimeout(
        client: client,
        request: request,
        approvedHosts: approvedHosts,
        timeout: requestTimeout,
        cancellation: token,
      );
    } finally {
      if (ownsTransport && localTransport != null) {
        localTransport.close();
      }
    }
  }

  static Future<StreamRuleHttpResult> _sendWithTimeout({
    required StreamRuleHttpClient client,
    required StreamRuleTransportRequest request,
    required Set<String> approvedHosts,
    required Duration timeout,
    required StreamRequestCancellation? cancellation,
  }) {
    if (cancellation?.isCancelled ?? false) {
      return Future<StreamRuleHttpResult>.value(
        const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
      );
    }
    final local = StreamRequestCancellation();
    if (cancellation != null) {
      cancellation.addListener(local.cancel);
    }
    final completer = Completer<StreamRuleHttpResult>();
    final timer = Timer(timeout, () {
      if (completer.isCompleted) return;
      local.cancel();
      completer.complete(
        const StreamRuleHttpResult.failure(StreamFetchStatus.timeout),
      );
    });
    if (cancellation != null) {
      unawaited(
        cancellation.whenCancelled.then((_) {
          if (completer.isCompleted) return;
          timer.cancel();
          completer.complete(
            const StreamRuleHttpResult.failure(StreamFetchStatus.cancelled),
          );
        }),
      );
    }

    Future<StreamRuleHttpResult>.sync(
      () => client.send(request, cancellation: local),
    ).then(
      (result) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          _checkFinalAuthority(request, result, approvedHosts),
        );
      },
      onError: (Object _, StackTrace _) {
        if (completer.isCompleted) return;
        timer.cancel();
        completer.complete(
          const StreamRuleHttpResult.failure(StreamFetchStatus.protocolError),
        );
      },
    );

    return completer.future;
  }

  static StreamRuleHttpResult _checkFinalAuthority(
    StreamRuleTransportRequest request,
    StreamRuleHttpResult result,
    Set<String> approvedHosts,
  ) {
    if (!result.ok || result.response == null) return result;
    final finalUri = result.response!.finalUri ?? request.uri;
    final error = _validateOutboundUri(finalUri, approvedHosts);
    if (error != null) {
      return StreamRuleHttpResult.failure(error);
    }
    return result;
  }

  static StreamFetchStatus? _validateOutboundUri(
    Uri uri,
    Set<String> approvedHosts,
  ) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return StreamFetchStatus.schemeNotAllowed;
    }
    if (uri.userInfo.isNotEmpty || uri.hasFragment) {
      return StreamFetchStatus.blockedRedirect;
    }
    if (!StreamRuleUrlGuard.isSafeUri(uri)) {
      return StreamFetchStatus.blockedAddress;
    }
    final host = uri.host.toLowerCase();
    if (host.isEmpty || host.endsWith('.') || !approvedHosts.contains(host)) {
      return StreamFetchStatus.hostNotAllowed;
    }
    return null;
  }

  static String _reasonForFetchFailure(
    StreamFetchStatus status, {
    int? statusCode,
  }) {
    if (statusCode == 403 || statusCode == 503) {
      return '需要验证/被拦截';
    }
    return switch (status) {
      StreamFetchStatus.timeout => '超时',
      StreamFetchStatus.cancelled => '已取消',
      StreamFetchStatus.hostNotAllowed ||
      StreamFetchStatus.schemeNotAllowed ||
      StreamFetchStatus.portNotAllowed ||
      StreamFetchStatus.blockedAddress ||
      StreamFetchStatus.blockedRedirect ||
      StreamFetchStatus.tooManyRedirects ||
      StreamFetchStatus.redirectLoop ||
      StreamFetchStatus.blockedHeader ||
      StreamFetchStatus.blockedPostTemplate ||
      StreamFetchStatus.invalidRequest => '站点拦截',
      StreamFetchStatus.httpError ||
      StreamFetchStatus.tlsError ||
      StreamFetchStatus.unreachable ||
      StreamFetchStatus.closed ||
      StreamFetchStatus.protocolError ||
      StreamFetchStatus.responseTooLarge ||
      StreamFetchStatus.ok => '网络异常',
    };
  }

  static String _ruleDisplayName(CompiledStreamRule rule) {
    final name = rule.document.name.trim();
    return name.isEmpty ? rule.document.id : name;
  }

  static Set<String> _approvedHostsForRule(CompiledStreamRule rule) {
    final hosts = <String>{};
    final baseUri = rule.baseUri;
    if (baseUri != null) {
      final host = baseUri.host.toLowerCase();
      if (_isValidHost(host)) hosts.add(host);
    }
    for (final stage in rule.stages.values) {
      final templateHost = _literalTemplateHost(stage.urlTemplate);
      if (templateHost != null) hosts.add(templateHost);
      final itemHost = _literalTemplateHost(stage.itemUrlTemplate);
      if (itemHost != null) hosts.add(itemHost);
    }
    return Set<String>.unmodifiable(hosts);
  }

  static String? _literalTemplateHost(String? template) {
    if (template == null) return null;
    final trimmed = template.trim();
    if (trimmed.isEmpty) return null;
    final match = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://([^/?#]+)')
        .firstMatch(trimmed);
    if (match == null) return null;
    final scheme = match.group(1)!.toLowerCase();
    if (scheme != 'https' && scheme != 'http') return null;
    final authority = match.group(2)!;
    if (authority.contains('{') ||
        authority.contains('}') ||
        authority.contains('@') ||
        authority.contains('\\') ||
        authority.contains('%')) {
      return null;
    }
    final uri = Uri.tryParse('$scheme://$authority');
    if (uri == null || uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    return _isValidHost(host) ? host : null;
  }

  static bool _isValidHost(String host) =>
      host.isNotEmpty && !host.endsWith('.') && !host.contains(' ');
}

/// Shared mapping for automatic selection and the manual source sheet.
StreamSearchCandidate streamSearchCandidate(StreamRuleSearchItem item) =>
    StreamSearchCandidate(
      title: item.name,
      alternateTitles: _alternateTitles(item),
      year: _candidateYear(item),
      subtitle:
          item.extra['subtitle'] ?? item.extra['subTitle'] ?? item.description,
    );

List<String> _alternateTitles(StreamRuleSearchItem item) {
  final titles = <String>[];
  for (final key in const <String>[
    'aliases',
    'alternateTitles',
    'alternativeTitles',
    'otherNames',
  ]) {
    final raw = item.extra[key];
    if (raw == null) continue;
    for (final part in raw.split(RegExp(r'[|;,，；]'))) {
      final trimmed = part.trim();
      if (trimmed.isNotEmpty) titles.add(trimmed);
    }
  }
  return titles;
}

int? _candidateYear(StreamRuleSearchItem item) =>
    int.tryParse(item.extra['year']?.trim() ?? '');

/// Coalesce only the HTTP stage. Each consumer retains its own cancellation,
/// parsing, challenge handling and chapter selection.
abstract final class StreamSearchFlights {
  static final _pending =
      <(Object, int, String, String, Uri?, String, int), _Flight>{};

  static Future<StreamRuleHttpResult> send({
    required Object scope,
    required CompiledStreamRule rule,
    required String query,
    required int page,
    required StreamRequestCancellation? cancellation,
    required Future<StreamRuleHttpResult> Function(StreamRequestCancellation)
    fetch,
  }) async {
    const cancelled = StreamRuleHttpResult.failure(StreamFetchStatus.cancelled);
    if (cancellation?.isCancelled ?? false) return cancelled;
    final key = (
      scope,
      VelaNetworkSettingsStore.instance.revision,
      rule.document.id,
      rule.document.version,
      rule.baseUri,
      query.toLowerCase(),
      page,
    );
    final flight = _pending.putIfAbsent(key, () => _Flight(fetch));
    flight.consumers++;
    final result = Completer<StreamRuleHttpResult>();
    var released = false;
    void release({bool abort = false}) {
      if (released) return;
      released = true;
      if (--flight.consumers == 0) {
        _pending.remove(key);
        if (abort) flight.token.cancel();
      }
    }

    final detach = cancellation?.addListener(() {
      release(abort: true);
      if (!result.isCompleted) result.complete(cancelled);
    });
    try {
      unawaited(
        flight.future.then(
          (value) {
            if (!result.isCompleted) result.complete(value);
          },
          onError: (Object error, StackTrace stack) {
            if (!result.isCompleted) result.completeError(error, stack);
          },
        ),
      );
      return await result.future;
    } finally {
      detach?.call();
      release();
    }
  }
}

final class _Flight {
  _Flight(
    Future<StreamRuleHttpResult> Function(StreamRequestCancellation) fetch,
  ) {
    future = Future.sync(() => fetch(token));
  }
  final token = StreamRequestCancellation();
  late final Future<StreamRuleHttpResult> future;
  int consumers = 0;
}
