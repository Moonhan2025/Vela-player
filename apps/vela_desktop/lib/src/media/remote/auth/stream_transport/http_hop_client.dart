import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../../../quality/network_settings.dart';
import '../../../../quality/vela_http_client_factory.dart';
import '../../../../quality/windows_proxy_resolver.dart';
import '../../../stream_rules/challenge_classifier.dart';
import 'request_context.dart';
import 'tls_socket.dart';
import 'transport_types.dart';

final class RangeRequest {
  const RangeRequest(this.start, this.end);
  final int start;
  final int end;
  int get length => end - start + 1;
  String get headerValue => 'bytes=$start-$end';
}

final class ParsedContentRange {
  const ParsedContentRange(this.start, this.end, this.total);
  final int start;
  final int end;
  final int total;
}

ParsedContentRange? parseContentRange(String? value) {
  if (value == null) return null;
  final match = RegExp(
    r'^bytes\s+([0-9]+)-([0-9]+)/([0-9]+)$',
    caseSensitive: false,
  ).firstMatch(value.trim());
  if (match == null) return null;
  final start = int.tryParse(match.group(1)!);
  final end = int.tryParse(match.group(2)!);
  final total = int.tryParse(match.group(3)!);
  if (start == null ||
      end == null ||
      total == null ||
      start < 0 ||
      end < start ||
      total <= end) {
    return null;
  }
  return ParsedContentRange(start, end, total);
}

final class ProxyEndpoint {
  const ProxyEndpoint(this.host, this.port);

  final String host;
  final int port;
}

final class HopTarget {
  const HopTarget._({
    this.addresses = const [],
    this.resolvedProxy,
    this.proxyEndpoint,
  });

  factory HopTarget.direct(List<InternetAddress> pinned) =>
      HopTarget._(addresses: pinned);

  factory HopTarget.proxy(
    ResolvedProxy resolvedProxy,
    ProxyEndpoint endpoint, {
    List<InternetAddress> pinned = const [],
  }) => HopTarget._(
    resolvedProxy: resolvedProxy,
    proxyEndpoint: endpoint,
    addresses: pinned,
  );

  final List<InternetAddress> addresses;
  InternetAddress? get pinned => addresses.firstOrNull;
  final ResolvedProxy? resolvedProxy;
  final ProxyEndpoint? proxyEndpoint;
}

final class HopResult {
  const HopResult._({
    required this.redirect,
    required this.statusCode,
    this.location,
    this.blockCode,
    this.headers,
    this.bodyBytes,
    this.rangeStart,
    this.rangeEnd,
    this.totalBytes,
  });

  factory HopResult.redirect(int statusCode, String? location) =>
      HopResult._(redirect: true, statusCode: statusCode, location: location);

  factory HopResult.failure(int statusCode, String? code) =>
      HopResult._(redirect: false, statusCode: statusCode, blockCode: code);

  factory HopResult.success(
    int statusCode,
    Map<String, String> headers,
    Uint8List bodyBytes, {
    int? rangeStart,
    int? rangeEnd,
    int? totalBytes,
  }) => HopResult._(
    redirect: false,
    statusCode: statusCode,
    headers: headers,
    bodyBytes: bodyBytes,
    rangeStart: rangeStart,
    rangeEnd: rangeEnd,
    totalBytes: totalBytes,
  );

  final bool redirect;
  final int statusCode;
  final String? location;
  final String? blockCode;
  final Map<String, String>? headers;
  final Uint8List? bodyBytes;
  final int? rangeStart;
  final int? rangeEnd;
  final int? totalBytes;
}

const Set<int> redirectStatuses = {301, 302, 303, 307, 308};

final class HttpHopClient {
  HttpHopClient(
    this._addressPolicy,
    this._hostResolver,
    this.resolveProxyForTesting,
    [this.resolveRuleRoute, this.requiresProxy = false]
  );

  final bool requiresProxy;
  final StreamAddressPolicy _addressPolicy;
  final Future<List<InternetAddress>> Function(String host)? _hostResolver;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  final Future<ResolvedProxy> Function()? resolveRuleRoute;
  static const Duration _proxyCacheTtl = Duration(seconds: 4);
  Future<ResolvedProxy>? _proxyFuture;
  DateTime? _proxyResolvedAt;
  int _proxySettingsRevision = -1;

  Future<List<InternetAddress>> _resolveVerified(
    Uri uri,
    RequestContext context, {
    bool proxied = false,
    bool trustedTun = false,
  }) async {
    final host = uri.host.toLowerCase();
    List<InternetAddress> addresses;
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (!_addressPolicy.allowsAddress(literal)) {
        throw const TransportFailure(StreamFetchStatus.blockedAddress);
      }
      addresses = <InternetAddress>[literal];
    } else {
      try {
        final resolver = _hostResolver;
        addresses = resolver != null
            ? await resolver(host)
            : await InternetAddress.lookup(host, type: InternetAddressType.any);
      } catch (_) {
        if (context.cancelled) throw const Cancelled();
        throw const TransportFailure(StreamFetchStatus.unreachable);
      }
    }
    if (context.cancelled || context.aborted) throw const Cancelled();
    if (addresses.isEmpty) {
      throw const TransportFailure(StreamFetchStatus.blockedAddress);
    }
    // A TUN may synthesize both A and AAAA records. Require the IPv4 range and
    // reject mixed answers, ordinary ULA, and IPv6-only private answers.
    final synthetic =
        literal == null &&
        host.contains('.') &&
        !host.endsWith('.local') &&
        !host.endsWith('.localhost') &&
        !host.endsWith('.internal') &&
        !host.endsWith('.invalid') &&
        !host.endsWith('.lan') &&
        !host.endsWith('.home.arpa') &&
        addresses.any((a) => a.type == InternetAddressType.IPv4) &&
        addresses.every(
          (a) =>
              StreamAddressPolicy.isTunFakeIpAddress(a) &&
              (a.type == InternetAddressType.IPv4 ||
                  a.rawAddress.first == 0xfd),
        );
    if (synthetic && trustedTun) return const [];
    if (synthetic && !proxied && _addressPolicy.allowTunFakeIp) {
      return addresses;
    }
    for (final address in addresses) {
      if (!_addressPolicy.isLoopbackTest
          ? !StreamAddressPolicy.isPublicAddress(address)
          : !StreamAddressPolicy.isLoopbackAddress(address)) {
        throw const TransportFailure(StreamFetchStatus.blockedAddress);
      }
    }
    // Keep resolver preference, but try the other family second.
    final ordered = addresses.toSet().toList();
    final alternate = ordered.indexWhere((ip) => ip.type != ordered.first.type);
    if (alternate > 1) ordered.insert(1, ordered.removeAt(alternate));
    return ordered;
  }

  Future<HopTarget> resolveHopTarget(
    Uri uri,
    RequestContext context, {
    bool repository = false,
  }) async {
    final enabled = repository
        ? _addressPolicy.useRepositoryProxy
        : _addressPolicy.useSystemProxy &&
              (_addressPolicy.useGlobalRoute ||
                  VelaNetworkSettingsStore.instance.value.streamRuleRoute !=
                      VelaProxyMode.direct);
    final resolved = resolveRuleRoute != null ? await resolveRuleRoute!() :
        enabled || requiresProxy ? await _resolveProxy() : ResolvedProxy.direct;
    if (context.cancelled || context.aborted) throw const Cancelled();
    if (resolved.hasError) throw const ProxyUnavailable();
    final endpoint = _proxyForUri(resolved, uri);
    if (endpoint == null && (requiresProxy || _addressPolicy.ruleRoute?.requiresProxy == true)) {
      throw const ProxyUnavailable();
    }
    if (endpoint != null) {
      if (ProxyHealthGuard.unavailable(resolved.proxyUri!)) {
        throw const ProxyUnavailable();
      }
      // Only an explicitly configured local TUN proxy may resolve a
      // synthetic answer. A remote proxy must always receive a verified IP.
      final localProxy =
          InternetAddress.tryParse(endpoint.host)?.isLoopback ?? false;
      final pinned = await _resolveVerified(
        uri,
        context,
        proxied: true,
        trustedTun:
            uri.scheme == 'https' &&
            localProxy &&
            (repository || _addressPolicy.allowTunFakeIp),
      );
      if (uri.scheme != 'https') {
        throw const TransportFailure(StreamFetchStatus.schemeNotAllowed);
      }
      return HopTarget.proxy(resolved, endpoint, pinned: pinned);
    }
    final pinned = await _resolveVerified(uri, context);
    return HopTarget.direct(pinned);
  }

  Future<ResolvedProxy> _resolveProxy() {
    final testing = resolveProxyForTesting;
    if (testing != null) {
      return _proxyFuture ??= _loadProxy();
    }
    final currentRevision = VelaNetworkSettingsStore.instance.revision;
    final now = DateTime.now();
    final existing = _proxyFuture;
    final resolvedAt = _proxyResolvedAt;
    if (existing != null &&
        resolvedAt != null &&
        _proxySettingsRevision == currentRevision &&
        now.difference(resolvedAt) < _proxyCacheTtl) {
      return existing;
    }
    _proxySettingsRevision = currentRevision;
    _proxyResolvedAt = now;
    return _proxyFuture = _loadProxy();
  }

  Future<ResolvedProxy> _loadProxy() async {
    try {
      final testing = resolveProxyForTesting;
      if (testing != null) return await testing();
      return await WindowsProxyResolver().resolveFromSettings();
    } catch (_) {
      throw const ProxyUnavailable();
    }
  }

  ProxyEndpoint? _proxyForUri(ResolvedProxy resolved, Uri targetUri) {
    final directive = resolved.findProxyString(targetUri).trim();
    if (directive.toUpperCase() == 'DIRECT') return null;
    if (!directive.toUpperCase().startsWith('PROXY ')) return null;
    final proxyUri = resolved.proxyUri;
    if (proxyUri == null || resolved.hasError) return null;
    final scheme = proxyUri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    final host = proxyUri.host.trim();
    final port = proxyUri.hasPort
        ? proxyUri.port
        : (scheme == 'https' ? 443 : 80);
    if (host.isEmpty || port < 1 || port > 65535) return null;
    return ProxyEndpoint(host, port);
  }

  // An idle client is checked out exclusively. Cancelling one stream can
  // therefore tear down even an in-progress CONNECT without touching peers.
  final _idle = <Object, HttpClient>{};
  final _leased = <HttpClient, Object>{};
  bool _closed = false;

  void close() {
    _closed = true;
    for (final client in _idle.values) {
      client.close(force: true);
    }
    _idle.clear();
  }

  void release(
    HttpClient client,
    RequestContext context, {
    bool reusable = false,
  }) {
    final key = _leased.remove(client);
    if (key == null) return;
    context.detach(client);
    if (!reusable || _closed || context.aborted) {
      client.close(force: true);
      return;
    }
    _idle.remove(key)?.close();
    _idle[key] = client;
    if (_idle.length > 24) _idle.remove(_idle.keys.first)?.close();
  }

  HttpClient createHopClient({
    Uri? uri,
    Map<String, String> headers = const {},
    required HopTarget target,
    required RequestContext context,
    required Duration requestTimeout,
    required bool autoUncompress,
  }) {
    final proxy = target.resolvedProxy;
    final key = (
      VelaNetworkSettingsStore.instance.revision,
      uri?.origin,
      proxy?.routeKey,
      target.addresses.map((a) => a.address).join(','),
      autoUncompress,
      requestTimeout,
      sha256.convert(utf8.encode(jsonEncode(headers))).toString(),
    );
    final existing = _idle.remove(key);
    final client =
        existing ??
        VelaHttpClientFactory.open(
          target.addresses.isEmpty ? proxy! : ResolvedProxy.direct,
          timeout: requestTimeout,
        );
    _leased[client] = key;
    context.attach(client);
    if (existing != null) return client;
    client.autoUncompress = autoUncompress;
    if (target.addresses.isEmpty) return client;
    client.connectionFactory = (url, host, port) async {
      if (host != null ||
          port != null ||
          (uri != null && url.origin != uri.origin)) {
        throw const SocketException('Invalid pinned origin');
      }
      final dial = RequestContext(null);
      return ConnectionTask.fromSocket(
        _connect(url, target, requestTimeout, dial),
        dial.abort,
      );
    };
    return client;
  }

  Future<Socket> _connect(
    Uri uri,
    HopTarget target,
    Duration budget,
    RequestContext dial,
  ) async {
    final clock = Stopwatch()..start();
    for (final (index, address) in target.addresses.indexed) {
      if (dial.aborted) throw const Cancelled();
      final left = budget - clock.elapsed;
      if (left <= Duration.zero) throw TimeoutException('Connect');
      final last = index == target.addresses.length - 1;
      final attempt = RequestContext(null);
      dial.addCleanup(attempt.abort);
      try {
        final slice = last ? left : left ~/ 2;
        final task = await _dialPinned(
          uri,
          address,
          target.proxyEndpoint,
          target.resolvedProxy,
          attempt,
        ).timeout(slice);
        final socket = await task.socket;
        if (dial.aborted) {
          socket.destroy();
          throw const Cancelled();
        }
        return socket;
      } catch (error) {
        attempt.abort();
        if (last || error is ProxyUnavailable || error is Cancelled) rethrow;
      }
    }
    throw const SocketException('No address');
  }

  Future<ConnectionTask<Socket>> _dialPinned(
    Uri uri,
    InternetAddress pinned,
    ProxyEndpoint? proxy,
    ResolvedProxy? resolvedProxy,
    RequestContext context,
  ) async {
    if (context.aborted) {
      throw const SocketException('Request aborted');
    }
    if (proxy != null && resolvedProxy != null) {
      final task = await ProxyHealthGuard.tunnel(
        resolvedProxy.proxyUri!,
        uri,
        pinned: pinned,
      );
      context.addCleanup(task.cancel);
      final socket = await task.socket;
      context.addCleanup(socket.destroy);
      return ConnectionTask.fromSocket(Future.value(socket), task.cancel);
    }
    if (uri.scheme.toLowerCase() == 'https') {
      final rawTask = await RawSocket.startConnect(pinned, uri.port);
      context.addCleanup(rawTask.cancel);
      final rawSocket = await rawTask.socket;
      context.addCleanup(() {
        unawaited(closeRawSocket(rawSocket));
      });
      if (context.aborted) {
        unawaited(closeRawSocket(rawSocket));
        throw const SocketException('Request aborted');
      }
      if (rawSocket.remoteAddress.address != pinned.address) {
        unawaited(closeRawSocket(rawSocket));
        throw const SocketException('Pinned address mismatch');
      }
      final localAddress = rawSocket.address;
      final localPort = rawSocket.port;
      final remoteAddress = rawSocket.remoteAddress;
      final remotePort = rawSocket.remotePort;
      final secure = await performRawTlsHandshake(rawSocket, uri.host, context);
      if (context.aborted) {
        unawaited(closeRawSocket(secure));
        unawaited(closeRawSocket(rawSocket));
        throw const SocketException('Request aborted');
      }
      final adapter = TlsSocketAdapter(
        secure,
        rawSocket,
        localAddress,
        localPort,
        remoteAddress,
        remotePort,
      );
      context.addCleanup(adapter.destroy);
      return ConnectionTask.fromSocket(Future<Socket>.value(adapter), () {
        rawTask.cancel();
        adapter.destroy();
      });
    }
    final task = await Socket.startConnect(pinned, uri.port);
    context.addCleanup(task.cancel);
    final socket = await task.socket;
    context.addCleanup(socket.destroy);
    if (context.aborted) {
      socket.destroy();
      throw const SocketException('Request aborted');
    }
    if (socket.remoteAddress.address != pinned.address) {
      socket.destroy();
      throw const SocketException('Pinned address mismatch');
    }
    return ConnectionTask.fromSocket(Future<Socket>.value(socket), () {
      task.cancel();
      socket.destroy();
    });
  }

  static bool textual(HttpClientResponse response) {
    final type = response.headers['content-type']?.firstOrNull?.trim().toLowerCase() ?? '';
    return type.startsWith('text/') || type.contains('json') || type.contains('xml');
  }

  // Inspect before protocol checks or sequential handoff. Replay complete
  // chunks, including any tail beyond the classification budget.
  static Future<({Stream<List<int>> body, String? block})> inspectRange(
    HttpClientResponse response, RequestContext context, Duration timeout,
    Map<String, String> evidence,
    void Function(int, Map<String, String>, String)? observe,
  ) async {
    final status = response.statusCode;
    var block = streamRuleBlockCode(evidence, '', statusCode: status);
    if (!textual(response) || block != null) return (body: response, block: block);
    const limit = 65536;
    final chunks = StreamIterator(response.timeout(timeout));
    context.addCleanup(() => unawaited(chunks.cancel()));
    final prefix = BytesBuilder(copy: false);
    var more = true;
    var nextScan = 1;
    var scanned = 0;
    List<int>? tail;
    void classify() {
      final text = StreamFetchResponse.decodeText(
          prefix.toBytes(), response.headers['content-type']?.firstOrNull, partial: true);
      scanned = prefix.length;
      block = streamRuleBlockCode(evidence, text, statusCode: status);
      if (block != null) observe?.call(status, evidence, text);
    }

    while (prefix.length < limit && (more = await chunks.moveNext())) {
      if (context.cancelled || context.aborted) throw const Cancelled();
      final chunk = chunks.current;
      final remaining = limit - prefix.length;
      if (chunk.length > remaining) {
        prefix.add(chunk.sublist(0, remaining));
        tail = chunk.sublist(remaining);
      } else {
        prefix.add(chunk);
      }
      // Do not wait for EOF on a page that already shows a challenge.
      // Geometric checkpoints bound repeated parsing of fragmented text.
      if (prefix.length >= nextScan) {
        classify();
        if (block != null) break;
        nextScan = prefix.length * 2;
      }
    }
    if (scanned != prefix.length) classify();
    final bytes = prefix.takeBytes();
    Stream<List<int>> replay() async* {
      if (bytes.isNotEmpty) yield bytes;
      if (tail != null) yield tail;
      if (more) {
        while (await chunks.moveNext()) {
          yield chunks.current;
        }
      }
    }
    return (body: replay(), block: block);
  }

  static Future<String> readEvidence(HttpClientResponse response,
      RequestContext context, Duration timeout) async {
    const limit = 65536;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(timeout)) {
      if (context.cancelled || context.aborted) throw const Cancelled();
      bytes.add(chunk.take(limit - bytes.length).toList());
      if (bytes.length >= limit) break;
    }
    return StreamFetchResponse.decodeText(
        bytes.takeBytes(), response.headers['content-type']?.firstOrNull, partial: true);
  }

  Future<HopResult> sendHop({
    Future<void Function(int, Map<String,String>, String)> Function(HttpClientRequest)? inject,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required List<int>? body,
    required int maxBytes,
    required RequestContext context,
    required HopTarget target,
    required Duration requestTimeout,
    required RangeRequest? range,
    required bool allowShorterRange,
    bool hostPolicyIsRuleRequest = false,
  }) async {
    var reusable = false;
    final client = createHopClient(
      uri: uri,
      headers: headers,
      target: target,
      context: context,
      requestTimeout: requestTimeout,
      autoUncompress: range == null,
    );
    try {
      final request = await client.openUrl(method, uri);
      request.followRedirects = false;

      for (final entry in headers.entries) {
        request.headers.set(entry.key, entry.value);
      }
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range.headerValue);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      }
      final observe = await inject?.call(request);
      if (body != null) {
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close();
      final status = response.statusCode;
      final evidence = {
        for (final key in ['cf-mitigated','x-challenge'])
          if (response.headers[key] case final values?) key: values.join(','),
      };
      observe?.call(status, evidence, '');
      if (redirectStatuses.contains(status)) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.listen(null).cancel();
        return HopResult.redirect(status, location);
      }
      if (status < 200 || status >= 300) {
        // Only the classification leaves the hop. Bound decompressed error
        // evidence independently of the normal page/playlist allowance.
        var body = '';
        if (textual(response)) {
          body = await readEvidence(response, context, requestTimeout);
          observe?.call(status, evidence, body);
        } else {
          await response.listen(null).cancel();
        }
        return HopResult.failure(status, streamRuleBlockCode(evidence, body, statusCode: status));
      }
      Stream<List<int>> bodyStream = response;
      if (range != null) {
        final sample = await inspectRange(response, context, requestTimeout, evidence, observe);
        bodyStream = sample.body;
        if (sample.block != null) {
          await bodyStream.listen(null).cancel();
          return HopResult.failure(status, sample.block);
        }
      }
      ParsedContentRange? parsedRange;
      int? expectedRangeLength;
      if (range != null) {
        if (status != 206) {
          await bodyStream.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        final encoding = response.headers
            .value(HttpHeaders.contentEncodingHeader)
            ?.trim()
            .toLowerCase();
        if (encoding != null && encoding.isNotEmpty && encoding != 'identity') {
          await bodyStream.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        parsedRange = parseContentRange(
          response.headers.value('content-range'),
        );
        if (parsedRange == null ||
            parsedRange.start != range.start ||
            parsedRange.end > range.end ||
            (!allowShorterRange && parsedRange.end != range.end)) {
          await bodyStream.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        expectedRangeLength = parsedRange.end - parsedRange.start + 1;
        final rangeDeclared = response.contentLength;
        if (rangeDeclared >= 0 && rangeDeclared != expectedRangeLength) {
          await bodyStream.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
      }
      final declared = response.contentLength;
      if (range == null && declared >= 0 && declared > maxBytes) {
        await bodyStream.listen(null).cancel();
        throw const TransportFailure(StreamFetchStatus.responseTooLarge);
      }
      final bytes = await _collectBytes(
        bodyStream,
        expectedRangeLength ?? maxBytes,
        context,
        requestTimeout,
      );
      if (range != null && bytes.length != expectedRangeLength) {
        throw const TransportFailure(StreamFetchStatus.protocolError);
      }
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name.toLowerCase()] = values.join(', ');
      });
      // Use the same bounded response and charset decoder as the rule client.
      if (observe != null && range == null && (textual(response) || hostPolicyIsRuleRequest)) {
        observe(status, responseHeaders, StreamFetchResponse(statusCode: status,
            headers: responseHeaders, bodyBytes: bytes, uri: uri).text);
      }
      reusable = true;
      return HopResult.success(
        status,
        responseHeaders,
        bytes,
        rangeStart: parsedRange?.start,
        rangeEnd: parsedRange?.end,
        totalBytes: parsedRange?.total,
      );
    } on ProxyUnavailable {
      rethrow;
    } on TransportFailure {
      rethrow;
    } on Cancelled {
      rethrow;
    } on TimeoutException {
      if (context.cancelled) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.timeout);
    } on HandshakeException {
      if (context.cancelled) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.tlsError);
    } on TlsException {
      if (context.cancelled) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.tlsError);
    } on SocketException {
      if (context.cancelled) throw const Cancelled();
      if (context.aborted) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.unreachable);
    } on HttpException {
      if (context.cancelled) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.protocolError);
    } on FormatException {
      if (context.cancelled) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.protocolError);
    } catch (_) {
      if (context.cancelled) throw const Cancelled();
      if (context.aborted) throw const Cancelled();
      throw const TransportFailure(StreamFetchStatus.protocolError);
    } finally {
      release(client, context, reusable: reusable);
    }
  }

  Future<Uint8List> _collectBytes(
    Stream<List<int>> response,
    int maxBytes,
    RequestContext context,
    Duration requestTimeout,
  ) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in response.timeout(requestTimeout)) {
      if (context.cancelled || context.aborted) throw const Cancelled();
      total += chunk.length;
      if (total > maxBytes) {
        throw const TransportFailure(StreamFetchStatus.responseTooLarge);
      }
      builder.add(chunk);
    }
    if (context.cancelled || context.aborted) throw const Cancelled();
    return builder.takeBytes();
  }
}
