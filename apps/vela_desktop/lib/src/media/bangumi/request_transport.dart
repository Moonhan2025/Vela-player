import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../config/index.dart';
import '../../app/stream_play/index.dart' show HttpHopClient, RequestContext, StreamAddressPolicy, TransportFailure;
import 'catalog_models.dart';
import 'proxy_transport.dart';

/// One production budget across clients. Injected clients and third-party
/// still lookups use separate budgets, as they do not share the search circuit.
final class BangumiRequests {
  BangumiRequests(this._transport);

  final BangumiProxyTransport _transport;
  String get baseUrl => _transport.baseUrl;
  bool get officialDefault => _transport.officialDefault;
  Duration get timeout => _transport.timeout;
  DateTime Function() get clock => _transport.clock;

  // Share the production budget between search, subject and episode requests.
  static var _budget = BangumiBudget();
  static int _budgetRevision = -1;
  static String? _lastRequest;
  static DateTime? _searchUnavailableUntil;
  static bool get searchUnavailable =>
      _budgetRevision == bangumiNetwork.bangumiScopeRevision &&
      (_searchUnavailableUntil?.isAfter(DateTime.now()) ?? false);
  static String get requestDiagnostics => _lastRequest ?? 'idle';
  final _testBudget = BangumiBudget(spacing: Duration.zero);

  Future<({int status, Map<Object?, Object?>? body})> readResponse(http.BaseRequest request) async {
    ({int status, Object? body}) raw;
    try {
      raw = await readJson(request, rethrowTransportErrors: true);
    } on http.RequestAbortedException {
      return (status: 0, body: null);
    } on SocketException {
      raw = await _retryJsonAfterProxyRefresh(request);
    } on http.ClientException {
      raw = await _retryJsonAfterProxyRefresh(request);
    }
    final body = raw.body;
    return (status: raw.status, body: body is Map<Object?, Object?> ? body : null);
  }

  Future<({int status, Object? body})> _retryJsonAfterProxyRefresh(http.BaseRequest request) async {
    final provider = _transport.proxyProvider;
    if (!_transport.ownsClient || provider == null || !provider.usesProxy) {
      return (status: 0, body: null);
    }
    await provider.refresh();
    final retry = cloneBangumiRequest(request);
    if (retry == null) return (status: 0, body: null);
    return readJson(retry);
  }

  Future<({int status, Object? body})> readJson(
    http.BaseRequest request, {
    bool rethrowTransportErrors = false,
    bool catalog = false,
    bool mirror = false,
    void Function()? onSend,
  }) async {
    final network = bangumiNetwork;
    if (network.loading) await network.ensureLoaded();
    if (network.corrupt) return (status: 0, body: BangumiFetchIssue.configuration);
    final revision = network.bangumiScopeRevision;
    if (_budgetRevision != revision) {
      _budgetRevision = revision;
      _budget = BangumiBudget();
      _searchUnavailableUntil = null;
    }
    final budget = _transport.ownsClient ? _budget : _testBudget;
    final abort = request is http.AbortableRequest ? request.abortTrigger : null;
    if (!await budget.enter(abort)) {
      return (status: budget.throttled ? 429 : 0, body: null);
    }
    try {
      ({int status, Object? body}) result;
      try {
        if (revision != bangumiNetwork.bangumiScopeRevision || !_transport.allowsUri(request.url)) {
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
      if (revision != bangumiNetwork.bangumiScopeRevision ||
          (catalog && await BangumiAbortWatcher(abort).settled())) {
        return (status: 0, body: null);
      }
      if (_transport.ownsClient) {
        final endpoint = request.method == 'POST'
            ? 'search'
            : request.url.path.endsWith('/episodes')
            ? 'episodes'
            : 'subject';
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
    BangumiBudget budget,
    Future<void>? abort, {
    bool mirrorOnly = false,
  }) async {
    final backup = bangumiBackup(bangumiNetwork);
    if (backup == null ||
        _transport.explicitBaseUrl != null ||
        request.url.origin != BangumiProxyTransport.defaultRoot) {
      if (mirrorOnly) return (status: 0, body: null);
      return _send(request, budget);
    }
    final watcher = BangumiAbortWatcher(abort);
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
    final url = Uri.parse(
      '$backup${request.url.path}'
      '${request.url.hasQuery ? '?${request.url.query}' : ''}',
    );
    final retry = http.AbortableRequest(request.method, url, abortTrigger: abort)..followRedirects = false;
    if (request is http.Request) {
      final type = request.headers['content-type'];
      if (type != null) retry.headers['Content-Type'] = type;
      retry.bodyBytes = request.bodyBytes;
    }
    final context = RequestContext(null);
    IOClient? pinned;
    try {
      if (_transport.ownsClient) {
        // Pin the verified public address for direct TLS and proxy CONNECT.
        final hop = HttpHopClient(const StreamAddressPolicy.production(), null, null);
        final target = await hop.resolveHopTarget(url, context, repository: true).timeout(timeout);
        if (target.pinned == null || await watcher.settled()) return primary;
        pinned = IOClient(
          hop.createHopClient(
            target: target,
            context: context,
            requestTimeout: timeout,
            autoUncompress: true,
          ),
        );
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

  Future<({int status, Object? body})> _send(
    http.BaseRequest request,
    BangumiBudget budget, {
    bool reportTransport = false,
    void Function()? onSend,
    http.Client? clientOverride,
    bool Function()? stillCurrent,
  }) async {
    request.headers.addAll(const {
      'User-Agent': BangumiProxyTransport.userAgent,
      'Accept': 'application/json',
    });
    try {
      final client = clientOverride ?? await _transport.ensureClient();
      if (request is http.AbortableRequest && await BangumiAbortWatcher(request.abortTrigger).settled()) {
        return (status: 0, body: null);
      }
      if (stillCurrent != null && (!stillCurrent() || budget.throttled)) return (status: 0, body: null);
      if (!_transport.allowsUri(request.url)) return (status: 0, body: null);
      request.followRedirects = false;
      onSend?.call();
      return await client
          .send(request)
          .then((response) async {
            if (stillCurrent != null && !stillCurrent()) {
              unawaited(response.stream.listen(null).cancel());
              return (status: 0, body: null);
            }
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
                        final settings = bangumiNetwork.value;
                        value.removeWhere((_, url) {
                          if (url is! String) return true;
                          if (!settings.usesCustomBangumiBaseUrl) {
                            final target = Uri.tryParse(url);
                            return target == null || !_transport.allowsUri(target);
                          }
                          final rewritten = settings.rewriteBangumiCoverUrl(url);
                          final target = rewritten != null ? Uri.tryParse(rewritten) : null;
                          return target == null || !settings.allowsBangumiUri(target);
                        });
                      }
                      return value;
                    },
            );
            final errorStatus = jsonErrorEnvelopeStatus(decoded);
            if (errorStatus != null) {
              if (errorStatus == 429 && stillCurrent != null && stillCurrent()) {
                budget.throttle(response.headers['retry-after']);
              }
              return (status: errorStatus, body: null);
            }
            return (status: 200, body: decoded);
          })
          .timeout(timeout);
    } on SocketException {
      rethrow;
    } on http.ClientException {
      rethrow;
    } on FormatException {
      if (request.url.host == 'graphql.anilist.co' || request.url.host == 'api.ani.zip') {
        rethrow;
      }
      return (status: 200, body: null);
    } catch (error) {
      if (reportTransport && (error is TimeoutException || error is IOException)) rethrow;
      if (error is TimeoutException) return (status: 0, body: BangumiFetchIssue.timeout);
      return (status: 0, body: null);
    }
  }

  // AniList POST and AniZip GET have independent quotas. A proxy retry
  // stays inside the original slot and deadline, outside Bangumi search.
  final _stillBudgets = <String, BangumiBudget>{};
  int? _stillRevision;

  Future<Object?> stillJson(http.AbortableRequest request) async {
    if (!const {'https://graphql.anilist.co', 'https://api.ani.zip'}.contains(request.url.origin)) return null;
    final network = bangumiNetwork;
    final revision = network.bangumiScopeRevision;
    if (_stillRevision != revision) {
      _stillBudgets.clear();
      _stillRevision = revision;
    }
    final budget = _stillBudgets.putIfAbsent(
      request.url.origin,
      () => BangumiBudget(spacing: Duration.zero),
    );
    final stop = Completer<void>();
    void cancel() {
      if (!stop.isCompleted) stop.complete();
    }

    bool current() => !stop.isCompleted && identical(network, bangumiNetwork) &&
        revision == network.bangumiScopeRevision;
    request.abortTrigger?.then((_) => cancel());
    network.bangumiChanges.addListener(cancel);
    var entered = false;
    Timer? deadline;
    try {
      entered = await budget.enter(stop.future);
      if (!entered || !current()) return null;
      deadline = Timer(timeout, () {
        budget.observe(0);
        cancel();
      });

      Future<Object?> send() async {
        for (var attempt = 0; attempt < 2 && current() && !budget.throttled; attempt++) {
          final copy = http.AbortableRequest(request.method, request.url, abortTrigger: stop.future)
            ..headers.addAll(request.headers)
            ..bodyBytes = request.bodyBytes;
          try {
            final result = await _send(copy, budget, stillCurrent: current);
            if (!current()) return null;
            budget.observe(result.status);
            return result.status == 200 ? result.body : null;
          } on http.RequestAbortedException {
            return null;
          } catch (error) {
            if (error is! SocketException && error is! http.ClientException) rethrow;
            if (!current()) return null;
            final provider = _transport.proxyProvider;
            if (attempt != 0 || provider == null || !provider.usesProxy) {
              budget.observe(0);
              return null;
            }
            await provider.refresh();
          }
        }
        return null;
      }

      return await Future.any([send(), stop.future.then((_) => null)]);
    } finally {
      deadline?.cancel();
      network.bangumiChanges.removeListener(cancel);
      cancel();
      if (entered) budget.leave();
    }
  }
}
