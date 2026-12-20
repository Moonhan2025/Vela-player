import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../quality/network_settings.dart';
import '../../../quality/windows_proxy_resolver.dart';
import 'safe_redirect_guard.dart';

/// Production policy rejects loopback, private, link-local, multicast,
/// documentation and otherwise reserved addresses. The isolated loopback
/// policy exists only for offline tests and permits loopback only. Desktop
/// additionally permits exact TUN fake-ip ranges and the system proxy.
final class StreamAddressPolicy {
  const StreamAddressPolicy._(
    this._loopbackTest,
    this._allowInsecureHttp, {
    this._allowTunFakeIp = false,
    this._useSystemProxy = false,
  });

  const StreamAddressPolicy.production() : this._(false, false);

  const StreamAddressPolicy.desktop({
    bool allowTunFakeIp = true,
    bool useSystemProxy = true,
  }) : this._(
         false,
         false,
         allowTunFakeIp: allowTunFakeIp,
         useSystemProxy: useSystemProxy,
       );

  const StreamAddressPolicy.isolatedLoopbackForTesting({
    bool allowInsecureHttp = false,
  }) : this._(true, allowInsecureHttp);

  final bool _loopbackTest;
  final bool _allowInsecureHttp;
  final bool _allowTunFakeIp;
  final bool _useSystemProxy;

  bool get isLoopbackTest => _loopbackTest;
  bool get allowsInsecureHttp => _loopbackTest && _allowInsecureHttp;
  bool get allowTunFakeIp => _allowTunFakeIp;
  bool get useSystemProxy => _useSystemProxy;

  bool allowsAddress(InternetAddress address) {
    if (_loopbackTest) return isLoopbackAddress(address);
    if (isPublicAddress(address)) return true;
    return _allowTunFakeIp && isTunFakeIpAddress(address);
  }

  static bool isTunFakeIpAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final b = address.rawAddress;
      return b.length == 4 &&
          b[0] == 198 &&
          (b[1] == 18 || b[1] == 19);
    }
    if (address.type == InternetAddressType.IPv6) {
      final b = address.rawAddress;
      if (b.length != 16) return false;
      final mihomoDefault =
          b[0] == 0xfd &&
          b[1] == 0xfe &&
          b[2] == 0xdc &&
          b[3] == 0xba &&
          b[4] == 0x98 &&
          b[5] == 0x76;
      if (mihomoDefault) return true;
      return b[0] == 0xfc && (b[1] & 0xc0) == 0x00;
    }
    return false;
  }

  static bool isLoopbackAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final bytes = address.rawAddress;
      return bytes.length == 4 && bytes[0] == 127;
    }
    if (address.type == InternetAddressType.IPv6) {
      final bytes = address.rawAddress;
      if (bytes.length != 16) return false;
      for (var i = 0; i < 15; i++) {
        if (bytes[i] != 0) return false;
      }
      return bytes[15] == 1;
    }
    return false;
  }

  static bool isPublicAddress(InternetAddress address) {
    if (address.type == InternetAddressType.IPv4) {
      final b = address.rawAddress;
      if (b.length != 4) return false;
      if (b[0] == 0) return false;
      if (b[0] == 10) return false;
      if (b[0] == 127) return false;
      if (b[0] == 169 && b[1] == 254) return false;
      if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return false;
      if (b[0] == 192 && b[1] == 168) return false;
      if (b[0] == 100 && b[1] >= 64 && b[1] <= 127) return false;
      if (b[0] == 192 && b[1] == 0 && b[2] == 0) return false;
      if (b[0] == 192 && b[1] == 0 && b[2] == 2) return false;
      if (b[0] == 192 && b[1] == 88 && b[2] == 99) return false;
      if (b[0] == 198 && (b[1] == 18 || b[1] == 19)) return false;
      if (b[0] == 198 && b[1] == 51 && b[2] == 100) return false;
      if (b[0] == 203 && b[1] == 0 && b[2] == 113) return false;
      if (b[0] >= 224) return false;
      return true;
    }
    if (address.type == InternetAddressType.IPv6) {
      final b = address.rawAddress;
      if (b.length != 16) return false;
      // Only global unicast 2000::/3; reject unspecified, loopback, mapped,
      // unique-local, link-local, site-local, multicast and reserved ranges.
      if ((b[0] & 0xe0) != 0x20) return false;
      // Documentation, Teredo and 6to4 ranges are reserved/deprecated.
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8) {
        return false;
      }
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00) {
        return false;
      }
      if (b[0] == 0x20 && b[1] == 0x02) return false;
      if (b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x02) {
        return false;
      }
      if (b[0] == 0x20 &&
          b[1] == 0x01 &&
          b[2] == 0x00 &&
          ((b[3] & 0xf0) == 0x10 || (b[3] & 0xf0) == 0x20)) {
        return false;
      }
      return true;
    }
    return false;
  }
}

enum StreamFetchStatus {
  ok('请求成功'),
  invalidRequest('请求参数不合法'),
  hostNotAllowed('域名不在允许列表中'),
  schemeNotAllowed('仅支持 HTTPS 请求'),
  portNotAllowed('仅支持 443 端口'),
  blockedAddress('目标地址属于受限网络'),
  blockedRedirect('重定向目标不安全'),
  tooManyRedirects('重定向次数超过限制'),
  redirectLoop('检测到重定向循环'),
  blockedHeader('请求头不合法'),
  blockedPostTemplate('请求模板不合法'),
  responseTooLarge('响应内容超过大小限制'),
  timeout('请求超时'),
  cancelled('请求已取消'),
  closed('传输通道已关闭'),
  httpError('服务器返回错误状态'),
  tlsError('安全连接失败'),
  unreachable('无法连接目标服务器'),
  protocolError('服务器响应异常');

  const StreamFetchStatus(this.safeMessage);
  final String safeMessage;
}

final class StreamRequestCancellation {
  final Completer<void> _cancelled = Completer<void>();
  final Set<void Function()> _listeners = <void Function()>{};

  bool get isCancelled => _cancelled.isCompleted;
  Future<void> get whenCancelled => _cancelled.future;

  void cancel() {
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void Function() _addListener(void Function() listener) {
    if (_cancelled.isCompleted) {
      listener();
      return () {};
    }
    _listeners.add(listener);
    return () => _listeners.remove(listener);
  }
}

final class StreamByteRange {
  const StreamByteRange({required this.start, required this.end});

  final int start;
  final int end;

  int get length => end - start + 1;
  bool get isValid => start >= 0 && end >= start;
}

final class StreamFetchResponse {
  const StreamFetchResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.uri,
    this.rangeStart,
    this.rangeEnd,
    this.totalBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final Uri uri;
  final int? rangeStart;
  final int? rangeEnd;
  final int? totalBytes;

  String get text => utf8.decode(bodyBytes, allowMalformed: true);

  @override
  String toString() =>
      'StreamFetchResponse(statusCode: $statusCode, bytes: ${bodyBytes.length})';
}

final class StreamRangeOpenResponse {
  const StreamRangeOpenResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
    required this.rangeStart,
    required this.rangeEnd,
    required this.totalBytes,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Stream<List<int>> body;
  final int rangeStart;
  final int rangeEnd;
  final int totalBytes;
}

final class StreamRangeOpenResult {
  const StreamRangeOpenResult._({
    required this.status,
    this.response,
    this.redirects = 0,
    this.statusCode,
  });

  final StreamFetchStatus status;
  final StreamRangeOpenResponse? response;
  final int redirects;
  final int? statusCode;

  bool get ok => status == StreamFetchStatus.ok;
  String get safeMessage => status.safeMessage;
}

final class StreamFetchResult {
  const StreamFetchResult._({
    required this.status,
    this.response,
    this.redirects = 0,
    this.statusCode,
  });

  const StreamFetchResult.failure(
    StreamFetchStatus status, {
    int? statusCode,
    int redirects = 0,
  }) : this._(status: status, statusCode: statusCode, redirects: redirects);

  final StreamFetchStatus status;
  final StreamFetchResponse? response;
  final int redirects;
  final int? statusCode;

  bool get ok => status == StreamFetchStatus.ok;
  String get safeMessage => status.safeMessage;

  @override
  String toString() =>
      'StreamFetchResult(status: ${status.name}, redirects: $redirects)';
}

final class _TransportFailure implements Exception {
  const _TransportFailure(this.status);
  final StreamFetchStatus status;
}

final class _Cancelled implements Exception {
  const _Cancelled();
}

Future<void> _closeRawSocket(RawSocket socket) async {
  try {
    await socket.close();
  } catch (_) {
    // Best-effort close.
  }
}

Future<RawSecureSocket> _performRawTlsHandshake(
  RawSocket socket,
  String host,
  _RequestContext context,
) {
  final completer = Completer<RawSecureSocket>();
  if (context.aborted) {
    unawaited(_closeRawSocket(socket));
    completer.completeError(const _Cancelled());
    return completer.future;
  }
  unawaited(
    context.whenAborted.then((_) {
      if (!completer.isCompleted) completer.completeError(const _Cancelled());
      try {
        socket.shutdown(SocketDirection.both);
      } catch (_) {
        // Best-effort shutdown.
      }
      unawaited(_closeRawSocket(socket));
    }),
  );
  unawaited(
    RawSecureSocket.secure(socket, host: host).then<void>(
      (secure) {
        if (completer.isCompleted) {
          unawaited(_closeRawSocket(secure));
        } else {
          completer.complete(secure);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      },
    ),
  );
  return completer.future;
}

final class _TlsSocketAdapter extends Stream<Uint8List> implements Socket {
  _TlsSocketAdapter(
    this._secure,
    this._raw,
    this._localAddress,
    this._localPort,
    this._remoteAddress,
    this._remotePort,
  ) {
    _subscription = _secure.listen(
      (event) {
        if (event == RawSocketEvent.read) {
          _drain();
        } else if (event == RawSocketEvent.write) {
          _flushPending();
        } else if (event == RawSocketEvent.readClosed) {
          _drain();
          _finish();
        } else {
          _finish();
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_controller.isClosed) _controller.addError(error, stackTrace);
        _finish();
      },
      onDone: _finish,
      cancelOnError: false,
    );
  }

  final RawSecureSocket _secure;
  final RawSocket _raw;
  final InternetAddress _localAddress;
  final int _localPort;
  final InternetAddress _remoteAddress;
  final int _remotePort;
  late final StreamSubscription<RawSocketEvent> _subscription;
  final StreamController<Uint8List> _controller = StreamController<Uint8List>();
  final Completer<void> _done = Completer<void>();
  final List<int> _pending = <int>[];
  int _pendingOffset = 0;
  Encoding _encoding = utf8;
  bool _sinkClosed = false;
  bool _destroyed = false;

  void _drain() {
    while (!_controller.isClosed) {
      final data = _secure.read();
      if (data == null || data.isEmpty) return;
      _controller.add(data);
    }
  }

  void _flushPending() {
    while (_pendingOffset < _pending.length) {
      final written = _secure.write(
        _pending,
        _pendingOffset,
        _pending.length - _pendingOffset,
      );
      if (written <= 0) {
        _secure.writeEventsEnabled = true;
        return;
      }
      _pendingOffset += written;
    }
    _pending.clear();
    _pendingOffset = 0;
  }

  void _finish() {
    if (!_controller.isClosed) unawaited(_controller.close());
    if (!_done.isCompleted) _done.complete();
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _controller.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  bool get isBroadcast => false;

  @override
  Encoding get encoding => _encoding;

  @override
  set encoding(Encoding value) => _encoding = value;

  @override
  InternetAddress get address => _localAddress;

  @override
  InternetAddress get remoteAddress => _remoteAddress;

  @override
  int get port => _localPort;

  @override
  int get remotePort => _remotePort;

  @override
  void add(List<int> data) {
    if (_sinkClosed || _destroyed) return;
    _pending.addAll(data);
    _flushPending();
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (!_controller.isClosed) _controller.addError(error, stackTrace);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      add(chunk);
    }
  }

  @override
  Future<void> flush() async {
    _flushPending();
  }

  @override
  Future<void> close() async {
    if (_sinkClosed || _destroyed) return;
    _sinkClosed = true;
    _flushPending();
    try {
      _secure.shutdown(SocketDirection.send);
    } catch (_) {
      // Best-effort half close.
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  void write(Object? object) => add(_encoding.encode(object.toString()));

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    var first = true;
    for (final object in objects) {
      if (!first) add(_encoding.encode(separator));
      first = false;
      write(object);
    }
  }

  @override
  void writeln([Object? object = '']) {
    write(object);
    write('\n');
  }

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  bool setOption(SocketOption option, bool enabled) {
    try {
      return _secure.setOption(option, enabled);
    } catch (_) {
      return false;
    }
  }

  @override
  Uint8List getRawOption(RawSocketOption option) => _secure.getRawOption(option);

  @override
  void setRawOption(RawSocketOption option) {
    try {
      _secure.setRawOption(option);
    } catch (_) {
      // Option unsupported.
    }
  }

  @override
  void destroy() {
    if (_destroyed) return;
    _destroyed = true;
    try {
      _secure.shutdown(SocketDirection.both);
    } catch (_) {
      // Best-effort shutdown.
    }
    try {
      _raw.shutdown(SocketDirection.both);
    } catch (_) {
      // Best-effort shutdown.
    }
    unawaited(_closeRawSocket(_secure));
    unawaited(_closeRawSocket(_raw));
    final subscription = _subscription;
    unawaited(subscription.cancel());
    _finish();
  }
}

final class _RangeRequest {
  const _RangeRequest(this.start, this.end);
  final int start;
  final int end;
  int get length => end - start + 1;
  String get headerValue => 'bytes=$start-$end';
}

final class _ParsedContentRange {
  const _ParsedContentRange(this.start, this.end, this.total);
  final int start;
  final int end;
  final int total;
}

_ParsedContentRange? _parseContentRange(String? value) {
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
  return _ParsedContentRange(start, end, total);
}

final class _RequestContext {
  _RequestContext(this.token) {
    if (token?.isCancelled ?? false) {
      _aborted.complete();
    } else {
      _removeListener = token?._addListener(abort);
    }
  }

  final StreamRequestCancellation? token;
  final Completer<void> _aborted = Completer<void>();
  void Function()? _removeListener;
  HttpClient? _client;
  final List<void Function()> _cleanups = <void Function()>[];

  bool get cancelled => token?.isCancelled ?? false;
  bool get aborted => _aborted.isCompleted;
  Future<void> get whenAborted => _aborted.future;

  void addCleanup(void Function() cleanup) {
    if (aborted) {
      cleanup();
      return;
    }
    _cleanups.add(cleanup);
  }

  void attach(HttpClient client) {
    if (aborted) {
      client.close(force: true);
      return;
    }
    _client = client;
  }

  void detach(HttpClient client) {
    if (identical(_client, client)) _client = null;
  }

  void _runCleanups() {
    if (_cleanups.isEmpty) return;
    final cleanups = _cleanups.toList();
    _cleanups.clear();
    for (final cleanup in cleanups) {
      try {
        cleanup();
      } catch (_) {
        // Best-effort resource cleanup.
      }
    }
  }

  void abort() {
    if (!_aborted.isCompleted) _aborted.complete();
    _runCleanups();
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  void dispose() {
    final remove = _removeListener;
    _removeListener = null;
    remove?.call();
    _runCleanups();
    final client = _client;
    _client = null;
    client?.close(force: true);
  }
}

final class _RequestRateLimiter {
  _RequestRateLimiter(this.maxConcurrent, this.minimumInterval);

  final int maxConcurrent;
  final Duration minimumInterval;
  int _active = 0;
  DateTime _nextStart = DateTime.fromMillisecondsSinceEpoch(0);
  final List<Completer<void>> _waiters = <Completer<void>>[];
  bool _closed = false;

  void close() {
    _closed = true;
    final waiters = _waiters.toList();
    _waiters.clear();
    for (final waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<bool> acquire(_RequestContext context) async {
    while (true) {
      if (_closed || context.aborted || context.cancelled) return false;
      if (_active < maxConcurrent) {
        final now = DateTime.now();
        if (!now.isBefore(_nextStart)) {
          _active++;
          if (minimumInterval > Duration.zero) {
            _nextStart = now.add(minimumInterval);
          }
          return true;
        }
        final wait = _nextStart.difference(now);
        if (!await _waitDelay(wait, context)) return false;
        continue;
      }
      final waiter = Completer<void>();
      _waiters.add(waiter);
      await _waitFuture(waiter.future, context);
      _waiters.remove(waiter);
      if (_closed || context.aborted || context.cancelled) return false;
    }
  }

  void release() {
    if (_active > 0) _active--;
    if (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<bool> _waitDelay(Duration delay, _RequestContext context) async {
    if (delay <= Duration.zero) return true;
    final timer = Completer<void>();
    final handle = Timer(delay, () {
      if (!timer.isCompleted) timer.complete();
    });
    final result = await Future.any<bool>([
      timer.future.then((_) => true),
      context.whenAborted.then((_) => false),
    ]);
    handle.cancel();
    return result;
  }

  Future<bool> _waitFuture(Future<void> future, _RequestContext context) {
    return Future.any<bool>([
      future.then((_) => true),
      context.whenAborted.then((_) => false),
    ]);
  }
}

final class _ProxyEndpoint {
  const _ProxyEndpoint(this.host, this.port);

  final String host;
  final int port;
}

final class _HopTarget {
  const _HopTarget._({
    this.pinned,
    this.resolvedProxy,
    this.proxyEndpoint,
  });

  factory _HopTarget.direct(InternetAddress pinned) =>
      _HopTarget._(pinned: pinned);

  factory _HopTarget.proxy(
    ResolvedProxy resolvedProxy,
    _ProxyEndpoint endpoint,
  ) => _HopTarget._(
    resolvedProxy: resolvedProxy,
    proxyEndpoint: endpoint,
  );

  final InternetAddress? pinned;
  final ResolvedProxy? resolvedProxy;
  final _ProxyEndpoint? proxyEndpoint;
}

final class _HopResult {
  const _HopResult._({
    required this.redirect,
    required this.statusCode,
    this.location,
    this.headers,
    this.bodyBytes,
    this.rangeStart,
    this.rangeEnd,
    this.totalBytes,
  });

  factory _HopResult.redirect(int statusCode, String? location) => _HopResult._(
    redirect: true,
    statusCode: statusCode,
    location: location,
  );

  factory _HopResult.failure(int statusCode) =>
      _HopResult._(redirect: false, statusCode: statusCode);

  factory _HopResult.success(
    int statusCode,
    Map<String, String> headers,
    Uint8List bodyBytes, {
    int? rangeStart,
    int? rangeEnd,
    int? totalBytes,
  }) => _HopResult._(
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

final class _PendingVariant {
  const _PendingVariant({
    required this.bandwidth,
    this.averageBandwidth,
    this.resolution,
    this.codecs,
    this.frameRate,
    this.audioGroup,
    this.subtitleGroup,
  });

  final int bandwidth;
  final int? averageBandwidth;
  final String? resolution;
  final String? codecs;
  final double? frameRate;
  final String? audioGroup;
  final String? subtitleGroup;
}

/// How [StreamTransport] authorizes the hosts it contacts. The default only
/// contacts explicitly listed hosts. Media CDN deliveries opt into public
/// HTTPS media hosts while retaining address, port, redirect and header rules.
enum StreamTransportHostPolicy {
  explicitAllowlist,
  publicHttpsMediaOnly,
}

/// Restricted HTTPS transport for explicit user domain allowlists. It is not
/// a generic proxy and does not alter private-server playback or mpv.
final class StreamTransport {
  StreamTransport({
    required Set<String> allowedHosts,
    StreamAddressPolicy addressPolicy = const StreamAddressPolicy.production(),
    this.hostPolicy = StreamTransportHostPolicy.explicitAllowlist,
    this.timeout = const Duration(seconds: 10),
    this.maxResponseBytes = 8 * 1024 * 1024,
    int maxConcurrentRequests = 4,
    Duration minimumRequestInterval = const Duration(milliseconds: 100),
    Future<List<InternetAddress>> Function(String host)? resolveHostForTesting,
    this.resolveProxyForTesting,
  }) : _addressPolicy = addressPolicy,
       _allowedHosts = _normalizeAllowedHosts(allowedHosts, addressPolicy),
       _hostResolver = resolveHostForTesting,
       _rateLimiter = _RequestRateLimiter(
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

  final StreamAddressPolicy _addressPolicy;
  final StreamTransportHostPolicy hostPolicy;
  final Set<String> _allowedHosts;
  final Future<List<InternetAddress>> Function(String host)? _hostResolver;
  final Future<ResolvedProxy> Function()? resolveProxyForTesting;
  static const Duration _proxyCacheTtl = Duration(seconds: 4);
  Future<ResolvedProxy>? _proxyFuture;
  DateTime? _proxyResolvedAt;
  int _proxySettingsRevision = -1;
  final _RequestRateLimiter _rateLimiter;
  final Set<_RequestContext> _contexts = <_RequestContext>{};

  final Duration timeout;
  final int maxResponseBytes;
  bool _closed = false;

  StreamAddressPolicy get addressPolicy => _addressPolicy;

  static const int _maxRedirects = 2;
  static const int _maxPostBodyBytes = 256 * 1024;
  static const int _maxTemplateLength = 32 * 1024;
  static const Set<int> _redirectStatuses = {301, 302, 303, 307, 308};
  static const Set<String> _forbiddenHeaders = {
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'proxy-authorization',
    'proxy-connection',
    'range',
    'if-range',
    'content-range',
    'expect',
    'upgrade',
    'te',
    'trailer',
  };
  static final RegExp _headerName = RegExp(r'^[a-zA-Z0-9-]+$');
  static final RegExp _headerUnsafe = RegExp(r'[\x00-\x1f\x7f\\]');
  static final RegExp _hostLabel = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );

  Set<String> get allowedHosts => Set<String>.unmodifiable(_allowedHosts);

  static Set<String> _normalizeAllowedHosts(
    Set<String> hosts,
    StreamAddressPolicy policy,
  ) {
    final normalized = <String>{};
    for (final raw in hosts) {
      final host = raw.trim().toLowerCase();
      if (host.isEmpty || host.length > 253) {
        throw ArgumentError.value(raw, 'allowedHosts');
      }
      if (host.contains('/') ||
          host.contains('\\') ||
          host.contains('%') ||
          host.contains('@') ||
          host.contains(' ')) {
        throw ArgumentError.value(raw, 'allowedHosts');
      }
      final literal = InternetAddress.tryParse(host);
      if (literal != null) {
        if (!policy.isLoopbackTest || !StreamAddressPolicy.isLoopbackAddress(literal)) {
          throw ArgumentError.value(raw, 'allowedHosts');
        }
        normalized.add(host);
        continue;
      }
      if (host.contains(':')) {
        throw ArgumentError.value(raw, 'allowedHosts');
      }
      final labels = host.split('.');
      if (labels.any((label) => !_hostLabel.hasMatch(label))) {
        throw ArgumentError.value(raw, 'allowedHosts');
      }
      normalized.add(host);
    }
    return Set<String>.unmodifiable(normalized);
  }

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
    final contexts = _contexts.toList();
    for (final context in contexts) {
      context.abort();
    }
  }

  Future<StreamFetchResult> get(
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
      range: _RangeRequest(start, end),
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
    final range = _RangeRequest(start, end);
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
    final context = _RequestContext(cancellation);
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

    void teardown() {
      releaseRate();
      final sub = subscription;
      subscription = null;
      if (sub != null) unawaited(sub.cancel());
      final client = activeClient;
      activeClient = null;
      if (client != null) {
        context.detach(client);
        client.close(force: true);
      }
      _contexts.remove(context);
      context.dispose();
    }

    try {
      final execution = () async {
        var currentUri = uri;
        var redirects = 0;
        var crossed = false;
        if (!_headersValid(headers)) {
          throw const _TransportFailure(StreamFetchStatus.blockedHeader);
        }
        final initialHeaders = _sanitizeOutgoingHeaders(headers);
        final visited = <String>{};
        while (true) {
          if (context.cancelled) throw const _Cancelled();
          if (context.aborted) throw const _Cancelled();
          if (_closed) throw const _TransportFailure(StreamFetchStatus.closed);
          final activeHeaders = crossed
              ? _crossOriginHeaders(initialHeaders)
              : initialHeaders;
          try {
            _validateUri(currentUri, activeHeaders);
          } on _TransportFailure catch (error) {
            if (redirects > 0) {
              throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
            }
            throw _TransportFailure(error.status);
          }
          if (!visited.add(currentUri.toString())) {
            throw const _TransportFailure(StreamFetchStatus.redirectLoop);
          }
          _HopTarget target;
          try {
            target = await _resolveHopTarget(currentUri, context);
          } on _TransportFailure catch (error) {
            if (redirects > 0) {
              throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
            }
            throw _TransportFailure(error.status);
          }
          if (!await _rateLimiter.acquire(context)) {
            if (_closed) {
              throw const _TransportFailure(StreamFetchStatus.closed);
            }
            if (context.cancelled) throw const _Cancelled();
            throw const _TransportFailure(StreamFetchStatus.timeout);
          }
          rateHeld = true;
          final client = _createHopClient(
            target: target,
            context: context,
            requestTimeout: effectiveTimeout,
            autoUncompress: false,
          );
          activeClient = client;
          context.attach(client);
          try {
            final request = await client.openUrl('GET', currentUri);
            request.followRedirects = false;
            request.persistentConnection = false;
            for (final entry in activeHeaders.entries) {
              request.headers.set(entry.key, entry.value);
            }
            request.headers.set(HttpHeaders.rangeHeader, range.headerValue);
            request.headers.set(
              HttpHeaders.acceptEncodingHeader,
              'identity',
            );
            final response = await request.close();
            final status = response.statusCode;
            if (_redirectStatuses.contains(status)) {
              final location =
                  response.headers.value(HttpHeaders.locationHeader);
              await response.listen(null).cancel();
              context.detach(client);
              activeClient = null;
              client.close(force: true);
              releaseRate();
              if (redirects >= _maxRedirects) {
                throw const _TransportFailure(
                  StreamFetchStatus.tooManyRedirects,
                );
              }
              if (location == null || location.trim().isEmpty) {
                throw const _TransportFailure(StreamFetchStatus.protocolError);
              }
              final next = _resolveRedirect(currentUri, location);
              if (next.origin != currentUri.origin) crossed = true;
              currentUri = next;
              redirects++;
              continue;
            }
            if (status < 200 || status >= 300) {
              await response.listen(null).cancel();
              context.detach(client);
              activeClient = null;
              client.close(force: true);
              releaseRate();
              return StreamRangeOpenResult._(
                status: StreamFetchStatus.httpError,
                statusCode: status,
                redirects: redirects,
              );
            }
            if (status != 206) {
              await response.listen(null).cancel();
              throw const _TransportFailure(StreamFetchStatus.protocolError);
            }
            final encoding = response.headers
                .value(HttpHeaders.contentEncodingHeader)
                ?.trim()
                .toLowerCase();
            if (encoding != null &&
                encoding.isNotEmpty &&
                encoding != 'identity') {
              await response.listen(null).cancel();
              throw const _TransportFailure(StreamFetchStatus.protocolError);
            }
            final parsedRange = _parseContentRange(
              response.headers.value('content-range'),
            );
            if (parsedRange == null ||
                parsedRange.start != range.start ||
                parsedRange.end != range.end) {
              await response.listen(null).cancel();
              throw const _TransportFailure(StreamFetchStatus.protocolError);
            }
            final declared = response.contentLength;
            if (declared >= 0 && declared != range.length) {
              await response.listen(null).cancel();
              throw const _TransportFailure(StreamFetchStatus.protocolError);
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
              teardown();
            }

            final sub = response.timeout(effectiveTimeout).listen(
              (chunk) {
                if (context.cancelled || context.aborted) {
                  finish(error: const _Cancelled());
                  return;
                }
                received += chunk.length;
                if (received > range.length) {
                  finish(
                    error: const _TransportFailure(
                      StreamFetchStatus.responseTooLarge,
                    ),
                  );
                  return;
                }
                if (!bodyController.isClosed) bodyController.add(chunk);
              },
              onError: (Object error, StackTrace stackTrace) {
                finish(
                  error: context.cancelled ? const _Cancelled() : error,
                  stackTrace: stackTrace,
                );
              },
              onDone: () {
                if (context.cancelled || context.aborted) {
                  finish(error: const _Cancelled());
                  return;
                }
                if (received != range.length) {
                  finish(
                    error: const _TransportFailure(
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
            bodyController.onCancel = teardown;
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
              context.detach(client);
              activeClient = null;
            }
            client.close(force: true);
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
    } on _Cancelled {
      return const StreamRangeOpenResult._(
        status: StreamFetchStatus.cancelled,
      );
    } on _TransportFailure catch (error) {
      return StreamRangeOpenResult._(
        status: context.cancelled
            ? StreamFetchStatus.cancelled
            : error.status,
      );
    } catch (_) {
      if (context.cancelled) {
        return const StreamRangeOpenResult._(
          status: StreamFetchStatus.cancelled,
        );
      }
      if (context.aborted) {
        return const StreamRangeOpenResult._(
          status: StreamFetchStatus.timeout,
        );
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
      rendered = _renderTemplate(bodyTemplate, variables, contentType);
    } on _TransportFailure catch (error) {
      return StreamFetchResult.failure(error.status);
    }
    final postHeaders = <String, String>{};
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type') continue;
      postHeaders[entry.key] = entry.value;
    }
    postHeaders['Content-Type'] = contentType;
    return _dispatch(
      method: 'POST',
      initialUri: uri,
      headers: postHeaders,
      body: utf8.encode(rendered),
      maxBytes: maxBytes ?? maxResponseBytes,
      cancellation: cancellation,
    );
  }

  String _renderTemplate(
    String template,
    Map<String, String> variables,
    String contentType,
  ) {
    if (template.isEmpty || template.length > _maxTemplateLength) {
      throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    if (RegExp(r'[\x00-\x09\x0b-\x1f\x7f]').hasMatch(template) ||
        _headerUnsafe.hasMatch(contentType)) {
      throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    final lower = contentType.toLowerCase();
    final isJson = lower.startsWith('application/json');
    final isForm = lower.startsWith('application/x-www-form-urlencoded');
    if (!isJson && !isForm) {
      throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    final namePattern = RegExp(r'^[A-Za-z][A-Za-z0-9_]*$');
    final buffer = StringBuffer();
    var index = 0;
    while (index < template.length) {
      final open = template.indexOf('{{', index);
      final strayClose = template.indexOf('}}', index);
      if (strayClose != -1 && (open == -1 || strayClose < open)) {
        throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
      }
      if (open == -1) {
        buffer.write(template.substring(index));
        break;
      }
      buffer.write(template.substring(index, open));
      final close = template.indexOf('}}', open + 2);
      if (close == -1) {
        throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
      }
      final name = template.substring(open + 2, close);
      if (!namePattern.hasMatch(name) || !variables.containsKey(name)) {
        throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
      }
      final value = variables[name]!;
      if (isJson) {
        final encoded = jsonEncode(value);
        buffer.write(encoded.substring(1, encoded.length - 1));
      } else {
        buffer.write(Uri.encodeComponent(value));
      }
      index = close + 2;
    }
    final rendered = buffer.toString();
    if (utf8.encode(rendered).length > _maxPostBodyBytes) {
      throw const _TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    return rendered;
  }

  Future<StreamFetchResult> _dispatch({
    required String method,
    required Uri initialUri,
    required Map<String, String> headers,
    required List<int>? body,
    required int maxBytes,
    required StreamRequestCancellation? cancellation,
    Duration? requestTimeout,
    _RangeRequest? range,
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
    final context = _RequestContext(cancellation);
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
      return await execution.timeout(
        effectiveTimeout,
        onTimeout: () {
          context.abort();
          return const StreamFetchResult.failure(StreamFetchStatus.timeout);
        },
      );
    } on _Cancelled {
      return const StreamFetchResult.failure(StreamFetchStatus.cancelled);
    } on _TransportFailure catch (error) {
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
    required _RequestContext context,
    required Duration requestTimeout,
    required _RangeRequest? range,
    required bool followRedirects,
    required bool allowShorterRange,
    required bool allowSensitiveQuery,
  }) async {
    var currentUri = initialUri;
    var redirects = 0;
    var crossed = false;
    if (!_headersValid(headers)) {
      throw const _TransportFailure(StreamFetchStatus.blockedHeader);
    }
    final initialHeaders = _sanitizeOutgoingHeaders(headers);
    final visited = <String>{};
    while (true) {
      if (context.cancelled) throw const _Cancelled();
      if (context.aborted) throw const _Cancelled();
      if (_closed) throw const _TransportFailure(StreamFetchStatus.closed);
      final activeHeaders =
          crossed ? _crossOriginHeaders(initialHeaders) : initialHeaders;
      try {
        _validateUri(currentUri, activeHeaders, allowSensitiveQuery: allowSensitiveQuery);
      } on _TransportFailure catch (error) {
        if (redirects > 0) {
          throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
        }
        throw _TransportFailure(error.status);
      }
      if (!visited.add(currentUri.toString())) {
        throw const _TransportFailure(StreamFetchStatus.redirectLoop);
      }
      final _HopTarget target;
      try {
        target = await _resolveHopTarget(currentUri, context);
      } on _TransportFailure catch (error) {
        if (redirects > 0) {
          throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
        }
        throw _TransportFailure(error.status);
      }
      if (context.cancelled || context.aborted) throw const _Cancelled();
      if (!await _rateLimiter.acquire(context)) {
        if (_closed) throw const _TransportFailure(StreamFetchStatus.closed);
        if (context.cancelled) throw const _Cancelled();
        throw const _TransportFailure(StreamFetchStatus.timeout);
      }
      try {
        final hop = await _sendHop(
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
            throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
          }
          if (method != 'GET') {
            final sameOriginPreserving =
                (hop.statusCode == 307 || hop.statusCode == 308) &&
                _sameOriginForRedirect(hop.location, currentUri);
            if (!sameOriginPreserving) {
              throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
            }
          }
          if (redirects >= _maxRedirects) {
            throw const _TransportFailure(StreamFetchStatus.tooManyRedirects);
          }
          final location = hop.location;
          if (location == null || location.trim().isEmpty) {
            throw const _TransportFailure(StreamFetchStatus.protocolError);
          }
          final next = _resolveRedirect(currentUri, location);
          if (method != 'GET' && next.origin != currentUri.origin) {
            throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
          }
          if (next.origin != currentUri.origin) crossed = true;
          currentUri = next;
          redirects++;
          continue;
        }
        final statusCode = hop.statusCode;
        if (statusCode >= 200 && statusCode < 300) {
          return StreamFetchResult._(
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
          statusCode: statusCode,
          redirects: redirects,
        );
      } finally {
        _rateLimiter.release();
      }
    }
  }

  bool _sameOriginForRedirect(String? location, Uri currentUri) {
    if (location == null || location.trim().isEmpty) return false;
    try {
      final next = currentUri.resolve(location.trim());
      return next.scheme == currentUri.scheme &&
          next.host.toLowerCase() == currentUri.host.toLowerCase() &&
          next.port == currentUri.port &&
          next.userInfo.isEmpty &&
          !next.hasFragment;
    } catch (_) {
      return false;
    }
  }

  Uri _resolveRedirect(Uri currentUri, String location) =>
      resolveRedirectForPolicy(
        currentUri,
        location,
        hostPolicy: hostPolicy,
      );

  static Uri resolveRedirectForPolicy(
    Uri currentUri,
    String location, {
    required StreamTransportHostPolicy hostPolicy,
  }) {
    final trimmed = location.trim();
    if (trimmed.isEmpty ||
        RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(trimmed)) {
      throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    Uri next;
    try {
      next = currentUri.resolve(trimmed);
    } catch (_) {
      throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    if (currentUri.scheme.toLowerCase() == 'https' &&
        next.scheme.toLowerCase() != 'https') {
      final publicMediaHttpDowngrade =
          hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly &&
          next.scheme.toLowerCase() == 'http';
      if (!publicMediaHttpDowngrade) {
        throw const _TransportFailure(StreamFetchStatus.blockedRedirect);
      }
    }
    return next;
  }

  Map<String, String> _sanitizeOutgoingHeaders(Map<String, String> headers) {
    if (hostPolicy != StreamTransportHostPolicy.publicHttpsMediaOnly) {
      return headers;
    }
    final safe = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'referer' ||
          lower == 'user-agent' ||
          lower == 'origin' ||
          lower == 'cookie') {
        safe[entry.key] = entry.value;
      }
    }
    return Map<String, String>.unmodifiable(safe);
  }

  Map<String, String> _crossOriginHeaders(Map<String, String> headers) {
    if (hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly) {
      final safe = <String, String>{};
      for (final entry in headers.entries) {
        final lower = entry.key.toLowerCase();
        if (lower == 'referer' || lower == 'user-agent' || lower == 'origin') {
          safe[entry.key] = entry.value;
        }
      }
      return Map<String, String>.unmodifiable(safe);
    }
    return const <String, String>{};
  }

  bool _headersValid(Map<String, String> headers) {
    final names = <String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.toLowerCase();
      if (!_headerName.hasMatch(entry.key) ||
          !names.add(lower) ||
          _forbiddenHeaders.contains(lower) ||
          entry.value.isEmpty ||
          _headerUnsafe.hasMatch(entry.value)) {
        return false;
      }
    }
    return true;
  }

  void _validateUri(
    Uri uri,
    Map<String, String> headers, {
    bool allowSensitiveQuery = false,
  }) {
    if (!_headersValid(headers)) {
      throw const _TransportFailure(StreamFetchStatus.blockedHeader);
    }
    final scheme = uri.scheme.toLowerCase();
    final publicMediaOnly =
        hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly;
    if (scheme != 'http' && scheme != 'https') {
      throw const _TransportFailure(StreamFetchStatus.schemeNotAllowed);
    }
    if (uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      throw const _TransportFailure(StreamFetchStatus.invalidRequest);
    }
    final host = uri.host.toLowerCase();
    if (publicMediaOnly) {
      if (!_isValidHostName(host)) {
        throw const _TransportFailure(StreamFetchStatus.invalidRequest);
      }
      final literal = InternetAddress.tryParse(host);
      if (literal != null && !_addressPolicy.allowsAddress(literal)) {
        throw const _TransportFailure(StreamFetchStatus.blockedAddress);
      }
      if (RegExp(r'[\x00-\x20\x7f\\]').hasMatch(uri.toString())) {
        throw const _TransportFailure(StreamFetchStatus.invalidRequest);
      }
      return;
    }
    if (!_allowedHosts.contains(host)) {
      throw const _TransportFailure(StreamFetchStatus.hostNotAllowed);
    }
    if (!SafeRedirectGuard.accepts(
      uri,
      headers,
      allowSensitiveQuery: allowSensitiveQuery,
    )) {
      throw const _TransportFailure(StreamFetchStatus.invalidRequest);
    }
  }

  bool _isValidHostName(String host) {
    if (host.isEmpty || host.length > 253) return false;
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return true;
    if (host.contains(':')) return false;
    return host.split('.').every(_hostLabel.hasMatch);
  }

  Future<InternetAddress> _resolveVerified(
    Uri uri,
    _RequestContext context,
  ) async {
    final host = uri.host.toLowerCase();
    List<InternetAddress> addresses;
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      if (!_addressPolicy.allowsAddress(literal)) {
        throw const _TransportFailure(StreamFetchStatus.blockedAddress);
      }
      addresses = <InternetAddress>[literal];
    } else {
      try {
        final resolver = _hostResolver;
        addresses = resolver != null
            ? await resolver(host)
            : await InternetAddress.lookup(
                host,
                type: InternetAddressType.any,
              );
      } catch (_) {
        if (context.cancelled) throw const _Cancelled();
        throw const _TransportFailure(StreamFetchStatus.unreachable);
      }
    }
    if (context.cancelled || context.aborted) throw const _Cancelled();
    if (addresses.isEmpty) {
      throw const _TransportFailure(StreamFetchStatus.blockedAddress);
    }
    for (final address in addresses) {
      if (!_addressPolicy.allowsAddress(address)) {
        throw const _TransportFailure(StreamFetchStatus.blockedAddress);
      }
    }
    for (final address in addresses) {
      if (address.type == InternetAddressType.IPv4) return address;
    }
    return addresses.first;
  }

  Future<_HopTarget> _resolveHopTarget(
    Uri uri,
    _RequestContext context,
  ) async {
    final resolved = await _resolveProxy();
    if (context.cancelled || context.aborted) throw const _Cancelled();
    final endpoint = _proxyForUri(resolved, uri);
    if (endpoint != null) {
      return _HopTarget.proxy(resolved, endpoint);
    }
    final pinned = await _resolveVerified(uri, context);
    return _HopTarget.direct(pinned);
  }

  Future<ResolvedProxy> _resolveProxy() {
    if (!_addressPolicy.useSystemProxy) {
      return Future<ResolvedProxy>.value(ResolvedProxy.direct);
    }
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

  _ProxyEndpoint? _proxyForUri(ResolvedProxy resolved, Uri targetUri) {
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
    return _ProxyEndpoint(host, port);
  }

  HttpClient _createHopClient({
    required _HopTarget target,
    required _RequestContext context,
    required Duration requestTimeout,
    required bool autoUncompress,
  }) {
    final proxy = target.proxyEndpoint;
    final resolvedProxy = target.resolvedProxy;
    if (proxy == null || resolvedProxy == null) {
      return _createPinnedClient(
        pinned: target.pinned!,
        context: context,
        requestTimeout: requestTimeout,
        autoUncompress: autoUncompress,
      );
    }
    return _createProxyClient(
      resolvedProxy: resolvedProxy,
      endpoint: proxy,
      context: context,
      requestTimeout: requestTimeout,
      autoUncompress: autoUncompress,
    );
  }

  HttpClient _createProxyClient({
    required ResolvedProxy resolvedProxy,
    required _ProxyEndpoint endpoint,
    required _RequestContext context,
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
      final task = await Socket.startConnect(proxyHost, proxyPort);
      context.addCleanup(task.cancel);
      final socket = await task.socket;
      context.addCleanup(socket.destroy);
      if (context.aborted) {
        socket.destroy();
        throw const SocketException('Request aborted');
      }
      return ConnectionTask.fromSocket(
        Future<Socket>.value(socket),
        () {
          task.cancel();
          socket.destroy();
        },
      );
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

  HttpClient _createPinnedClient({
    required InternetAddress pinned,
    required _RequestContext context,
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
      if (uri.scheme.toLowerCase() == 'https') {
        final rawTask = await RawSocket.startConnect(pinned, uri.port);
        context.addCleanup(rawTask.cancel);
        final rawSocket = await rawTask.socket;
        context.addCleanup(() {
          unawaited(_closeRawSocket(rawSocket));
        });
        if (context.aborted) {
          unawaited(_closeRawSocket(rawSocket));
          throw const SocketException('Request aborted');
        }
        if (rawSocket.remoteAddress.address != pinned.address) {
          unawaited(_closeRawSocket(rawSocket));
          throw const SocketException('Pinned address mismatch');
        }
        final localAddress = rawSocket.address;
        final localPort = rawSocket.port;
        final remoteAddress = rawSocket.remoteAddress;
        final remotePort = rawSocket.remotePort;
        final secure = await _performRawTlsHandshake(
          rawSocket,
          uri.host,
          context,
        );
        if (context.aborted) {
          unawaited(_closeRawSocket(secure));
          unawaited(_closeRawSocket(rawSocket));
          throw const SocketException('Request aborted');
        }
        final adapter = _TlsSocketAdapter(
          secure,
          rawSocket,
          localAddress,
          localPort,
          remoteAddress,
          remotePort,
        );
        context.addCleanup(adapter.destroy);
        return ConnectionTask.fromSocket(
          Future<Socket>.value(adapter),
          () {
            rawTask.cancel();
            adapter.destroy();
          },
        );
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
      return ConnectionTask.fromSocket(
        Future<Socket>.value(socket),
        () {
          task.cancel();
          socket.destroy();
        },
      );
    };
    return client;
  }

  Future<_HopResult> _sendHop({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required List<int>? body,
    required int maxBytes,
    required _RequestContext context,
    required _HopTarget target,
    required Duration requestTimeout,
    required _RangeRequest? range,
    required bool allowShorterRange,
  }) async {
    final client = _createHopClient(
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
      if (_redirectStatuses.contains(status)) {
        final location = response.headers.value(HttpHeaders.locationHeader);
        await response.listen(null).cancel();
        return _HopResult.redirect(status, location);
      }
      if (status < 200 || status >= 300) {
        await response.listen(null).cancel();
        return _HopResult.failure(status);
      }
      _ParsedContentRange? parsedRange;
      int? expectedRangeLength;
      if (range != null) {
        if (status != 206) {
          await response.listen(null).cancel();
          throw const _TransportFailure(StreamFetchStatus.protocolError);
        }
        final encoding = response.headers
            .value(HttpHeaders.contentEncodingHeader)
            ?.trim()
            .toLowerCase();
        if (encoding != null &&
            encoding.isNotEmpty &&
            encoding != 'identity') {
          await response.listen(null).cancel();
          throw const _TransportFailure(StreamFetchStatus.protocolError);
        }
        parsedRange = _parseContentRange(
          response.headers.value('content-range'),
        );
        if (parsedRange == null ||
            parsedRange.start != range.start ||
            parsedRange.end > range.end ||
            (!allowShorterRange && parsedRange.end != range.end)) {
          await response.listen(null).cancel();
          throw const _TransportFailure(StreamFetchStatus.protocolError);
        }
        expectedRangeLength = parsedRange.end - parsedRange.start + 1;
        final rangeDeclared = response.contentLength;
        if (rangeDeclared >= 0 && rangeDeclared != expectedRangeLength) {
          await response.listen(null).cancel();
          throw const _TransportFailure(StreamFetchStatus.protocolError);
        }
      }
      final declared = response.contentLength;
      if (range == null && declared >= 0 && declared > maxBytes) {
        await response.listen(null).cancel();
        throw const _TransportFailure(StreamFetchStatus.responseTooLarge);
      }
      final bytes = await _collectBytes(
        response,
        expectedRangeLength ?? maxBytes,
        context,
        requestTimeout,
      );
      if (range != null && bytes.length != expectedRangeLength) {
        throw const _TransportFailure(StreamFetchStatus.protocolError);
      }
      final responseHeaders = <String, String>{};
      response.headers.forEach((name, values) {
        responseHeaders[name.toLowerCase()] = values.join(', ');
      });
      return _HopResult.success(
        status,
        responseHeaders,
        bytes,
        rangeStart: parsedRange?.start,
        rangeEnd: parsedRange?.end,
        totalBytes: parsedRange?.total,
      );
    } on _TransportFailure {
      rethrow;
    } on _Cancelled {
      rethrow;
    } on TimeoutException {
      if (context.cancelled) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.timeout);
    } on HandshakeException {
      if (context.cancelled) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.tlsError);
    } on TlsException {
      if (context.cancelled) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.tlsError);
    } on SocketException {
      if (context.cancelled) throw const _Cancelled();
      if (context.aborted) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.unreachable);
    } on HttpException {
      if (context.cancelled) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.protocolError);
    } on FormatException {
      if (context.cancelled) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.protocolError);
    } catch (_) {
      if (context.cancelled) throw const _Cancelled();
      if (context.aborted) throw const _Cancelled();
      throw const _TransportFailure(StreamFetchStatus.protocolError);
    } finally {
      context.detach(client);
      client.close(force: true);
    }
  }

  Future<Uint8List> _collectBytes(
    HttpClientResponse response,
    int maxBytes,
    _RequestContext context,
    Duration requestTimeout,
  ) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in response.timeout(requestTimeout)) {
      if (context.cancelled || context.aborted) throw const _Cancelled();
      total += chunk.length;
      if (total > maxBytes) {
        throw const _TransportFailure(StreamFetchStatus.responseTooLarge);
      }
      builder.add(chunk);
    }
    if (context.cancelled || context.aborted) throw const _Cancelled();
    return builder.takeBytes();
  }
}

enum HlsPlaylistKind { master, media }

enum HlsRenditionType { audio, video, subtitles, closedCaptions }

enum HlsKeyMethod { none, aes128, sampleAes }

enum HlsPlaylistError {
  invalidHeader('清单格式无效'),
  invalidEncoding('清单编码无效'),
  unknownTag('清单包含未知标签'),
  wrongPlaylistKind('清单标签类型冲突'),
  invalidAttribute('清单属性格式无效'),
  invalidDuration('分片时长无效'),
  danglingTag('清单标签缺少目标'),
  unexpectedUri('清单包含意外地址'),
  missingTargetDuration('VOD 清单缺少目标时长'),
  notVod('仅支持 VOD 清单'),
  tooManyLines('清单行数超过限制'),
  lineTooLong('清单行长度超过限制'),
  tooManySegments('分片数量超过限制'),
  tooManyVariants('变体数量超过限制'),
  tooManyRenditions('轨道数量超过限制'),
  tooManyKeys('密钥数量超过限制'),
  tooManyInitSections('初始化段数量超过限制'),
  invalidUri('清单地址无效'),
  uriOutOfBounds('清单地址超出允许范围'),
  schemeDowngrade('清单地址发生协议降级'),
  forbiddenScheme('清单地址协议不受支持'),
  invalidByteRange('字节范围无效'),
  invalidKey('密钥标签无效'),
  invalidMap('初始化段标签无效'),
  duplicateVariant('清单包含重复变体'),
  playlistLoop('检测到清单循环引用'),
  depthExceeded('清单嵌套层级超过限制'),
  contentTypeNotAllowed('清单响应类型不受支持'),
  emptyPlaylist('清单为空');

  const HlsPlaylistError(this.message);
  final String message;
}

final class HlsPlaylistException extends FormatException {
  HlsPlaylistException(this.reason, {this.detail}) : super(reason.message);
  final HlsPlaylistError reason;
  final String? detail;
}

final class HlsFetchException implements Exception {
  const HlsFetchException(this.status, {this.statusCode});
  final StreamFetchStatus status;
  final int? statusCode;
  String get message => status.safeMessage;

  @override
  String toString() => 'HlsFetchException: $message';
}

final class HlsPlaylistLimits {
  const HlsPlaylistLimits({
    this.maxDepth = 2,
    this.maxSegments = 4096,
    this.maxVariants = 128,
    this.maxRenditions = 128,
    this.maxKeys = 256,
    this.maxInitSections = 64,
    this.maxLines = 20000,
    this.maxLineLength = 8192,
    this.maxUriLength = 4096,
  }) : assert(maxDepth > 0),
       assert(maxSegments > 0),
       assert(maxVariants > 0),
       assert(maxRenditions > 0),
       assert(maxKeys > 0),
       assert(maxInitSections > 0),
       assert(maxLines > 0),
       assert(maxLineLength > 0),
       assert(maxUriLength > 0);

  final int maxDepth;
  final int maxSegments;
  final int maxVariants;
  final int maxRenditions;
  final int maxKeys;
  final int maxInitSections;
  final int maxLines;
  final int maxLineLength;
  final int maxUriLength;
}

final class HlsByteRange {
  const HlsByteRange({required this.length, this.offset});
  final int length;
  final int? offset;
}

final class HlsKey {
  const HlsKey({required this.method, this.uri, this.iv});
  final HlsKeyMethod method;
  final Uri? uri;
  final String? iv;
}

final class HlsInitSection {
  const HlsInitSection({required this.uri, this.byteRange});
  final Uri uri;
  final HlsByteRange? byteRange;
}

final class HlsSegment {
  const HlsSegment({
    required this.uri,
    required this.durationSeconds,
    this.title,
    this.byteRange,
    this.discontinuity = false,
    this.key,
    this.initSection,
    this.sequence,
  });

  final Uri uri;
  final double durationSeconds;
  final String? title;
  final HlsByteRange? byteRange;
  final bool discontinuity;
  final HlsKey? key;
  final HlsInitSection? initSection;
  final int? sequence;
}

final class HlsVariant {
  const HlsVariant({
    required this.uri,
    required this.bandwidth,
    this.averageBandwidth,
    this.resolution,
    this.codecs,
    this.frameRate,
    this.audioGroup,
    this.subtitleGroup,
    this.isIFrameOnly = false,
  });

  final Uri uri;
  final int bandwidth;
  final int? averageBandwidth;
  final String? resolution;
  final String? codecs;
  final double? frameRate;
  final String? audioGroup;
  final String? subtitleGroup;
  final bool isIFrameOnly;
}

final class HlsMediaRendition {
  const HlsMediaRendition({
    required this.type,
    required this.groupId,
    required this.name,
    this.language,
    this.uri,
    this.isDefault = false,
    this.autoselect = false,
    this.forced = false,
  });

  final HlsRenditionType type;
  final String groupId;
  final String name;
  final String? language;
  final Uri? uri;
  final bool isDefault;
  final bool autoselect;
  final bool forced;
}

final class HlsPlaylist {
  const HlsPlaylist({
    required this.kind,
    required this.baseUri,
    this.version,
    this.targetDuration,
    this.mediaSequence = 0,
    this.isVod = false,
    this.variants = const <HlsVariant>[],
    this.renditions = const <HlsMediaRendition>[],
    this.segments = const <HlsSegment>[],
    this.initSections = const <HlsInitSection>[],
    this.keys = const <HlsKey>[],
    this.endList = false,
  });

  final HlsPlaylistKind kind;
  final Uri baseUri;
  final int? version;
  final int? targetDuration;
  final int mediaSequence;
  final bool isVod;
  final List<HlsVariant> variants;
  final List<HlsMediaRendition> renditions;
  final List<HlsSegment> segments;
  final List<HlsInitSection> initSections;
  final List<HlsKey> keys;
  final bool endList;

  List<HlsMediaRendition> get subtitleRenditions => renditions
      .where((rendition) => rendition.type == HlsRenditionType.subtitles)
      .toList(growable: false);
}

Never _hlsFail(HlsPlaylistError reason, {String? detail}) =>
    throw HlsPlaylistException(reason, detail: detail);

abstract final class HlsPlaylistParser {
  static HlsPlaylist parse(
    String text, {
    required Uri baseUri,
    Set<String>? allowedHosts,
    bool allowPublicHttps = false,
    HlsPlaylistLimits limits = const HlsPlaylistLimits(),
  }) {
    final baseScheme = baseUri.scheme.toLowerCase();
    if ((baseScheme != 'http' && baseScheme != 'https') ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasFragment) {
      _hlsFail(HlsPlaylistError.invalidUri);
    }
    final Set<String>? allowed = allowedHosts
        ?.map((host) => host.trim().toLowerCase())
        .toSet();
    var source = text;
    if (source.startsWith('\uFEFF')) source = source.substring(1);
    if (source.isEmpty) _hlsFail(HlsPlaylistError.invalidHeader);
    final rawLines = source.split('\n');
    if (rawLines.length > limits.maxLines) {
      _hlsFail(HlsPlaylistError.tooManyLines);
    }
    final controlPattern = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');
    final lines = <String>[];
    for (final raw in rawLines) {
      final line = raw.endsWith('\r')
          ? raw.substring(0, raw.length - 1)
          : raw;
      if (line.length > limits.maxLineLength) {
        _hlsFail(HlsPlaylistError.lineTooLong);
      }
      if (controlPattern.hasMatch(line)) {
        _hlsFail(HlsPlaylistError.invalidEncoding);
      }
      lines.add(line);
    }
    if (lines.isEmpty || lines.first != '#EXTM3U') {
      _hlsFail(HlsPlaylistError.invalidHeader);
    }

    HlsPlaylistKind? kind;
    void mark(HlsPlaylistKind value) {
      if (kind == null) {
        kind = value;
      } else if (kind != value) {
        _hlsFail(HlsPlaylistError.wrongPlaylistKind);
      }
    }

    int? version;
    int? targetDuration;
    var mediaSequence = 0;
    var endList = false;
    final variants = <HlsVariant>[];
    final renditions = <HlsMediaRendition>[];
    final segments = <HlsSegment>[];
    final initSections = <HlsInitSection>[];
    final keys = <HlsKey>[];
    final variantKeys = <String>{};
    double? pendingDuration;
    String? pendingTitle;
    var pendingDiscontinuity = false;
    HlsByteRange? pendingByteRange;
    HlsKey? activeKey;
    HlsInitSection? activeMap;
    _PendingVariant? pendingVariant;

    void addVariant(HlsVariant variant) {
      if (variants.length >= limits.maxVariants) {
        _hlsFail(HlsPlaylistError.tooManyVariants);
      }
      final key = _hlsUriKey(variant.uri);
      if (key == _hlsUriKey(baseUri)) {
        _hlsFail(HlsPlaylistError.playlistLoop);
      }
      if (!variantKeys.add(key)) {
        _hlsFail(HlsPlaylistError.duplicateVariant);
      }
      variants.add(variant);
    }

    for (var index = 1; index < lines.length; index++) {
      final line = lines[index];
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT')) {
        final colon = line.indexOf(':');
        final name = colon == -1 ? line : line.substring(0, colon);
        final value = colon == -1 ? '' : line.substring(colon + 1);
        switch (name) {
          case '#EXTINF':
            mark(HlsPlaylistKind.media);
            if (pendingDuration != null) {
              _hlsFail(HlsPlaylistError.danglingTag);
            }
            final comma = value.indexOf(',');
            if (comma < 0) _hlsFail(HlsPlaylistError.invalidDuration);
            final durationText = value.substring(0, comma).trim();
            if (!RegExp(r'^[0-9]+(?:\.[0-9]+)?$').hasMatch(durationText)) {
              _hlsFail(HlsPlaylistError.invalidDuration);
            }
            final duration = double.tryParse(durationText);
            if (duration == null || !duration.isFinite || duration <= 0) {
              _hlsFail(HlsPlaylistError.invalidDuration);
            }
            pendingDuration = duration;
            final title = value.substring(comma + 1);
            pendingTitle = title.isEmpty ? null : title;
            break;
          case '#EXT-X-VERSION':
            version = _parseHlsInt(value.trim(), allowZero: false);
            break;
          case '#EXT-X-TARGETDURATION':
            mark(HlsPlaylistKind.media);
            targetDuration = _parseHlsInt(value.trim(), allowZero: false);
            break;
          case '#EXT-X-MEDIA-SEQUENCE':
            mark(HlsPlaylistKind.media);
            mediaSequence = _parseHlsInt(value.trim(), allowZero: true);
            break;
          case '#EXT-X-PLAYLIST-TYPE':
            mark(HlsPlaylistKind.media);
            if (value.trim().toUpperCase() != 'VOD') {
              _hlsFail(HlsPlaylistError.notVod);
            }
            break;
          case '#EXT-X-ALLOW-CACHE':
            mark(HlsPlaylistKind.media);
            final allowCache = value.trim().toUpperCase();
            if (allowCache != 'YES' && allowCache != 'NO') {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-ENDLIST':
            mark(HlsPlaylistKind.media);
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            endList = true;
            break;
          case '#EXT-X-INDEPENDENT-SEGMENTS':
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-DISCONTINUITY':
            mark(HlsPlaylistKind.media);
            if (value.trim().isNotEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            pendingDiscontinuity = true;
            break;
          case '#EXT-X-DISCONTINUITY-SEQUENCE':
            mark(HlsPlaylistKind.media);
            _parseHlsInt(value.trim(), allowZero: true);
            break;
          case '#EXT-X-BYTERANGE':
            mark(HlsPlaylistKind.media);
            pendingByteRange = _parseHlsByteRange(value.trim());
            break;
          case '#EXT-X-KEY':
            mark(HlsPlaylistKind.media);
            final key = _parseHlsKey(
              value,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            if (keys.length >= limits.maxKeys) {
              _hlsFail(HlsPlaylistError.tooManyKeys);
            }
            keys.add(key);
            activeKey = key.method == HlsKeyMethod.none ? null : key;
            break;
          case '#EXT-X-MAP':
            mark(HlsPlaylistKind.media);
            final map = _parseHlsMap(
              value,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            if (initSections.length >= limits.maxInitSections) {
              _hlsFail(HlsPlaylistError.tooManyInitSections);
            }
            initSections.add(map);
            activeMap = map;
            break;
          case '#EXT-X-PROGRAM-DATE-TIME':
            mark(HlsPlaylistKind.media);
            if (value.trim().isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            break;
          case '#EXT-X-STREAM-INF':
            mark(HlsPlaylistKind.master);
            if (pendingVariant != null) {
              _hlsFail(HlsPlaylistError.danglingTag);
            }
            pendingVariant = _parseHlsVariantAttrs(_parseHlsAttributes(value));
            break;
          case '#EXT-X-I-FRAME-STREAM-INF':
            mark(HlsPlaylistKind.master);
            final frameAttrs = _parseHlsAttributes(value);
            final framePending = _parseHlsVariantAttrs(frameAttrs);
            final frameRawUri = frameAttrs['URI'];
            if (frameRawUri == null || frameRawUri.isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final frameUri = _resolveHlsUri(
              frameRawUri,
              baseUri,
              allowed,
              limits,
              allowPublicHttps: allowPublicHttps,
            );
            addVariant(HlsVariant(
              uri: frameUri,
              bandwidth: framePending.bandwidth,
              averageBandwidth: framePending.averageBandwidth,
              resolution: framePending.resolution,
              codecs: framePending.codecs,
              frameRate: framePending.frameRate,
              audioGroup: framePending.audioGroup,
              subtitleGroup: framePending.subtitleGroup,
              isIFrameOnly: true,
            ));
            break;
          case '#EXT-X-MEDIA':
            mark(HlsPlaylistKind.master);
            final mediaAttrs = _parseHlsAttributes(value);
            final mediaTypeRaw = mediaAttrs['TYPE'];
            if (mediaTypeRaw == null) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaType = switch (mediaTypeRaw) {
              'AUDIO' => HlsRenditionType.audio,
              'VIDEO' => HlsRenditionType.video,
              'SUBTITLES' => HlsRenditionType.subtitles,
              'CLOSED-CAPTIONS' => HlsRenditionType.closedCaptions,
              _ => _hlsFail(HlsPlaylistError.invalidAttribute),
            };
            final mediaGroupId = mediaAttrs['GROUP-ID'];
            final mediaName = mediaAttrs['NAME'];
            if (mediaGroupId == null ||
                mediaGroupId.isEmpty ||
                mediaName == null ||
                mediaName.isEmpty) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaRawUri = mediaAttrs['URI'];
            if (mediaType == HlsRenditionType.closedCaptions &&
                mediaRawUri != null) {
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final mediaUri = mediaRawUri == null
                ? null
                : _resolveHlsUri(
                    mediaRawUri,
                    baseUri,
                    allowed,
                    limits,
                    allowPublicHttps: allowPublicHttps,
                  );
            bool mediaFlag(String key) {
              final raw = mediaAttrs[key];
              if (raw == null) return false;
              if (raw == 'YES') return true;
              if (raw == 'NO') return false;
              _hlsFail(HlsPlaylistError.invalidAttribute);
            }
            final rendition = HlsMediaRendition(
              type: mediaType,
              groupId: mediaGroupId,
              name: mediaName,
              language: mediaAttrs['LANGUAGE'],
              uri: mediaUri,
              isDefault: mediaFlag('DEFAULT'),
              autoselect: mediaFlag('AUTOSELECT'),
              forced: mediaFlag('FORCED'),
            );
            if (renditions.length >= limits.maxRenditions) {
              _hlsFail(HlsPlaylistError.tooManyRenditions);
            }
            renditions.add(rendition);
            break;
          default:
            // RFC 8216 requires clients to ignore unrecognized #EXT tags.
            break;
        }
        continue;
      }
      if (line.startsWith('#')) continue;
      if (pendingVariant != null) {
        mark(HlsPlaylistKind.master);
        final pending = pendingVariant;
        pendingVariant = null;
        final uri = _resolveHlsUri(
          line,
          baseUri,
          allowed,
          limits,
          allowPublicHttps: allowPublicHttps,
        );
        addVariant(HlsVariant(
          uri: uri,
          bandwidth: pending.bandwidth,
          averageBandwidth: pending.averageBandwidth,
          resolution: pending.resolution,
          codecs: pending.codecs,
          frameRate: pending.frameRate,
          audioGroup: pending.audioGroup,
          subtitleGroup: pending.subtitleGroup,
        ));
        continue;
      }
      if (pendingDuration != null) {
        mark(HlsPlaylistKind.media);
        final duration = pendingDuration;
        final title = pendingTitle;
        final byteRange = pendingByteRange;
        final discontinuity = pendingDiscontinuity;
        pendingDuration = null;
        pendingTitle = null;
        pendingByteRange = null;
        pendingDiscontinuity = false;
        final uri = _resolveHlsUri(
          line,
          baseUri,
          allowed,
          limits,
          allowPublicHttps: allowPublicHttps,
        );
        if (segments.length >= limits.maxSegments) {
          _hlsFail(HlsPlaylistError.tooManySegments);
        }
        segments.add(HlsSegment(
          uri: uri,
          durationSeconds: duration,
          title: title,
          byteRange: byteRange,
          discontinuity: discontinuity,
          key: activeKey,
          initSection: activeMap,
          sequence: mediaSequence + segments.length,
        ));
        continue;
      }
      _hlsFail(HlsPlaylistError.unexpectedUri);
    }

    if (pendingDuration != null || pendingVariant != null) {
      _hlsFail(HlsPlaylistError.danglingTag);
    }
    if (kind == null) _hlsFail(HlsPlaylistError.emptyPlaylist);
    if (kind == HlsPlaylistKind.master) {
      if (variants.isEmpty) _hlsFail(HlsPlaylistError.emptyPlaylist);
      return HlsPlaylist(
        kind: HlsPlaylistKind.master,
        baseUri: baseUri,
        version: version,
        variants: List<HlsVariant>.unmodifiable(variants),
        renditions: List<HlsMediaRendition>.unmodifiable(renditions),
      );
    }
    if (targetDuration == null) {
      _hlsFail(HlsPlaylistError.missingTargetDuration);
    }
    if (!endList) _hlsFail(HlsPlaylistError.notVod);
    if (segments.isEmpty) _hlsFail(HlsPlaylistError.emptyPlaylist);
    return HlsPlaylist(
      kind: HlsPlaylistKind.media,
      baseUri: baseUri,
      version: version,
      targetDuration: targetDuration,
      mediaSequence: mediaSequence,
      isVod: true,
      segments: List<HlsSegment>.unmodifiable(segments),
      initSections: List<HlsInitSection>.unmodifiable(initSections),
      keys: List<HlsKey>.unmodifiable(keys),
      endList: true,
    );
  }
}

String _hlsUriKey(Uri uri) {
  final query = uri.hasQuery ? '?${uri.query}' : '';
  return '${uri.origin}${uri.path}$query';
}

int _parseHlsInt(String raw, {required bool allowZero}) {
  if (!RegExp(r'^[0-9]+$').hasMatch(raw)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final value = int.tryParse(raw);
  if (value == null || (!allowZero && value <= 0)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  return value;
}

Map<String, String> _parseHlsAttributes(String input) {
  final attrs = <String, String>{};
  var index = 0;
  final length = input.length;
  while (index < length) {
    while (index < length &&
        (input.codeUnitAt(index) == 0x20 || input.codeUnitAt(index) == 0x09)) {
      index++;
    }
    if (index >= length) break;
    final keyStart = index;
    while (index < length) {
      final code = input.codeUnitAt(index);
      if ((code >= 0x41 && code <= 0x5a) ||
          (code >= 0x30 && code <= 0x39) ||
          code == 0x2d) {
        index++;
      } else {
        break;
      }
    }
    if (index == keyStart) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    final key = input.substring(keyStart, index);
    if (attrs.containsKey(key)) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    while (index < length && input.codeUnitAt(index) == 0x20) {
      index++;
    }
    if (index >= length || input.codeUnitAt(index) != 0x3d) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    index++;
    while (index < length && input.codeUnitAt(index) == 0x20) {
      index++;
    }
    if (index >= length) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
    String value;
    if (input.codeUnitAt(index) == 0x22) {
      index++;
      final start = index;
      while (index < length && input.codeUnitAt(index) != 0x22) {
        final code = input.codeUnitAt(index);
        if (code < 0x20 || code == 0x7f) {
          _hlsFail(HlsPlaylistError.invalidAttribute);
        }
        index++;
      }
      if (index >= length) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
      value = input.substring(start, index);
      index++;
      while (index < length && input.codeUnitAt(index) == 0x20) {
        index++;
      }
      if (index < length && input.codeUnitAt(index) != 0x2c) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    } else {
      final start = index;
      while (index < length && input.codeUnitAt(index) != 0x2c) {
        final code = input.codeUnitAt(index);
        if (code < 0x20 || code == 0x7f) {
          _hlsFail(HlsPlaylistError.invalidAttribute);
        }
        index++;
      }
      value = input.substring(start, index).trim();
      if (value.isEmpty) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    }
    attrs[key] = value;
    if (index < length) {
      if (input.codeUnitAt(index) != 0x2c) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
      index++;
      if (index >= length) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
    }
  }
  return attrs;
}

_PendingVariant _parseHlsVariantAttrs(Map<String, String> attrs) {
  final bandwidthRaw = attrs['BANDWIDTH'];
  if (bandwidthRaw == null) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final bandwidth = _parseHlsInt(bandwidthRaw, allowZero: false);
  int? averageBandwidth;
  final averageRaw = attrs['AVERAGE-BANDWIDTH'];
  if (averageRaw != null) {
    averageBandwidth = _parseHlsInt(averageRaw, allowZero: false);
  }
  final resolution = attrs['RESOLUTION'];
  if (resolution != null &&
      !RegExp(r'^[0-9]{1,5}x[0-9]{1,5}$').hasMatch(resolution)) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  double? frameRate;
  final frameRateRaw = attrs['FRAME-RATE'];
  if (frameRateRaw != null) {
    frameRate = double.tryParse(frameRateRaw);
    if (frameRate == null || !frameRate.isFinite || frameRate <= 0) {
      _hlsFail(HlsPlaylistError.invalidAttribute);
    }
  }
  final codecs = attrs['CODECS'];
  if (codecs != null && codecs.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final audio = attrs['AUDIO'];
  if (audio != null && audio.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  final subtitles = attrs['SUBTITLES'];
  if (subtitles != null && subtitles.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidAttribute);
  }
  return _PendingVariant(
    bandwidth: bandwidth,
    averageBandwidth: averageBandwidth,
    resolution: resolution,
    codecs: codecs,
    frameRate: frameRate,
    audioGroup: audio,
    subtitleGroup: subtitles,
  );
}

const String kDefaultMediaUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
    'AppleWebKit/537.36 (KHTML, like Gecko) '
    'Chrome/131.0.0.0 Safari/537.36';

Uri _resolveHlsUri(
  String rawValue,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final trimmedRaw = rawValue.trim();
  if (trimmedRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'empty');
  }
  final hashIndex = trimmedRaw.indexOf('#');
  final trimmed = hashIndex >= 0
      ? trimmedRaw.substring(0, hashIndex).trim()
      : trimmedRaw;
  if (trimmed.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'empty');
  }
  final raw = trimmed.replaceAll(' ', '%20');
  if (raw.length > limits.maxUriLength) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'too_long');
  }
  if (RegExp(r'[\x00-\x1f\x7f\\"]').hasMatch(raw)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'ctrl_char');
  }
  final pathPart = raw.split('?').first;
  if (RegExp(r'%(?:2e|2f|5c)', caseSensitive: false).hasMatch(pathPart)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'traversal');
  }
  final parsed = Uri.tryParse(raw);
  if (parsed == null) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'parse_fail');
  }
  final baseScheme = baseUri.scheme.toLowerCase();
  if (parsed.hasScheme) {
    final rawScheme = parsed.scheme.toLowerCase();
    if (rawScheme != 'http' && rawScheme != 'https') {
      _hlsFail(HlsPlaylistError.forbiddenScheme);
    }
    if (baseScheme == 'https' && rawScheme != 'https') {
      _hlsFail(HlsPlaylistError.schemeDowngrade);
    }
  }
  final resolved = baseUri.resolveUri(parsed);
  final scheme = resolved.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') {
    _hlsFail(HlsPlaylistError.forbiddenScheme);
  }
  if (baseScheme == 'https' && scheme != 'https') {
    _hlsFail(HlsPlaylistError.schemeDowngrade);
  }
  if (resolved.host.isEmpty || resolved.userInfo.isNotEmpty) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_host');
  }
  if (resolved.hasFragment) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'hash');
  }
  if (RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(resolved.toString())) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'ctrl_char');
  }
  final host = resolved.host.toLowerCase();
  if (resolved.hasPort && (resolved.port <= 0 || resolved.port > 65535)) {
    _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_port');
  }
  if (allowPublicHttps) {
    if (host == 'localhost' || host.endsWith('.localhost')) {
      _hlsFail(HlsPlaylistError.invalidUri, detail: 'bad_host');
    }
    final literal = InternetAddress.tryParse(host);
    if (literal != null &&
        !StreamAddressPolicy.isPublicAddress(literal)) {
      _hlsFail(HlsPlaylistError.uriOutOfBounds);
    }
  } else if (allowedHosts != null) {
    if (!allowedHosts.contains(host)) {
      _hlsFail(HlsPlaylistError.uriOutOfBounds);
    }
  } else if (resolved.origin != baseUri.origin) {
    _hlsFail(HlsPlaylistError.uriOutOfBounds);
  }
  return resolved;
}

HlsByteRange _parseHlsByteRange(String raw) {
  final match = RegExp(r'^([0-9]+)(?:@([0-9]+))?$').firstMatch(raw.trim());
  if (match == null) _hlsFail(HlsPlaylistError.invalidByteRange);
  final length = int.tryParse(match.group(1)!);
  final offsetRaw = match.group(2);
  final offset = offsetRaw == null ? null : int.tryParse(offsetRaw);
  if (length == null ||
      length <= 0 ||
      (offsetRaw != null && (offset == null || offset < 0))) {
    _hlsFail(HlsPlaylistError.invalidByteRange);
  }
  return HlsByteRange(length: length, offset: offset);
}

HlsKey _parseHlsKey(
  String value,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final attrs = _parseHlsAttributes(value);
  for (final key in attrs.keys) {
    if (key != 'METHOD' &&
        key != 'URI' &&
        key != 'IV' &&
        key != 'KEYFORMAT' &&
        key != 'KEYFORMATVERSIONS') {
      _hlsFail(HlsPlaylistError.invalidKey);
    }
  }
  final methodRaw = attrs['METHOD'];
  final method = switch (methodRaw) {
    'NONE' => HlsKeyMethod.none,
    'AES-128' => HlsKeyMethod.aes128,
    'SAMPLE-AES' => HlsKeyMethod.sampleAes,
    _ => _hlsFail(HlsPlaylistError.invalidKey),
  };
  final keyFormat = attrs['KEYFORMAT'];
  if (keyFormat != null && keyFormat != 'identity') {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  final versions = attrs['KEYFORMATVERSIONS'];
  if (versions != null && versions != '1') {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  String? iv;
  final ivRaw = attrs['IV'];
  if (ivRaw != null) {
    final match = RegExp(r'^0[xX]([0-9a-fA-F]{32})$').firstMatch(ivRaw);
    if (match == null) _hlsFail(HlsPlaylistError.invalidKey);
    iv = match.group(1)!.toLowerCase();
  }
  final uriRaw = attrs['URI'];
  if (method == HlsKeyMethod.none) {
    if (uriRaw != null) _hlsFail(HlsPlaylistError.invalidKey);
    return const HlsKey(method: HlsKeyMethod.none);
  }
  if (uriRaw == null || uriRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidKey);
  }
  final uri = _resolveHlsUri(
    uriRaw,
    baseUri,
    allowedHosts,
    limits,
    allowPublicHttps: allowPublicHttps,
  );
  return HlsKey(method: method, uri: uri, iv: iv);
}

HlsInitSection _parseHlsMap(
  String value,
  Uri baseUri,
  Set<String>? allowedHosts,
  HlsPlaylistLimits limits, {
  bool allowPublicHttps = false,
}) {
  final attrs = _parseHlsAttributes(value);
  for (final key in attrs.keys) {
    if (key != 'URI' && key != 'BYTERANGE') {
      _hlsFail(HlsPlaylistError.invalidMap);
    }
  }
  final uriRaw = attrs['URI'];
  if (uriRaw == null || uriRaw.isEmpty) {
    _hlsFail(HlsPlaylistError.invalidMap);
  }
  final uri = _resolveHlsUri(
    uriRaw,
    baseUri,
    allowedHosts,
    limits,
    allowPublicHttps: allowPublicHttps,
  );
  final byteRangeRaw = attrs['BYTERANGE'];
  final byteRange = byteRangeRaw == null
      ? null
      : _parseHlsByteRange(byteRangeRaw);
  return HlsInitSection(uri: uri, byteRange: byteRange);
}

final class HlsVodLoadResult {
  const HlsVodLoadResult({
    required this.playlist,
    required this.playlistUri,
    this.master,
    this.variant,
  });

  final HlsPlaylist playlist;
  final Uri playlistUri;
  final HlsPlaylist? master;
  final HlsVariant? variant;
}

final class HlsVodLoader {
  const HlsVodLoader(
    this.transport, {
    this.limits = const HlsPlaylistLimits(),
  });

  final StreamTransport transport;
  final HlsPlaylistLimits limits;

  Future<HlsVodLoadResult> load(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    int? variantIndex,
    StreamRequestCancellation? cancellation,
  }) async {
    final visited = <String>{};
    Future<({HlsPlaylist playlist, Uri uri})> fetch(Uri target, int depth) async {
      if (depth > limits.maxDepth) {
        _hlsFail(HlsPlaylistError.depthExceeded);
      }
      final key = _hlsUriKey(target);
      if (!visited.add(key)) _hlsFail(HlsPlaylistError.playlistLoop);
      final result = await transport.get(
        target,
        headers: headers,
        cancellation: cancellation,
      );
      if (!result.ok || result.response == null) {
        throw HlsFetchException(result.status, statusCode: result.statusCode);
      }
      final response = result.response!;
      final finalKey = _hlsUriKey(response.uri);
      if (finalKey != key && !visited.add(finalKey)) {
        _hlsFail(HlsPlaylistError.playlistLoop);
      }
      final contentType = (response.headers['content-type'] ?? '')
          .split(';')
          .first
          .trim()
          .toLowerCase();
      const allowedTypes = <String>{
        '',
        'application/vnd.apple.mpegurl',
        'application/x-mpegurl',
        'audio/mpegurl',
        'audio/x-mpegurl',
        'text/plain',
        'application/octet-stream',
      };
      if (!allowedTypes.contains(contentType)) {
        _hlsFail(HlsPlaylistError.contentTypeNotAllowed);
      }
      late final String text;
      try {
        text = utf8.decode(response.bodyBytes);
      } on FormatException {
        _hlsFail(HlsPlaylistError.invalidEncoding);
      }
      final playlist = HlsPlaylistParser.parse(
        text,
        baseUri: response.uri,
        allowedHosts: transport.allowedHosts,
        allowPublicHttps:
            transport.hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly,
        limits: limits,
      );
      return (playlist: playlist, uri: response.uri);
    }

    final root = await fetch(uri, 1);
    if (root.playlist.kind == HlsPlaylistKind.media) {
      return HlsVodLoadResult(
        playlist: root.playlist,
        playlistUri: root.uri,
      );
    }
    final variants = root.playlist.variants;
    if (variants.isEmpty) _hlsFail(HlsPlaylistError.emptyPlaylist);
    final HlsVariant selected;
    if (variantIndex != null) {
      if (variantIndex < 0 || variantIndex >= variants.length) {
        _hlsFail(HlsPlaylistError.invalidAttribute);
      }
      selected = variants[variantIndex];
    } else {
      selected = variants.reduce((best, candidate) {
        if (best.isIFrameOnly && !candidate.isIFrameOnly) return candidate;
        if (!best.isIFrameOnly && candidate.isIFrameOnly) return best;
        return candidate.bandwidth > best.bandwidth ? candidate : best;
      });
    }
    final media = await fetch(selected.uri, 2);
    if (media.playlist.kind != HlsPlaylistKind.media) {
      _hlsFail(HlsPlaylistError.wrongPlaylistKind);
    }
    return HlsVodLoadResult(
      playlist: media.playlist,
      playlistUri: media.uri,
      master: root.playlist,
      variant: selected,
    );
  }
}
