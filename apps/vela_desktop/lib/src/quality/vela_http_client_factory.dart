import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'network_settings.dart';
import 'windows_proxy_resolver.dart';

/// Never contains an endpoint or credentials.
final class ProxyUnavailable implements IOException {
  const ProxyUnavailable();
}

/// Only a failure reaching the proxy itself can trip the breaker. TLS, CONNECT
/// responses and origin HTTP failures occur outside that decision.
abstract final class ProxyHealthGuard {
  static final _dead = <(String, int), DateTime>{};
  static int _revision = -1;
  static (String, int)? _lastEndpoint;

  static void _refresh() {
    final revision = VelaNetworkSettingsStore.instance.revision;
    if (_revision != revision) {
      _revision = revision;
      _dead.clear();
      _lastEndpoint = null;
    }
    final now = DateTime.now();
    _dead.removeWhere((_, until) => !now.isBefore(until));
  }

  static bool unavailable(Uri endpoint) {
    _refresh();
    return _dead.containsKey((endpoint.host, endpoint.port));
  }

  static bool get currentRouteUnavailable {
    _refresh();
    final settings = VelaNetworkSettingsStore.instance.value;
    return switch (settings.proxyMode) {
      VelaProxyMode.direct => false,
      VelaProxyMode.custom => unavailable(
        Uri.tryParse(settings.customProxyUrl) ?? Uri(),
      ),
      VelaProxyMode.system => _dead.containsKey(_lastEndpoint),
    };
  }

  static final _checks = <(String, int), Future<bool>>{};

  // A delayed CONNECT can mean a slow destination. Confirm silence with
  // a separate, credential-free, proxy-local OPTIONS request before tripping.
  static Future<bool> _silent(Uri endpoint) async {
    Socket? probe;
    try {
      probe = await Socket.connect(
        endpoint.host,
        endpoint.port,
        timeout: const Duration(milliseconds: 350),
      );
      probe.write(
        'OPTIONS * HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n',
      );
      await probe.first.timeout(const Duration(milliseconds: 350));
      return false;
    } on TimeoutException {
      return true;
    } catch (_) {
      return false;
    } finally {
      probe?.destroy();
    }
  }

  static Future<ConnectionTask<Socket>> tunnel(
    Uri endpoint,
    Uri uri, {
    InternetAddress? pinned,
  }) async {
    final task = await dial(endpoint);
    final revision = _revision;
    final key = (endpoint.host, endpoint.port);
    final ready = Completer<void>();
    Socket? active;
    var cancelled = false;
    void fail([Object? error]) {
      if (!ready.isCompleted) {
        ready.completeError(
          error ?? const HttpException('Proxy tunnel failed'),
        );
      }
    }

    Future<Socket> connect() async {
      final socket = active = await task.socket;
      if (cancelled) {
        socket.destroy();
        throw const SocketException('Cancelled');
      }
      final name = pinned?.address ?? uri.host;
      final target = name.contains(':')
          ? '[$name]:${uri.port}'
          : '$name:${uri.port}';
      final header = BytesBuilder(copy: false);
      late StreamSubscription<Uint8List> sub;
      sub = socket.listen(
        (bytes) {
          header.add(bytes);
          if (header.length > 16384) return fail();
          final text = latin1.decode(header.toBytes());
          if (!text.contains('\r\n\r\n')) return;
          sub.pause();
          if (!RegExp(r'^HTTP/1\.[01] 200(?: |\r)').hasMatch(text)) {
            return fail();
          }
          if (!ready.isCompleted) ready.complete();
        },
        onDone: () => fail(),
        onError: (Object _) => fail(),
      );
      Timer? timer;
      if (endpoint.scheme == 'http' &&
          (endpoint.host == 'localhost' ||
              (InternetAddress.tryParse(endpoint.host)?.isLoopback ?? false))) {
        timer = Timer(const Duration(milliseconds: 550), () async {
          if (ready.isCompleted || cancelled || header.isNotEmpty) return;
          final silent = await (_checks[key] ??= _silent(endpoint)
              .whenComplete(() {
                _checks.remove(key);
              }));
          if (silent &&
              !ready.isCompleted &&
              !cancelled &&
              header.isEmpty &&
              revision == _revision) {
            _dead[key] = DateTime.now().add(const Duration(seconds: 12));
            fail(const ProxyUnavailable());
          }
        });
      }
      try {
        socket.write('CONNECT $target HTTP/1.1\r\nHost: $target\r\n');
        if (endpoint.userInfo.isNotEmpty) {
          final basic = base64Encode(
            utf8.encode(Uri.decodeComponent(endpoint.userInfo)),
          );
          socket.write('proxy-authorization: Basic $basic\r\n');
        }
        socket.write('\r\n');
        await ready.future;
        final secure = await SecureSocket.secure(socket, host: uri.host);
        active = secure;
        if (cancelled) {
          secure.destroy();
          throw const SocketException('Cancelled');
        }
        return secure;
      } catch (_) {
        socket.destroy();
        rethrow;
      } finally {
        timer?.cancel();
      }
    }

    return ConnectionTask.fromSocket(connect(), () {
      cancelled = true;
      task.cancel();
      if (active != null) {
        fail();
        active!.destroy();
      }
    });
  }

  static Future<ConnectionTask<Socket>> dial(Uri endpoint) async {
    if (unavailable(endpoint)) throw const ProxyUnavailable();
    final key = _lastEndpoint = (endpoint.host, endpoint.port);
    final revision = _revision;
    final local =
        endpoint.host == 'localhost' ||
        (InternetAddress.tryParse(endpoint.host)?.isLoopback ?? false);
    final task = await Socket.startConnect(endpoint.host, endpoint.port);
    var cancelled = false;
    Socket? active;
    void cancel() {
      cancelled = true;
      task.cancel();
      active?.destroy();
    }

    Future<Socket> connect() async {
      try {
        active = await task.socket.timeout(
          Duration(milliseconds: local ? 650 : 4000),
          onTimeout: () {
            task.cancel();
            throw const SocketException('Proxy connect timeout');
          },
        );
      } on SocketException {
        if (cancelled) rethrow;
        if (local && revision == _revision) {
          _dead[key] = DateTime.now().add(const Duration(seconds: 12));
        }
        throw const ProxyUnavailable();
      }
      if (cancelled) {
        active!.destroy();
        throw const SocketException('Cancelled');
      }
      if (revision == _revision) _dead.remove(key);
      if (endpoint.scheme == 'https') {
        return SecureSocket.secure(active!, host: endpoint.host);
      }
      return active!;
    }

    return ConnectionTask.fromSocket(connect(), cancel);
  }
}

/// New backend implementations (e.g. ECH) enter here. Owners keep separate
/// clients for private credentials, anonymous traffic and validated media.
abstract final class VelaHttpClientFactory {
  static http.Client create({
    WindowsProxyResolver? resolver,
    bool bypassLoopback = true,
    bool bangumi = false,
  }) => _RevisionClient(resolver ?? WindowsProxyResolver(), bypassLoopback, bangumi);

  /// Split DNS, arbitrary LAN names and login secrets in POST bodies make
  /// host or header sniffing insufficient. Keep private servers direct.
  static http.Client privateMedia() => IOClient(open(ResolvedProxy.direct));

  static HttpClient open(
    ResolvedProxy proxy, {
    Duration timeout = const Duration(seconds: 6),
    HttpClient Function()? backend,
  }) {
    if (proxy.hasError) throw const ProxyUnavailable();
    final client = (backend ?? HttpClient.new)();
    client.connectionTimeout = timeout;
    proxy.configureClient(client);
    if (backend != null) return client;
    client.idleTimeout = const Duration(seconds: 25);
    client.maxConnectionsPerHost = 6;
    final endpoint = proxy.proxyUri;
    if (endpoint != null) {
      // Own CONNECT explicitly so tunnels are pooled by destination, and the
      // local proxy handshake can be distinguished from origin TLS failures.
      client.findProxy = (uri) =>
          uri.scheme == 'https' ? 'DIRECT' : proxy.findProxyString(uri);
      client.connectionFactory = (uri, host, port) async {
        if (uri.scheme == 'https' && !proxy.shouldBypass(uri)) {
          return ProxyHealthGuard.tunnel(endpoint, uri);
        }
        if (host == null) {
          if (!proxy.shouldBypass(uri)) throw const ProxyUnavailable();
          return uri.scheme == 'https'
              ? SecureSocket.startConnect(uri.host, uri.port)
              : Socket.startConnect(uri.host, uri.port);
        }
        if (host != endpoint.host || port != endpoint.port) {
          throw const ProxyUnavailable();
        }
        return ProxyHealthGuard.dial(endpoint);
      };
    }
    return client;
  }
}

final class _RevisionClient extends http.BaseClient {
  _RevisionClient(this._resolver, this._bypassLoopback, this._bangumi);
  final bool _bangumi;
  final bool _bypassLoopback;
  final WindowsProxyResolver _resolver;
  HttpClient? _transport;
  Object? _key;
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final store = VelaNetworkSettingsStore.instance;
    final revision = store.revision;
    final host = request.url.host.toLowerCase();
    final local =
        _bypassLoopback &&
        (host == 'localhost' ||
            host == 'localhost.' ||
            (InternetAddress.tryParse(host)?.isLoopback ?? false));
    // Authenticated playback preflights use the shared factory too.
    final authenticated = request.headers.keys.any(
      (key) => const {
        'authorization',
        'x-emby-token',
        'x-mediabrowser-token',
      }.contains(key.toLowerCase()),
    );
    final proxy = local || authenticated
        ? ResolvedProxy.direct
        : await _resolver.resolveFromSettings();
    if (_closed) throw http.ClientException('Closed');
    if (!identical(store, VelaNetworkSettingsStore.instance) ||
        store.revision != revision ||
        _bangumi && (!store.canRequestBangumi || !store.value.allowsBangumiUri(request.url))) {
      throw http.RequestAbortedException(request.url);
    }
    if (_bangumi) request.followRedirects = false;
    final key = (revision, proxy.routeKey);
    if (key != _key) {
      final next = VelaHttpClientFactory.open(proxy);
      _transport?.close();
      _transport = next;
      _key = key;
    }
    return IOClient(_transport!).send(request);
  }

  @override
  void close() {
    _closed = true;
    _transport?.close(force: true);
  }
}
