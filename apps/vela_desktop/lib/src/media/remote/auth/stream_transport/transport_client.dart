import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../../stream_rule_adapter.dart';
import '../../../stream_session_cookie_jar.dart';
import '../../../stream_rules/challenge_classifier.dart';
import '../../../../quality/network_settings.dart';
import '../../../../quality/windows_proxy_resolver.dart';
import '../../../../quality/vela_http_client_factory.dart';
import 'http_hop_client.dart';
import 'request_context.dart';
import 'request_policy.dart';
import 'transport_types.dart';

final class StreamRangeOpenResult {
  const StreamRangeOpenResult._({
    this.blockCode,
    required this.status,
    this.response,
    this.redirects = 0,
    this.statusCode,
    this.proxyUnavailable = false,
  });

  final StreamFetchStatus status;
  final String? blockCode;
  final StreamRangeOpenResponse? response;
  final int redirects;
  final int? statusCode;
  final bool proxyUnavailable;

  bool get ok => status == StreamFetchStatus.ok;
  String get safeMessage =>
      proxyUnavailable ? '当前代理无法连接，请检查网络设置' : status.safeMessage;
}

final class StreamFetchResult {
  const StreamFetchResult._({
    this.crossedOrigin = false,
    this.blockCode,
    required this.status,
    this.response,
    this.redirects = 0,
    this.statusCode,
    this.proxyUnavailable = false,
  });

  final bool crossedOrigin;

  const StreamFetchResult.failure(
    StreamFetchStatus status, {
    int? statusCode,
    int redirects = 0,
    String? blockCode,
  }) : this._(status: status, statusCode: statusCode, redirects: redirects, blockCode: blockCode);

  final String? blockCode;

  final StreamFetchStatus status;
  final StreamFetchResponse? response;
  final int redirects;
  final int? statusCode;
  final bool proxyUnavailable;

  bool get ok => status == StreamFetchStatus.ok;
  String get safeMessage =>
      proxyUnavailable ? '当前代理无法连接，请检查网络设置' : status.safeMessage;

  @override
  String toString() =>
      'StreamFetchResult(status: ${status.name}, redirects: $redirects)';
}

/// Rule-bound snapshot. No session headers enter the transport's public maps.
final class StreamRuleRoute {
  StreamRuleRoute(this.rule) : revision = VelaNetworkSettingsStore.instance.revision,
      settings = VelaNetworkSettingsStore.instance.value, _leaseSource = null;

  // Share the resolved proxy with discovery, never its confirmation state.
  StreamRuleRoute.forMediaLease(StreamRuleRoute source)
      : rule = source.rule, revision = source.revision, settings = source.settings,
        _leaseSource = source;

  final StreamRuleRoute? _leaseSource;
  ResolvedProxy? _effectiveProxy;
  bool _confirmed = false;

  void confirmMediaLease() {
    if (_leaseSource != null && current && _effectiveProxy != null) _confirmed = true;
  }

  final CompiledStreamRule rule;
  final int revision;
  final VelaNetworkSettings settings;
  static final jar = StreamSessionCookieJar();
  static final _verified = <String, StreamSessionScope>{};
  static final _snapshots = <String, ResolvedProxy>{};
  bool usedSession = false;
  String? accessCode;
  bool verificationAttempted = false;
  static final restricted = <String, String>{};
  static final _failures = <String,int>{};
  static void recordUnreachable(String id) {
    if ((_failures[id] = (_failures[id] ?? 0) + 1) >= 2) restricted[id] = 'unreachable';
  }

  static void reachable(String id) {
    _failures.remove(id);
    if (restricted[id] == 'unreachable') restricted.remove(id);
  }

  static void clear() {
    _failures.clear();
    jar.clear();
    _verified.clear();
    _snapshots.clear();
    restricted.clear();
  }

  static void invalidate(String id) {
    _failures.remove(id);
    jar.invalidateRule(id);
    _verified.remove(id);
    _snapshots.remove(id);
    restricted.remove(id);
  }

  String get id => rule.document.id;
  bool get requiresProxy => settings.routeForRule(id) == StreamSourceNetworkRoute.proxy;
  late final digest = sha256.convert(utf8.encode(jsonEncode(rule.document.toJson()))).toString();
  late final Future<ResolvedProxy> route = _leaseSource?.route ?? (verified && _snapshots.containsKey(id)
      ? Future.value(_snapshots[id]!)
      : WindowsProxyResolver().resolveForRule(id, settings));
  bool get current => revision == VelaNetworkSettingsStore.instance.revision;
  StreamSessionScope scope(ResolvedProxy proxy) => (
    ruleId: id, ruleRevision: digest, origin: rule.baseUri!.origin,
    routeKey: proxy.routeKey, networkRevision: revision,
  );

  bool get verified {
    final key = _verified[id];
    return current && key != null && key.networkRevision == revision &&
        key.ruleRevision == digest && rule.baseUri != null && key.origin == rule.baseUri!.origin &&
        jar.headersFor(key, rule.baseUri!).isNotEmpty;
  }

  void verifiedWith(ResolvedProxy proxy) {
    if (!current) return;
    _verified[id] = scope(proxy);
    _snapshots[id] = proxy;
    while (_verified.length > 16) {
      invalidate(_verified.keys.first);
    }
  }

  Future<ResolvedProxy> resolve() async {
    final proxy = _effectiveProxy ?? await route;
    if ((!current && !_confirmed) || proxy.hasError || requiresProxy && (proxy.isDirect ||
        rule.baseUri == null || proxy.findProxyString(rule.baseUri!) == 'DIRECT')) {
      throw const ProxyUnavailable();
    }
    if (_leaseSource != null) _effectiveProxy = proxy;
    return proxy;
  }

  Future<void Function(int, Map<String,String>, String)> inject(
      HttpClientRequest request, Uri uri, bool crossed) async {
    final proxy = await resolve();
    if (crossed || rule.baseUri?.origin != uri.origin) return (_, _, _) {};
    final key = scope(proxy);
    final headers = jar.headersFor(key, uri);
    final version = headers.isEmpty ? null : jar.versionFor(key);
    if (version != null) usedSession = true;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    return (int status, Map<String,String> evidence, String text) {
      if (!current || jar.versionFor(key) != version) return;
      final code = streamRuleBlockCode(evidence, text, statusCode: status);
      if (status == 403 || code != null) {
        accessCode = code ?? 'site_blocked';
        restricted[id] = accessCode!;
        if (version != null) jar.invalidate(key, version: version);
      }
    };
  }
}

/// Restricted HTTPS transport for explicit user domain allowlists. It is not
/// a generic proxy and does not alter private-server playback or mpv.
final class StreamTransport {
  StreamTransport({
    required Set<String> allowedHosts,
    this.redirectHosts,
    StreamAddressPolicy addressPolicy = const StreamAddressPolicy.production(),
    this.hostPolicy = StreamTransportHostPolicy.explicitAllowlist,
    this.timeout = const Duration(seconds: 10),
    this.maxResponseBytes = 8 * 1024 * 1024,
    int maxConcurrentRequests = 4,
    Duration minimumRequestInterval = const Duration(milliseconds: 100),
    Future<List<InternetAddress>> Function(String host)? resolveHostForTesting,
    this.resolveProxyForTesting,
    StreamRuleRoute? ruleRoute,
    bool requiresProxy = false,
  }) : ruleRoute = ruleRoute ?? addressPolicy.mediaRoute ?? addressPolicy.ruleRoute,
       _addressPolicy = addressPolicy,
       _policy = RequestPolicy(allowedHosts, addressPolicy, hostPolicy),
       _hops = HttpHopClient(
         addressPolicy,
         resolveHostForTesting,
         resolveProxyForTesting,
         (ruleRoute ?? addressPolicy.mediaRoute ?? addressPolicy.ruleRoute)?.resolve,
         requiresProxy || (ruleRoute ?? addressPolicy.ruleRoute)?.requiresProxy == true,
       ),
       _rateLimiter = RequestRateLimiter(
         _validateConcurrency(maxConcurrentRequests),
         _validateInterval(minimumRequestInterval),
       ) {
    if (timeout <= Duration.zero) {
      throw ArgumentError.value(timeout, 'timeout');
    }
    if (maxResponseBytes <= 0) {
      throw ArgumentError.value(maxResponseBytes, 'maxResponseBytes');
    }
  }

  final Set<String>? redirectHosts;
  final StreamRuleRoute? ruleRoute;
  final StreamAddressPolicy _addressPolicy;
  final StreamTransportHostPolicy hostPolicy;
  final RequestPolicy _policy;
  final HttpHopClient _hops;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  final RequestRateLimiter _rateLimiter;
  final Set<RequestContext> _contexts = <RequestContext>{};

  final Duration timeout;
  final int maxResponseBytes;
  bool _closed = false;
  Uri _redirect(Uri current, String location) {
    final next = _policy.resolveRedirect(current, location);
    if (redirectHosts != null && current.origin != next.origin &&
        !redirectHosts!.contains(next.host)) {
      throw const TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    return next;
  }

  // The HLS loader and CDN adapter keep their existing request APIs.
  // Scope inheritance to the async call, never to a reusable transport.
  static final _mediaScope = Object();

  static Future<T> withMediaScope<T>(
    Future<T> Function() run, {
    required bool stripped,
  }) => runZoned(run, zoneValues: {_mediaScope: stripped});

  static bool get _stripped => Zone.current[_mediaScope] == true;

  StreamAddressPolicy get addressPolicy => _addressPolicy;

  static const int _maxRedirects = 2;

  Set<String> get allowedHosts => _policy.allowedHosts;

  static int _validateConcurrency(int value) {
    if (value <= 0 || value > 64) {
      throw ArgumentError.value(value, 'maxConcurrentRequests');
    }
    return value;
  }

  static Duration _validateInterval(Duration value) {
    if (value < Duration.zero) {
      throw ArgumentError.value(value, 'minimumRequestInterval');
    }
    return value;
  }

  void close() {
    _closed = true;
    _rateLimiter.close();
    _hops.close();
    final contexts = _contexts.toList();
    for (final context in contexts) {
      context.abort();
    }
  }

  Future<StreamFetchResult> get(
    Uri uri, {
    bool allowSensitiveQuery = false,
    Map<String, String> headers = const <String, String>{},
    int? maxBytes,
    StreamRequestCancellation? cancellation,
  }) {
    return _dispatch(
      method: 'GET',
      allowSensitiveQuery: allowSensitiveQuery,
      initialUri: uri,
      headers: headers,
      body: null,
      maxBytes: maxBytes ?? maxResponseBytes,
      cancellation: cancellation,
    );
  }

  /// Repository-safe GET: never follows redirects. Any 3xx response fails
  /// before a second hop is resolved or contacted. Origin, address, header,
  /// timeout, cancellation and size policy match [get].
  Future<StreamFetchResult> getNoRedirect(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    int? maxBytes,
    StreamRequestCancellation? cancellation,
  }) {
    return _dispatch(
      method: 'GET',
      initialUri: uri,
      headers: headers,
      body: null,
      maxBytes: maxBytes ?? maxResponseBytes,
      cancellation: cancellation,
      followRedirects: false,
    );
  }

  /// Fetches exactly one explicit inclusive byte range. Rules cannot supply a
  /// Range header; callers pass numeric bounds only. The request requires a
  /// matching 206 response, identity encoding, bounded length and timeout.
  Future<StreamFetchResult> getRange(
    Uri uri, {
    required int start,
    required int end,
    Map<String, String> headers = const <String, String>{},
    int? maxBytes,
    Duration? timeout,
    StreamRequestCancellation? cancellation,
    bool allowShorterRange = false,
    bool allowSensitiveQuery = false,
  }) {
    if (_closed) {
      return Future<StreamFetchResult>.value(
        const StreamFetchResult.failure(StreamFetchStatus.closed),
      );
    }
    if (start < 0 || end < start) {
      return Future<StreamFetchResult>.value(
        const StreamFetchResult.failure(StreamFetchStatus.invalidRequest),
      );
    }
    final length = end - start + 1;
    final limit = maxBytes ?? maxResponseBytes;
    if (limit <= 0 || limit > maxResponseBytes || length > limit) {
      return Future<StreamFetchResult>.value(
        const StreamFetchResult.failure(StreamFetchStatus.invalidRequest),
      );
    }
    if (timeout != null &&
        (timeout <= Duration.zero || timeout > this.timeout)) {
      return Future<StreamFetchResult>.value(
        const StreamFetchResult.failure(StreamFetchStatus.invalidRequest),
      );
    }
    if (!_rangeHeadersAllowed(headers)) {
      return Future<StreamFetchResult>.value(
        const StreamFetchResult.failure(StreamFetchStatus.blockedHeader),
      );
    }
    return _dispatch(
      method: 'GET',
      initialUri: uri,
      headers: headers,
      body: null,
      maxBytes: length,
      cancellation: cancellation,
      requestTimeout: timeout,
      range: RangeRequest(start, end),
      allowShorterRange: allowShorterRange,
      allowSensitiveQuery: allowSensitiveQuery,
    );
  }

  /// Opens one bounded single-range response and exposes its body as a stream,
  /// matching lease callbacks that must not buffer a full chunk. Redirects,
  /// DNS/IP validation, rate limiting, timeout and cancellation follow the
  /// same transport rules as [getRange].
  Future<StreamRangeOpenResult> openRange(
    Uri uri, {
    bool allowSensitiveQuery = false,
    bool allowSequential = false,
    bool allowShorterRange = false,
    required int start,
    required int end,
    Map<String, String> headers = const <String, String>{},
    int? maxBytes,
    Duration? timeout,
    StreamRequestCancellation? cancellation,
  }) async {
    if (_closed) {
      return const StreamRangeOpenResult._(status: StreamFetchStatus.closed);
    }
    if (start < 0 || end < start) {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.invalidRequest,
      );
    }
    final range = RangeRequest(start, end);
    final limit = maxBytes ?? maxResponseBytes;
    if (limit <= 0 || limit > maxResponseBytes || range.length > limit) {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.invalidRequest,
      );
    }
    if (timeout != null &&
        (timeout <= Duration.zero || timeout > this.timeout)) {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.invalidRequest,
      );
    }
    if (!_rangeHeadersAllowed(headers)) {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.blockedHeader,
      );
    }
    final effectiveTimeout = timeout ?? this.timeout;
    final context = RequestContext(cancellation);
    _contexts.add(context);
    var rateHeld = false;
    var handedOff = false;
    HttpClient? activeClient;
    StreamController<List<int>>? controller;
    StreamSubscription<List<int>>? subscription;

    void releaseRate() {
      if (!rateHeld) return;
      rateHeld = false;
      _rateLimiter.release();
    }

    void teardown({bool reusable = false}) {
      releaseRate();
      final sub = subscription;
      subscription = null;
      if (sub != null) unawaited(sub.cancel());
      final client = activeClient;
      activeClient = null;
      if (client != null) {
        _hops.release(client, context, reusable: reusable);
      }
      _contexts.remove(context);
      context.dispose();
    }

    try {
      final execution = () async {
        var currentUri = uri;
        var redirects = 0;
        var crossed = _stripped;
        if (!_policy.headersValid(headers)) {
          throw const TransportFailure(StreamFetchStatus.blockedHeader);
        }
        final initialHeaders = _policy.sanitizeOutgoingHeaders(headers);
        final visited = <String>{};
        while (true) {
          if (context.cancelled) throw const Cancelled();
          if (context.aborted) throw const Cancelled();
          if (_closed) throw const TransportFailure(StreamFetchStatus.closed);
          final activeHeaders = crossed
              ? _policy.crossOriginHeaders(initialHeaders)
              : initialHeaders;
          try {
            _policy.validateUri(
              currentUri,
              activeHeaders,
              allowSensitiveQuery: allowSensitiveQuery,
            );
          } on TransportFailure catch (error) {
            if (redirects > 0) {
              throw const TransportFailure(StreamFetchStatus.blockedRedirect);
            }
            throw TransportFailure(error.status);
          }
          if (!visited.add(currentUri.toString())) {
            throw const TransportFailure(StreamFetchStatus.redirectLoop);
          }
          HopTarget target;
          try {
            target = await _hops.resolveHopTarget(currentUri, context);
          } on TransportFailure catch (error) {
            if (redirects > 0) {
              throw const TransportFailure(StreamFetchStatus.blockedRedirect);
            }
            throw TransportFailure(error.status);
          }
          if (!await _rateLimiter.acquire(context)) {
            if (_closed) {
              throw const TransportFailure(StreamFetchStatus.closed);
            }
            if (context.cancelled) throw const Cancelled();
            throw const TransportFailure(StreamFetchStatus.timeout);
          }
          rateHeld = true;
          final client = _hops.createHopClient(
            uri: currentUri,
            headers: activeHeaders,
            target: target,
            context: context,
            requestTimeout: effectiveTimeout,
            autoUncompress: false,
          );
          activeClient = client;

          try {
            final request = await client.openUrl('GET', currentUri);
            request.followRedirects = false;

            for (final entry in activeHeaders.entries) {
              request.headers.set(entry.key, entry.value);
            }
            request.headers.set(HttpHeaders.rangeHeader, range.headerValue);
            request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
            final observe = await ruleRoute?.inject(request, currentUri, crossed);
            final response = await request.close();
            final evidence = {
              for (final key in ['cf-mitigated','x-challenge'])
                if (response.headers[key] case final values?) key: values.join(','),
            };
            observe?.call(response.statusCode, evidence, '');
            final status = response.statusCode;
            if (redirectStatuses.contains(status)) {
              final location = response.headers.value(
                HttpHeaders.locationHeader,
              );
              await response.listen(null).cancel();
              _hops.release(client, context);
              activeClient = null;

              releaseRate();
              if (redirects >= _maxRedirects) {
                throw const TransportFailure(
                  StreamFetchStatus.tooManyRedirects,
                );
              }
              if (location == null || location.trim().isEmpty) {
                throw const TransportFailure(StreamFetchStatus.protocolError);
              }
              final next = _redirect(currentUri, location);
              if (next.origin != currentUri.origin) crossed = true;
              currentUri = next;
              redirects++;
              continue;
            }
            if (status < 200 || status >= 300) {
              var text = '';
              if (HttpHopClient.textual(response)) {
                text = await HttpHopClient.readEvidence(response, context, effectiveTimeout);
                observe?.call(status, evidence, text);
              } else {
                await response.listen(null).cancel();
              }
              _hops.release(client, context);
              activeClient = null;

              releaseRate();
              return StreamRangeOpenResult._(
                status: StreamFetchStatus.httpError,
                blockCode: streamRuleBlockCode(evidence, text, statusCode: status),
                statusCode: status,
                redirects: redirects,
              );
            }
            final sample = await HttpHopClient.inspectRange(
                response, context, effectiveTimeout, evidence, observe);
            if (sample.block != null) {
              await sample.body.listen(null).cancel();
              return StreamRangeOpenResult._(status: StreamFetchStatus.httpError,
                  statusCode: status, redirects: redirects, blockCode: sample.block);
            }
            final sequential =
                allowSequential &&
                status == 200 &&
                start == 0 &&
                response.contentLength >= range.length &&
                response.contentLength <= 8 * 1024 * 1024 * 1024 &&
                response.headers.value('content-range') == null;
            if (!sequential && status != 206) {
              await sample.body.listen(null).cancel();
              throw const TransportFailure(StreamFetchStatus.protocolError);
            }
            final encoding = response.headers
                .value(HttpHeaders.contentEncodingHeader)
                ?.trim()
                .toLowerCase();
            if (encoding != null &&
                encoding.isNotEmpty &&
                encoding != 'identity') {
              await sample.body.listen(null).cancel();
              throw const TransportFailure(StreamFetchStatus.protocolError);
            }
            final requested = sequential
                ? response.contentLength
                : range.length;
            final parsedRange = sequential
                ? ParsedContentRange(0, requested - 1, requested)
                : parseContentRange(response.headers.value('content-range'));
            if (parsedRange == null ||
                parsedRange.start != range.start ||
                parsedRange.end >= range.start + requested ||
                (!allowShorterRange &&
                    parsedRange.end != range.start + requested - 1)) {
              await sample.body.listen(null).cancel();
              throw const TransportFailure(StreamFetchStatus.protocolError);
            }
            final expected = parsedRange.end - parsedRange.start + 1;
            final declared = response.contentLength;
            if (declared >= 0 && declared != expected) {
              await sample.body.listen(null).cancel();
              throw const TransportFailure(StreamFetchStatus.protocolError);
            }
            final responseHeaders = <String, String>{};
            response.headers.forEach((name, values) {
              responseHeaders[name.toLowerCase()] = values.join(', ');
            });
            final bodyController = StreamController<List<int>>();
            controller = bodyController;
            var received = 0;
            var finished = false;
            void finish({Object? error, StackTrace? stackTrace}) {
              if (finished) return;
              finished = true;
              if (error != null && !bodyController.isClosed) {
                bodyController.addError(error, stackTrace);
              }
              if (!bodyController.isClosed) {
                unawaited(bodyController.close());
              }
              teardown(reusable: error == null);
            }

            final sub = sample.body
                .timeout(effectiveTimeout)
                .listen(
                  (chunk) {
                    if (context.cancelled || context.aborted) {
                      finish(error: const Cancelled());
                      return;
                    }
                    received += chunk.length;
                    if (received > expected) {
                      finish(
                        error: const TransportFailure(
                          StreamFetchStatus.responseTooLarge,
                        ),
                      );
                      return;
                    }
                    if (!bodyController.isClosed) bodyController.add(chunk);
                  },
                  onError: (Object error, StackTrace stackTrace) {
                    finish(
                      error: context.cancelled ? const Cancelled() : error,
                      stackTrace: stackTrace,
                    );
                  },
                  onDone: () {
                    if (context.cancelled || context.aborted) {
                      finish(error: const Cancelled());
                      return;
                    }
                    if (received != expected) {
                      finish(
                        error: const TransportFailure(
                          StreamFetchStatus.protocolError,
                        ),
                      );
                      return;
                    }
                    finish();
                  },
                  cancelOnError: true,
                );
            subscription = sub;
            bodyController.onPause = sub.pause;
            bodyController.onResume = sub.resume;
            bodyController.onCancel = () => teardown();
            handedOff = true;
            return StreamRangeOpenResult._(
              status: StreamFetchStatus.ok,
              response: StreamRangeOpenResponse(
                statusCode: status,
                headers: responseHeaders,
                body: bodyController.stream,
                rangeStart: parsedRange.start,
                rangeEnd: parsedRange.end,
                totalBytes: parsedRange.total,
              ),
              redirects: redirects,
              statusCode: status,
            );
          } catch (_) {
            if (identical(activeClient, client)) {
              _hops.release(client, context);
              activeClient = null;
            }

            releaseRate();
            rethrow;
          }
        }
      }();
      return await execution.timeout(
        effectiveTimeout,
        onTimeout: () {
          context.abort();
          return const StreamRangeOpenResult._(
            status: StreamFetchStatus.timeout,
          );
        },
      );
    } on ProxyUnavailable {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.protocolError,
        proxyUnavailable: true,
      );
    } on Cancelled {
      return const StreamRangeOpenResult._(status: StreamFetchStatus.cancelled);
    } on TransportFailure catch (error) {
      return StreamRangeOpenResult._(
        status: context.cancelled ? StreamFetchStatus.cancelled : error.status,
      );
    } on TlsException {
      return StreamRangeOpenResult._(
        status: context.cancelled
            ? StreamFetchStatus.cancelled
            : StreamFetchStatus.tlsError,
      );
    } on SocketException {
      return StreamRangeOpenResult._(
        status: context.cancelled
            ? StreamFetchStatus.cancelled
            : StreamFetchStatus.unreachable,
      );
    } catch (_) {
      if (context.cancelled) {
        return const StreamRangeOpenResult._(
          status: StreamFetchStatus.cancelled,
        );
      }
      if (context.aborted) {
        return const StreamRangeOpenResult._(status: StreamFetchStatus.timeout);
      }
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.protocolError,
      );
    } finally {
      if (!handedOff) {
        final c = controller;
        controller = null;
        if (c != null && !c.isClosed) unawaited(c.close());
        teardown();
      }
    }
  }

  bool _rangeHeadersAllowed(Map<String, String> headers) {
    for (final name in headers.keys) {
      if (name.toLowerCase() == 'accept-encoding') return false;
    }
    return true;
  }

  Future<StreamFetchResult> postTemplate({
    required Uri uri,
    required String bodyTemplate,
    required Map<String, String> variables,
    String contentType = 'application/x-www-form-urlencoded; charset=utf-8',
    Map<String, String> headers = const <String, String>{},
    int? maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    final String rendered;
    try {
      rendered = _policy.renderTemplate(bodyTemplate, variables, contentType);
    } on TransportFailure catch (error) {
      return StreamFetchResult.failure(error.status);
    }
    return postBody(
      uri: uri,
      body: rendered,
      contentType: contentType,
      headers: headers,
      maxBytes: maxBytes,
      cancellation: cancellation,
    );
  }

  /// Serialized by the rule adapter. Braces here are data.
  Future<StreamFetchResult> postBody({
    required Uri uri,
    required String? body,
    required String contentType,
    Map<String, String> headers = const {},
    int? maxBytes,
    StreamRequestCancellation? cancellation,
  }) async {
    final bytes = body == null ? null : utf8.encode(body);
    final multipart = RegExp(r'^multipart/form-data; *boundary=[a-zA-Z0-9_-]{1,70}$',
        caseSensitive: false).hasMatch(contentType);
    if (bytes != null && (bytes.length > 256 * 1024 ||
        !multipart && !const {
          'text/plain',
          'application/json',
          'application/x-www-form-urlencoded',
        }.contains(contentType.split(';').first.trim().toLowerCase()))) {
      return const StreamFetchResult.failure(
        StreamFetchStatus.blockedPostTemplate,
      );
    }
    final postHeaders = <String, String>{};
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type') continue;
      postHeaders[entry.key] = entry.value;
    }
    if (bytes != null) postHeaders['Content-Type'] = contentType;
    return _dispatch(
      method: 'POST',
      initialUri: uri,
      headers: postHeaders,
      body: bytes,
      maxBytes: maxBytes ?? maxResponseBytes,
      cancellation: cancellation,
    );
  }

  Future<StreamFetchResult> _dispatch({
    required String method,
    required Uri initialUri,
    required Map<String, String> headers,
    required List<int>? body,
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
    Duration? requestTimeout,
    RangeRequest? range,
    bool followRedirects = true,
    bool allowShorterRange = false,
    bool allowSensitiveQuery = false,
  }) async {
    if (_closed) {
      return const StreamFetchResult.failure(StreamFetchStatus.closed);
    }
    if (maxBytes <= 0) {
      return const StreamFetchResult.failure(StreamFetchStatus.invalidRequest);
    }
    final effectiveTimeout = requestTimeout ?? timeout;
    final context = RequestContext(cancellation);
    _contexts.add(context);
    try {
      final execution = _executeWithRedirects(
        method: method,
        initialUri: initialUri,
        headers: Map<String, String>.unmodifiable(headers),
        body: body,
        maxBytes: maxBytes,
        context: context,
        requestTimeout: effectiveTimeout,
        range: range,
        followRedirects: followRedirects,
        allowShorterRange: allowShorterRange,
        allowSensitiveQuery: allowSensitiveQuery,
      );
      // DNS resolution may outlive its reader. End the deadline as soon as
      // the request is aborted, even when the resolver cannot be cancelled.
      return await Future.any<StreamFetchResult>([
        execution,
        context.whenAborted.then(
          (_) => const StreamFetchResult.failure(StreamFetchStatus.cancelled),
        ),
      ]).timeout(
        effectiveTimeout,
        onTimeout: () {
          context.abort();
          return const StreamFetchResult.failure(StreamFetchStatus.timeout);
        },
      );
    } on ProxyUnavailable {
      return const StreamFetchResult._(
        status: StreamFetchStatus.protocolError,
        proxyUnavailable: true,
      );
    } on Cancelled {
      return const StreamFetchResult.failure(StreamFetchStatus.cancelled);
    } on TransportFailure catch (error) {
      return StreamFetchResult.failure(
        context.cancelled ? StreamFetchStatus.cancelled : error.status,
      );
    } catch (_) {
      if (context.cancelled) {
        return const StreamFetchResult.failure(StreamFetchStatus.cancelled);
      }
      if (context.aborted) {
        return const StreamFetchResult.failure(StreamFetchStatus.timeout);
      }
      return const StreamFetchResult.failure(StreamFetchStatus.protocolError);
    } finally {
      _contexts.remove(context);
      context.dispose();
    }
  }

  Future<StreamFetchResult> _executeWithRedirects({
    required String method,
    required Uri initialUri,
    required Map<String, String> headers,
    required List<int>? body,
    required int maxBytes,
    required RequestContext context,
    required Duration requestTimeout,
    required RangeRequest? range,
    required bool followRedirects,
    required bool allowShorterRange,
    required bool allowSensitiveQuery,
  }) async {
    var currentUri = initialUri;
    var redirects = 0;
    var crossed = _stripped;
    if (!_policy.headersValid(headers)) {
      throw const TransportFailure(StreamFetchStatus.blockedHeader);
    }
    final initialHeaders = _policy.sanitizeOutgoingHeaders(headers);
    final visited = <String>{};
    while (true) {
      if (context.cancelled) throw const Cancelled();
      if (context.aborted) throw const Cancelled();
      if (_closed) throw const TransportFailure(StreamFetchStatus.closed);
      final activeHeaders = crossed
          ? _policy.crossOriginHeaders(initialHeaders)
          : initialHeaders;
      try {
        _policy.validateUri(
          currentUri,
          activeHeaders,
          allowSensitiveQuery: allowSensitiveQuery,
        );
      } on TransportFailure catch (error) {
        if (redirects > 0) {
          throw const TransportFailure(StreamFetchStatus.blockedRedirect);
        }
        throw TransportFailure(error.status);
      }
      if (!visited.add(currentUri.toString())) {
        throw const TransportFailure(StreamFetchStatus.redirectLoop);
      }
      final HopTarget target;
      try {
        target = await _hops.resolveHopTarget(
          currentUri,
          context,
          repository: !followRedirects && currentUri.scheme == 'https',
        );
      } on TransportFailure catch (error) {
        if (redirects > 0) {
          throw const TransportFailure(StreamFetchStatus.blockedRedirect);
        }
        throw TransportFailure(error.status);
      }
      if (context.cancelled || context.aborted) throw const Cancelled();
      if (!await _rateLimiter.acquire(context)) {
        if (_closed) throw const TransportFailure(StreamFetchStatus.closed);
        if (context.cancelled) throw const Cancelled();
        throw const TransportFailure(StreamFetchStatus.timeout);
      }
      try {
        final hop = await _hops.sendHop(
          hostPolicyIsRuleRequest: hostPolicy == StreamTransportHostPolicy.explicitAllowlist,
          inject: ruleRoute == null ? null : (request) => ruleRoute!.inject(request, currentUri, crossed),
          method: method,
          uri: currentUri,
          headers: activeHeaders,
          body: body,
          maxBytes: maxBytes,
          context: context,
          target: target,
          requestTimeout: requestTimeout,
          range: range,
          allowShorterRange: allowShorterRange,
        );
        if (hop.redirect) {
          if (!followRedirects) {
            throw const TransportFailure(StreamFetchStatus.blockedRedirect);
          }
          if (method != 'GET') {
            final sameOriginPreserving =
                (hop.statusCode == 307 || hop.statusCode == 308) &&
                _policy.sameOriginForRedirect(hop.location, currentUri);
            if (!sameOriginPreserving) {
              throw const TransportFailure(StreamFetchStatus.blockedRedirect);
            }
          }
          if (redirects >= _maxRedirects) {
            throw const TransportFailure(StreamFetchStatus.tooManyRedirects);
          }
          final location = hop.location;
          if (location == null || location.trim().isEmpty) {
            throw const TransportFailure(StreamFetchStatus.protocolError);
          }
          final next = _redirect(currentUri, location);
          if (method != 'GET' && next.origin != currentUri.origin) {
            throw const TransportFailure(StreamFetchStatus.blockedRedirect);
          }
          if (next.origin != currentUri.origin) crossed = true;
          currentUri = next;
          redirects++;
          continue;
        }
        final statusCode = hop.statusCode;
        if (statusCode >= 200 && statusCode < 300 && hop.blockCode == null) {
          return StreamFetchResult._(
            crossedOrigin: crossed,
            status: StreamFetchStatus.ok,
            response: StreamFetchResponse(
              statusCode: statusCode,
              headers: hop.headers ?? const <String, String>{},
              bodyBytes: hop.bodyBytes ?? Uint8List(0),
              uri: currentUri,
              rangeStart: hop.rangeStart,
              rangeEnd: hop.rangeEnd,
              totalBytes: hop.totalBytes,
            ),
            redirects: redirects,
            statusCode: statusCode,
          );
        }
        return StreamFetchResult.failure(
          StreamFetchStatus.httpError,
          blockCode: hop.blockCode,
          statusCode: statusCode,
          redirects: redirects,
        );
      } finally {
        _rateLimiter.release();
      }
    }
  }

  static Uri resolveRedirectForPolicy(
    Uri currentUri,
    String location, {
    required StreamTransportHostPolicy hostPolicy,
  }) => RequestPolicy.resolveRedirectForPolicy(
    currentUri,
    location,
    hostPolicy: hostPolicy,
  );
}
