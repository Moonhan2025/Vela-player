import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../../quality/network_settings.dart';
import '../../../../quality/windows_proxy_resolver.dart';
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
  const HopTarget._({this.pinned, this.resolvedProxy, this.proxyEndpoint});

  factory HopTarget.direct(InternetAddress pinned) =>
      HopTarget._(pinned: pinned);

  factory HopTarget.proxy(
    ResolvedProxy resolvedProxy,
    ProxyEndpoint endpoint, {
    InternetAddress? pinned,
  }) => HopTarget._(
    resolvedProxy: resolvedProxy,
    proxyEndpoint: endpoint,
    pinned: pinned,
  );

  final InternetAddress? pinned;
  final ResolvedProxy? resolvedProxy;
  final ProxyEndpoint? proxyEndpoint;
}

final class HopResult {
  const HopResult._({
    required this.redirect,
    required this.statusCode,
    this.location,
    this.headers,
    this.bodyBytes,
    this.rangeStart,
    this.rangeEnd,
    this.totalBytes,
  });

  factory HopResult.redirect(int statusCode, String? location) =>
      HopResult._(redirect: true, statusCode: statusCode, location: location);

  factory HopResult.failure(int statusCode) =>
      HopResult._(redirect: false, statusCode: statusCode);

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
  );

  final StreamAddressPolicy _addressPolicy;
  final Future<List<InternetAddress>> Function(String host)? _hostResolver;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  static const Duration _proxyCacheTtl = Duration(seconds: 4);
  Future<ResolvedProxy>? _proxyFuture;
  DateTime? _proxyResolvedAt;
  int _proxySettingsRevision = -1;

  Future<InternetAddress?> _resolveVerified(
    Uri uri,
    RequestContext context, {
    bool proxyRepository = false,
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
    // A TUN may synthesize both A and AAAA records. These are never dialled
    // or sent as CONNECT destinations. Require the IPv4 synthetic range and
    // reject mixed answers, ordinary ULA, and IPv6-only private answers.
    if (proxyRepository &&
        host.contains('.') &&
        !host.endsWith('.local') &&
        !host.endsWith('.localhost') &&
        !host.endsWith('.internal') &&
        addresses.any((a) => a.type == InternetAddressType.IPv4) &&
        addresses.every(
          (a) =>
              StreamAddressPolicy.isTunFakeIpAddress(a) &&
              (a.type == InternetAddressType.IPv4 ||
                  a.rawAddress.first == 0xfd),
        )) {
      return null;
    }
    for (final address in addresses) {
      if (proxyRepository
          ? !StreamAddressPolicy.isPublicAddress(address)
          : !_addressPolicy.allowsAddress(address)) {
        throw const TransportFailure(StreamFetchStatus.blockedAddress);
      }
    }
    for (final address in addresses) {
      if (address.type == InternetAddressType.IPv4) return address;
    }
    return addresses.first;
  }

  Future<HopTarget> resolveHopTarget(
    Uri uri,
    RequestContext context, {
    bool repository = false,
  }) async {
    final enabled = repository
        ? _addressPolicy.useRepositoryProxy
        : _addressPolicy.useSystemProxy;
    final resolved = enabled ? await _resolveProxy() : ResolvedProxy.direct;
    if (context.cancelled || context.aborted) throw const Cancelled();
    final endpoint = _proxyForUri(resolved, uri);
    if (endpoint != null) {
      // Pin public DNS answers even on CONNECT. Only a synthetic TUN
      // response requires name resolution by the configured proxy.
      final pinned = repository
          ? await _resolveVerified(uri, context, proxyRepository: true)
          : null;
      return HopTarget.proxy(resolved, endpoint, pinned: pinned);
    }
    final pinned = await _resolveVerified(uri, context);
    return HopTarget.direct(pinned!);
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
      return ResolvedProxy.direct;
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

  HttpClient createHopClient({
    required HopTarget target,
    required RequestContext context,
    required Duration requestTimeout,
    required bool autoUncompress,
  }) {
    final proxy = target.proxyEndpoint;
    final resolvedProxy = target.resolvedProxy;
    if (target.pinned != null) {
      return _createPinnedClient(
        pinned: target.pinned!,
        proxy: proxy,
        resolvedProxy: resolvedProxy,
        context: context,
        requestTimeout: requestTimeout,
        autoUncompress: autoUncompress,
      );
    }
    return _createProxyClient(
      resolvedProxy: resolvedProxy!,
      endpoint: proxy!,
      context: context,
      requestTimeout: requestTimeout,
      autoUncompress: autoUncompress,
    );
  }

  HttpClient _createProxyClient({
    required ResolvedProxy resolvedProxy,
    required ProxyEndpoint endpoint,
    required RequestContext context,
    required Duration requestTimeout,
    required bool autoUncompress,
  }) {
    final client = HttpClient()
      ..autoUncompress = autoUncompress
      ..connectionTimeout = requestTimeout
      ..idleTimeout = const Duration(seconds: 1);
    resolvedProxy.configureClient(client);
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      if (context.aborted) {
        throw const SocketException('Request aborted');
      }
      if (proxyHost == null || proxyPort == null) {
        throw const SocketException('Proxy endpoint required');
      }
      if (!_proxyHostMatches(proxyHost, endpoint.host) ||
          proxyPort != endpoint.port) {
        throw const SocketException('Unexpected proxy endpoint');
      }
      final task = resolvedProxy.proxyUri!.scheme == 'https'
          ? await SecureSocket.startConnect(proxyHost, proxyPort)
          : await Socket.startConnect(proxyHost, proxyPort);
      context.addCleanup(task.cancel);
      final socket = await task.socket;
      context.addCleanup(socket.destroy);
      if (context.aborted) {
        socket.destroy();
        throw const SocketException('Request aborted');
      }
      return ConnectionTask.fromSocket(Future<Socket>.value(socket), () {
        task.cancel();
        socket.destroy();
      });
    };
    return client;
  }

  static bool _proxyHostMatches(String actual, String expected) {
    String normalize(String value) {
      var host = value.trim().toLowerCase();
      if (host.startsWith('[') && host.endsWith(']')) {
        host = host.substring(1, host.length - 1);
      }
      return host;
    }

    return normalize(actual) == normalize(expected);
  }

  // CONNECT carries only the verified address. TLS and the HTTP Host header
  // still use the original authority. No repository headers enter CONNECT.
  Future<ConnectionTask<Socket>> _pinnedTunnel(
    Uri uri,
    ProxyEndpoint endpoint,
    ResolvedProxy proxy,
    InternetAddress pinned,
    RequestContext context,
  ) async {
    final task = proxy.proxyUri!.scheme == 'https'
        ? await SecureSocket.startConnect(endpoint.host, endpoint.port)
        : await Socket.startConnect(endpoint.host, endpoint.port);
    context.addCleanup(task.cancel);
    final socket = await task.socket;
    context.addCleanup(socket.destroy);
    if (context.aborted) throw const Cancelled();
    final host = pinned.type == InternetAddressType.IPv6
        ? '[${pinned.address}]'
        : pinned.address;
    final target = '$host:${uri.port}';
    final credentials = proxy.proxyUri!.userInfo;
    socket.write('CONNECT $target HTTP/1.1\r\nHost: $target\r\n');
    if (credentials.isNotEmpty) {
      final basic = base64Encode(utf8.encode(Uri.decodeComponent(credentials)));
      socket.write('Proxy-Authorization: Basic $basic\r\n');
    }
    socket.write('\r\n');
    final ready = Completer<void>();
    final header = BytesBuilder(copy: false);
    void fail() {
      if (!ready.isCompleted) {
        ready.completeError(const SocketException('Proxy tunnel failed'));
      }
    }

    late StreamSubscription<Uint8List> subscription;
    subscription = socket.listen(
      (bytes) {
        header.add(bytes);
        if (header.length > 16384) return fail();
        final text = latin1.decode(header.toBytes());
        if (!text.contains('\r\n\r\n')) return;
        subscription.pause();
        if (!RegExp(r'^HTTP/1\.[01] 200(?: |\r)').hasMatch(text)) return fail();
        if (!ready.isCompleted) ready.complete();
      },
      onDone: fail,
      onError: (Object _) => fail(),
    );
    context.addCleanup(fail);
    await ready.future;
    final secure = await SecureSocket.secure(socket, host: uri.host);
    context.addCleanup(secure.destroy);
    if (context.aborted) throw const Cancelled();
    return ConnectionTask.fromSocket(
      Future<Socket>.value(secure),
      secure.destroy,
    );
  }

  HttpClient _createPinnedClient({
    required InternetAddress pinned,
    required ProxyEndpoint? proxy,
    required ResolvedProxy? resolvedProxy,
    required RequestContext context,
    required Duration requestTimeout,
    required bool autoUncompress,
  }) {
    final client = HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..autoUncompress = autoUncompress
      ..connectionTimeout = requestTimeout
      ..idleTimeout = const Duration(seconds: 1);
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      if (proxyHost != null || proxyPort != null) {
        throw const SocketException('Proxy is disabled');
      }
      if (context.aborted) {
        throw const SocketException('Request aborted');
      }
      if (proxy != null && resolvedProxy != null) {
        return _pinnedTunnel(uri, proxy, resolvedProxy, pinned, context);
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
        final secure = await performRawTlsHandshake(
          rawSocket,
          uri.host,
          context,
        );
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
    };
    return client;
  }

  Future<HopResult> sendHop({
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
  }) async {
    final client = createHopClient(
      target: target,
      context: context,
      requestTimeout: requestTimeout,
      autoUncompress: range == null,
    );
    context.attach(client);
    try {
      final request = await client.openUrl(method, uri);
      request.followRedirects = false;
      request.persistentConnection = false;
      for (final entry in headers.entries) {
        request.headers.set(entry.key, entry.value);
      }
      if (range != null) {
        request.headers.set(HttpHeaders.rangeHeader, range.headerValue);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      }
      if (body != null) {
        request.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close();
      final status = response.statusCode;
      if (redirectStatuses.contains(status)) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.listen(null).cancel();
        return HopResult.redirect(status, location);
      }
      if (status < 200 || status >= 300) {
        await response.listen(null).cancel();
        return HopResult.failure(status);
      }
      ParsedContentRange? parsedRange;
      int? expectedRangeLength;
      if (range != null) {
        if (status != 206) {
          await response.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        final encoding = response.headers
            .value(HttpHeaders.contentEncodingHeader)
            ?.trim()
            .toLowerCase();
        if (encoding != null && encoding.isNotEmpty && encoding != 'identity') {
          await response.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        parsedRange = parseContentRange(
          response.headers.value('content-range'),
        );
        if (parsedRange == null ||
            parsedRange.start != range.start ||
            parsedRange.end > range.end ||
            (!allowShorterRange && parsedRange.end != range.end)) {
          await response.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
        expectedRangeLength = parsedRange.end - parsedRange.start + 1;
        final rangeDeclared = response.contentLength;
        if (rangeDeclared >= 0 && rangeDeclared != expectedRangeLength) {
          await response.listen(null).cancel();
          throw const TransportFailure(StreamFetchStatus.protocolError);
        }
      }
      final declared = response.contentLength;
      if (range == null && declared >= 0 && declared > maxBytes) {
        await response.listen(null).cancel();
        throw const TransportFailure(StreamFetchStatus.responseTooLarge);
      }
      final bytes = await _collectBytes(
        response,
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
      return HopResult.success(
        status,
        responseHeaders,
        bytes,
        rangeStart: parsedRange?.start,
        rangeEnd: parsedRange?.end,
        totalBytes: parsedRange?.total,
      );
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
      context.detach(client);
      client.close(force: true);
    }
  }

  Future<Uint8List> _collectBytes(
    HttpClientResponse response,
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
