import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../quality/network_settings.dart';
import '../quality/windows_proxy_resolver.dart';
import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';
import 'stream_session_cookie_jar.dart';
import 'stream_webview_runtime_support.dart';

export 'stream_webview_runtime_support.dart' show kWebViewRuntimeMissingErrorCode;

bool _isBlockedWebViewHost(String rawHost) {
  var host = rawHost.trim().toLowerCase();
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  if (host.isEmpty ||
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal')) {
    return true;
  }
  final literal = InternetAddress.tryParse(host);
  if (literal != null && !StreamAddressPolicy.isPublicAddress(literal)) {
    return true;
  }
  return false;
}

StreamMediaKind? classifyWebViewMediaUrl(String rawUrl, {String? contentType}) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty || trimmed.length > 4096) return null;
  if (RegExp(r'[\x00-\x20\x7f]').hasMatch(trimmed)) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  if (_isBlockedWebViewHost(uri.host)) return null;
  final path = uri.path.toLowerCase();
  if (RegExp(r'\.(?:ts|mts|key|mpd|m4s|aac|vtt|cmfv|cmfa)$').hasMatch(path) ||
      const {
        'video/mp2t',
        'application/dash+xml',
        'text/html',
        'application/json',
      }.contains(contentType?.split(';').first.trim().toLowerCase())) {
    return null;
  }
  if (path.contains('blob:') || path.isEmpty) return null;
  const adMarkers = <String>[
    '/ads/',
    '/ad/',
    'advert',
    'doubleclick',
    'googlesyndication',
    'googletagmanager',
    'prebid',
    '/banner',
    '/preroll', '/pre-roll', '/trailer', '/preview', '/teaser',
  ];
  if (adMarkers.any(path.contains)) return null;
  if (path.endsWith('.m3u8')) return StreamMediaKind.hls;
  if (path.endsWith('.mp4') ||
      path.endsWith('.mknvideo') ||
      path.endsWith('.mkv') ||
      path.endsWith('.m4v') ||
      path.endsWith('.mov') ||
      path.endsWith('.webm') ||
      path.endsWith('.flv')) {
    return StreamMediaKind.mp4;
  }
  final type = (contentType ?? '').split(';').first.trim().toLowerCase();
  if (type == 'application/vnd.apple.mpegurl' ||
      type == 'application/x-mpegurl' ||
      type == 'audio/mpegurl' ||
      type == 'audio/x-mpegurl') {
    return StreamMediaKind.hls;
  }
  if (type == 'video/mp4' ||
      type == 'video/x-matroska' ||
      type == 'video/webm' ||
      type == 'video/quicktime' ||
      type == 'video/x-flv') {
    return StreamMediaKind.mp4;
  }
  return null;
}

Map<String, String> sanitizeWebViewSniffHeaders(Map<String, String> raw) {
  final headers = <String, String>{};
  for (final entry in raw.entries) {
    final name = entry.key.trim();
    final lower = name.toLowerCase();
    final canonical = switch (lower) {
      'referer' => 'Referer',
      'origin' => 'Origin',
      'user-agent' => 'User-Agent',
      _ => null,
    };
    if (canonical == null) continue;
    final value = entry.value.trim();
    if (value.isEmpty ||
        value.length > 512 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      continue;
    }
    headers[canonical] = value;
  }
  return Map<String, String>.unmodifiable(headers);
}

const int kMaxWebViewCookieHeaderLength = 4096;

Map<String, String> safeWebViewResponseHeaders(Object? raw) {
  if (raw is! Map) return const <String, String>{};
  final map = <String, String>{};
  String? cookieValue;
  for (final entry in raw.entries) {
    final key = entry.key;
    final value = entry.value;
    if (key is! String || value == null) continue;
    final text = value.toString();
    if (key.trim().toLowerCase() == 'cookie') {
      final trimmed = text.trim();
      if (trimmed.isNotEmpty &&
          trimmed.length <= kMaxWebViewCookieHeaderLength &&
          !RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
        cookieValue = trimmed;
      }
      continue;
    }
    map[key] = text;
  }
  final sanitized = Map<String, String>.from(sanitizeWebViewSniffHeaders(map));
  if (cookieValue != null) {
    sanitized['Cookie'] = cookieValue;
  }
  return Map<String, String>.unmodifiable(sanitized);
}

bool get _invalidCustomProxy {
  if ((Zone.current[StreamAddressPolicy] as StreamAddressPolicy?)?.ruleRoute != null) return false;
  final settings = VelaNetworkSettingsStore.instance.value;
  return settings.streamRuleRoute == VelaProxyMode.custom &&
      settings.safeCustomProxyUrl.isEmpty;
}

const _proxyMessage = 'WebView2 需要无认证的代理地址，请检查网络设置';

Map<String, String> _proxyArguments() {
  final settings = VelaNetworkSettingsStore.instance.value;
  final safe = settings.safeCustomProxyUrl;
  return {
    'proxyMode': settings.streamRuleRoute.name,
    if (settings.streamRuleRoute == VelaProxyMode.custom && safe.isNotEmpty)
      'proxyUrl': Uri.parse(safe).origin,
  };
}

@immutable
final class WebViewSniffRequest {
  const WebViewSniffRequest({
    required this.sessionId,
    required this.url,
    this.headers = const <String, String>{},
    this.excludedUrls = const {},
    this.timeoutMs = 30000,
    this.verificationTimeoutMs,
    this.activeTimeoutMs,
    this.verificationWindowMs,
    this.useLegacyParser = false,
    this.adBlocker = true,
    this.fastStart = false,
    this.interactiveChallengeAllowed = true,
  });

  final String sessionId;
  final Uri url;
  final Map<String, String> headers;
  final Set<String> excludedUrls;
  final int timeoutMs;
  final int? verificationTimeoutMs;
  final int? activeTimeoutMs;
  final int? verificationWindowMs;
  final bool useLegacyParser;
  final bool adBlocker;
  final bool fastStart;
  final bool interactiveChallengeAllowed;

  int get _initialTimeoutMs {
    // Leave room for the native result on short budgets without extending
    // the caller's timeout or changing the verification deadline.
    if (fastStart && timeoutMs < 3000) return timeoutMs - timeoutMs ~/ 5;
    return verificationTimeoutMs != null && timeoutMs >= 3000 ? timeoutMs - 1500 : timeoutMs;
  }

  Map<String, Object?> toChannelArguments() => <String, Object?>{
    'sessionId': sessionId,
    'url': url.toString(),
    ..._proxyArguments(),
    'headers': sanitizeWebViewSniffHeaders(headers),
    'excludedUrls': excludedUrls.take(32).toList(),
    'initialTimeoutMs': _initialTimeoutMs,
    if (activeTimeoutMs != null) 'activeTimeoutMs': activeTimeoutMs,
    if (verificationWindowMs != null) 'verificationWindowMs': verificationWindowMs,
    if (verificationTimeoutMs != null)
      'verificationTimeoutMs': verificationTimeoutMs,
    'timeoutMs': timeoutMs,
    'useLegacyParser': useLegacyParser,
    'adBlocker': adBlocker,
    'fastStart': fastStart,
    'interactiveChallengeAllowed': interactiveChallengeAllowed,
  };
}

@immutable
final class WebViewSniffResult {
  const WebViewSniffResult.found({
    required this.mediaUrl,
    required this.mediaKind,
    this.headers = const <String, String>{},
    this.alternatives = const [],
    this.iframeDepth,
    this.diagnostics = const {},
  }) : status = 'found',
       errorCode = null,
       errorMessage = null;

  const WebViewSniffResult.error({
    required this.errorCode,
    String? message,
    this.iframeDepth,
    this.diagnostics = const {},
  }) : alternatives = const [],
       status = 'error',
       mediaUrl = null,
       mediaKind = null,
       headers = const <String, String>{},
       errorMessage = message;

  final List<WebViewSniffResult> alternatives;
  final String status;
  final String? mediaUrl;
  final StreamMediaKind? mediaKind;
  final Map<String, String> headers;
  final String? errorCode;
  final String? errorMessage;
  final int? iframeDepth;
  final Map<String, Object> diagnostics;

  bool get found => status == 'found' && mediaUrl != null && mediaKind != null;

  bool get ok => found;

  Uri? get mediaUri {
    final raw = mediaUrl;
    return raw == null ? null : Uri.tryParse(raw);
  }

  @override
  String toString() =>
      'WebViewSniffResult(status: $status, mediaKind: ${mediaKind?.name}, '
      'errorCode: $errorCode)';
}

@immutable
final class WebViewPageRequest {
  const WebViewPageRequest({
    required this.sessionId,
    required this.url,
    this.headers = const <String, String>{},
    this.timeoutMs = 30000,
    this.adBlocker = true,
    this.verificationTimeoutMs,
    this.activeTimeoutMs,
    this.verificationWindowMs,
    this.interactiveChallengeAllowed = true,
  });

  final String sessionId;
  final Uri url;
  final Map<String, String> headers;
  final int timeoutMs;
  final bool adBlocker;
  final int? verificationTimeoutMs;
  final int? activeTimeoutMs;
  final int? verificationWindowMs;
  final bool interactiveChallengeAllowed;

  Map<String, Object?> toChannelArguments() => <String, Object?>{
    'sessionId': sessionId,
    'url': url.toString(),
    ..._proxyArguments(),
    'headers': sanitizeWebViewSniffHeaders(headers),
    'timeoutMs': timeoutMs,
    'interactiveChallengeAllowed': interactiveChallengeAllowed,
    'initialTimeoutMs': verificationTimeoutMs != null && timeoutMs >= 3000 ? timeoutMs - 1500 : timeoutMs,
    if (activeTimeoutMs != null) 'activeTimeoutMs': activeTimeoutMs,
    if (verificationWindowMs != null) 'verificationWindowMs': verificationWindowMs,
    if (verificationTimeoutMs != null)
      'verificationTimeoutMs': verificationTimeoutMs,
    'captureHtml': true,
    'adBlocker': adBlocker,
  };
}

@immutable
final class WebViewPageResult {
  const WebViewPageResult.page({
    required this.html,
    required this.text,
    this.finalUrl,
    this.statusCode = 0,
    this.truncated = false,
    this.htmlLength,
    this.iframeDepth,
  }) : status = 'page',
       errorCode = null,
       errorMessage = null;

  const WebViewPageResult.error({
    required this.errorCode,
    String? message,
    this.statusCode = 0,
    this.truncated = false,
    this.htmlLength,
    this.iframeDepth,
  }) : status = 'error',
       html = null,
       text = null,
       finalUrl = null,
       errorMessage = message;

  final String status;
  final String? html;
  final String? text;
  final Uri? finalUrl;
  final int statusCode;
  int? get httpStatusCode => statusCode == 0 ? null : statusCode;
  final bool truncated;
  final int? htmlLength;
  final int? iframeDepth;
  final String? errorCode;
  final String? errorMessage;

  bool get ok => status == 'page' && (html != null || text != null);

  @override
  String toString() =>
      'WebViewPageResult(status: $status, errorCode: $errorCode)';
}

@immutable
final class WebViewChallengeEvent {
  const WebViewChallengeEvent({required this.sessionId, this.url, this.iframeDepth});

  final int? iframeDepth;

  final String sessionId;
  final Uri? url;

  @override
  String toString() => 'WebViewChallengeEvent(sessionId: $sessionId)';
}

typedef WebViewChallengeCallback = FutureOr<void> Function(
  WebViewChallengeEvent event,
);

/// Owns queue admission and timeout cancellation after admission.
abstract interface class BudgetedWebViewSniffer
    implements StreamWebViewSniffer {
  bool get fastStart;
}

abstract class StreamWebViewSniffer {
  Stream<WebViewChallengeEvent> get challengeRequired =>
      const Stream<WebViewChallengeEvent>.empty();

  Stream<String> get challengeWindowClosed => const Stream<String>.empty();
  Stream<String> get challengeWindowShown => const Stream<String>.empty();

  Future<void> prewarm() async {}

  Future<WebViewSniffResult> sniff(WebViewSniffRequest request);

  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async =>
      const WebViewPageResult.error(errorCode: 'page_capture_unsupported');

  Future<bool> showChallengeWindow(String sessionId);

  Future<void> hideChallengeWindow(String sessionId);

  Future<void> cancelSession(String sessionId);
}

abstract interface class ConcurrentWebViewSniffer implements StreamWebViewSniffer {
  int get maxConcurrentSessions;
}

final class MethodChannelWebViewSniffer extends StreamWebViewSniffer implements ConcurrentWebViewSniffer {
  @override
  int get maxConcurrentSessions => 2;

  String get channelName => _channel.name;
  (BinaryMessenger, String) get hostKey => (_channel.binaryMessenger, _channel.name);
  final _preparing = <String, StreamRequestCancellation>{};
  final _drains = <String, Completer<void>>{};
  final _manual = <String, void Function()>{};

  Future<void>? pendingDrain(String id) => _drains[id]?.future;

  MethodChannelWebViewSniffer({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('vela/webview_sniffer');

  final MethodChannel _channel;
  MethodChannelWebViewSniffer newOwner() => MethodChannelWebViewSniffer(channel: _channel);
  static int _isolated = 0;

  Future<void> _route(Map<String, Object?> arguments, StreamRuleRoute route,
      StreamRequestCancellation cancellation) async {
    final elapsed = Stopwatch()..start();
    final exit = await Future.any([
      route.resolve(),
      cancellation.whenCancelled.then((_) => null),
    ]);
    if (exit == null || cancellation.isCancelled || !route.current) {
      throw PlatformException(code: 'cancelled');
    }
    final target = Uri.parse(arguments['url'] as String);
    final direct = exit.findProxyString(target) == 'DIRECT';
    final proxy = exit.proxyUri;
    if (exit.pacUrl != null || direct && route.requiresProxy ||
        !direct && (proxy == null || proxy.userInfo.isNotEmpty)) {
      throw PlatformException(code: 'invalid_proxy');
    }
    arguments.remove('proxyUrl');
    arguments['browserScope'] = sha256.convert(utf8.encode(jsonEncode([
      route.id, route.digest, route.revision, exit.source.name,
      exit.diagnosticMode.name, proxy?.origin, exit.bypassHosts, direct,
    ]))).toString();
    final active = arguments['activeTimeoutMs'] as int?;
    if (active != null) {
      final remaining = active - elapsed.elapsedMilliseconds;
      if (remaining < 10) throw PlatformException(code: 'timeout');
      arguments['activeTimeoutMs'] = remaining;
    }
    arguments['proxyMode'] = direct ? 'direct' : 'custom';
    if (!direct) arguments['proxyUrl'] = proxy!.origin;
  }
  final StreamController<WebViewChallengeEvent> _challengeController =
      StreamController<WebViewChallengeEvent>.broadcast();
  final StreamController<String> _challengeClosedController =
      StreamController<String>.broadcast();
  static final _routes =
      <(BinaryMessenger, String), Map<String, MethodChannelWebViewSniffer>>{};
  (BinaryMessenger, String)? _key;
  final _windowShown = StreamController<String>.broadcast();
  @override
  Stream<String> get challengeWindowShown => _windowShown.stream;
  bool _disposed = false;
  Future<void>? _disposeFuture;

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    final routes = _routes[_key];
    final owned = routes?.keys.where((id) => identical(routes[id], this)).toList() ?? <String>[];
    await Future.wait(owned.map((id) async {
      try {
        await cancelSession(id).timeout(const Duration(milliseconds: 400));
      } catch (_) {
        // The route and drain stay reserved until the native result.
      }
    }));
    // The native reply retires the route. A late result cannot be delivered
    // to a new owner that happens to use the same public id.
    await Future.wait<void>(<Future<void>>[
      _windowShown.close(),
      _challengeController.close(),
      _challengeClosedController.close(),
    ]);
  }

  Future<Object?> _invoke(
    String id,
    String method,
    Map<String, Object?> args,
  ) async {
    if (_disposed) return const {'errorCode': 'cancelled'};
    final key = _key ??= (_channel.binaryMessenger, _channel.name);
    final routes = _routes.putIfAbsent(key, () {
      final owners = <String, MethodChannelWebViewSniffer>{};
      _channel.setMethodCallHandler((call) async {
        final args = call.arguments;
        if (args is! Map) return null;
        return owners[args['sessionId']]?._handlePlatformCall(call);
      });
      return owners;
    });
    if (routes.containsKey(id)) return const {'errorCode': 'busy'};
    routes[id] = this;
    final preparation = _preparing[id] = StreamRequestCancellation();
    final drained = _drains[id] = Completer<void>();
    Future<Object?> invoke() async {
      try {
        if (args['mode'] != 'manual_verify') {
          final policy = Zone.current[StreamAddressPolicy] as StreamAddressPolicy?;
          final route = policy?.ruleRoute ?? Zone.current[StreamRuleRoute] as StreamRuleRoute?;
          if (route != null) {
            await _route(args, route, preparation);
            if (preparation.isCancelled || !route.current) return const {'errorCode': 'cancelled'};
          } else {
            // No rule identity: a single-use scope, never shared by URL.
            args['browserScope'] = sha256.convert(utf8.encode('isolated:${++_isolated}')).toString();
          }
        }
        return await _channel.invokeMethod<Object?>(method, args);
      } finally {
        if (identical(routes[id], this)) routes.remove(id);
        if (routes.isEmpty && identical(_routes[key], routes)) {
          _routes.remove(key);
          _channel.setMethodCallHandler(null);
        }
        _preparing.remove(id);
        _drains.remove(id);
        drained.complete();
      }
    }

    final timeout = Duration(milliseconds: args['timeoutMs']! as int);
    final ms = timeout.inMilliseconds;
    // The pool already schedules cancellation within its own budget.
    var drain = Duration.zero;
    if (args['mode'] != 'manual_verify' && args['activeTimeoutMs'] == null && ms > 10) {
      final reserve = (ms ~/ 5).clamp(1, 250).clamp(1, ms - 10);
      drain = Duration(milliseconds: (reserve ~/ 2).clamp(0, 120));
      args['activeTimeoutMs'] = (args['initialTimeoutMs'] as int? ?? ms).clamp(10, ms - reserve);
      args['verificationTimeoutMs'] = (args['verificationTimeoutMs'] as int? ?? ms).clamp(10, ms - reserve);
    }
    final operation = invoke();
    final result = await operation.timeout(timeout - drain, onTimeout: () async {
      unawaited(cancelSession(id));
      // A late success cannot win. Only collect the bounded depth diagnostic.
      Object? late;
      try {
        if (drain > Duration.zero) late = await operation.timeout(drain);
      } catch (_) {}
      return {'errorCode': 'timeout', if (late is Map) 'iframeDepth': _depth(late['iframeDepth'])};
    });
    return _disposed ? const {'errorCode': 'cancelled'} : result;
  }

  /// Explicit foreground action only. The caller supplies the resolved route
  /// snapshot (including any system proxy bypass) used to construct scope.
  Future<bool> manualVerify({
    required String sessionId,
    required Uri baseUrl,
    required StreamSessionScope scope,
    required StreamSessionCookieJar jar,
    required ResolvedProxy route,
    Duration timeout = const Duration(minutes: 3),
  }) async {
    final proxy = route.proxyUri;
    if (_disposed || !_validSessionId(sessionId) || _manual.containsKey(sessionId) ||
        route.hasError || route.pacUrl != null || route.routeKey != scope.routeKey ||
        baseUrl.scheme != 'https' || !StreamRuleUrlGuard.isSafeUri(baseUrl) ||
        baseUrl.host.endsWith('.') || baseUrl.hasFragment || baseUrl.origin != scope.origin ||
        (proxy != null && VelaNetworkSettings.validateCustomProxyUrl(proxy.toString()) != null)) {
      return false;
    }
    final direct = route.findProxyString(baseUrl) == 'DIRECT';
    final token = jar.beginVerification(scope);
    if (token == null) return false;
    _manual[sessionId] = () => jar.endVerification(scope, token);
    try {
      final raw = await _invoke(sessionId, 'capturePage', {
        'mode': 'manual_verify',
        'sessionId': sessionId,
        'url': baseUrl.toString(),
        'proxyMode': direct ? 'direct' : 'custom',
        if (!direct) 'proxyUrl': proxy!.origin,
        'interactiveChallengeAllowed': true,
        'timeoutMs': timeout.inMilliseconds.clamp(10, 600000),
      });
      if (_disposed || !jar.endVerification(scope, token) || route.routeKey != scope.routeKey || raw is! Map ||
          raw['status'] != 'verified' || raw['userAgent'] is! String) {
        return false;
      }
      final rows = raw['cookies'];
      if (rows is! List || rows.length > 32) return false;
      final cookies = <StreamSessionCookie>[];
      for (final row in rows) {
        if (row is! Map) return false;
        final expires = row['expiresMs'];
        cookies.add(StreamSessionCookie(
          name: row['name'] as String, value: row['value'] as String,
          domain: row['domain'] as String, path: row['path'] as String,
          secure: row['secure'] as bool, httpOnly: row['httpOnly'] as bool,
          expiresAt: expires == null ? null : DateTime.fromMillisecondsSinceEpoch(expires as int, isUtc: true),
        ));
      }
      return jar.store(scope, verifiedUri: baseUrl, cookies: cookies, userAgent: raw['userAgent'] as String);
    } catch (_) {
      return false;
    } finally {
      _manual.remove(sessionId)?.call();
    }
  }

  Future<Object?> _handlePlatformCall(MethodCall call) async {
    if (_disposed) return null;
    final args = call.arguments;
    final map = args is Map ? args : const <Object?, Object?>{};
    final sessionId = map['sessionId']?.toString().trim() ?? '';
    if (sessionId.isEmpty) return null;
    if (call.method == 'challengeRequired') {
      final rawUrl = map['url']?.toString().trim() ?? '';
      final parsed = rawUrl.isEmpty ? null : Uri.tryParse(rawUrl);
      final safe = parsed == null || !StreamRuleUrlGuard.isSafeUri(parsed)
          ? null : parsed.hasQuery || parsed.hasFragment ? Uri.parse(parsed.origin) : parsed;
      _challengeController.add(
        WebViewChallengeEvent(sessionId: sessionId, url: safe, iframeDepth: _depth(map['iframeDepth'])),
      );
    } else if (call.method == 'challengeWindowClosed') {
      _challengeClosedController.add(sessionId);
    }
    return null;
  }

  @override
  Stream<WebViewChallengeEvent> get challengeRequired {
    return _challengeController.stream;
  }

  @override
  Stream<String> get challengeWindowClosed {
    return _challengeClosedController.stream;
  }

  static bool _validSessionId(String sessionId) =>
      sessionId.isNotEmpty &&
      sessionId.length <= 128 &&
      RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(sessionId);

  @override
  Future<void> prewarm() async {
    scheduleStartupWebViewSniffCleanupOnce();
    if (_disposed) return;
    try { await _channel.invokeMethod<Object?>('prewarm'); }
    on MissingPluginException { return; }
    on PlatformException { return; }
    catch (_) { return; }
  }

  WebViewSniffResult _logSniffError(WebViewSniffResult result) {
    if (!result.found) {
      recordWebViewSniffDiagnostic(
        operation: 'sniff', code: result.errorCode ?? 'unknown', iframeDepth: result.iframeDepth,
      );
    }
    return result;
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    if (!_validSessionId(request.sessionId)) {
      return _logSniffError(const WebViewSniffResult.error(errorCode: 'invalid_session'));
    }
    if (_invalidCustomProxy) {
      return _logSniffError(const WebViewSniffResult.error(errorCode: 'invalid_proxy', message: _proxyMessage));
    }
    final sniffScheme = request.url.scheme.toLowerCase();
    if ((sniffScheme != 'http' && sniffScheme != 'https') ||
        request.url.host.isEmpty ||
        request.url.userInfo.isNotEmpty ||
        _isBlockedWebViewHost(request.url.host)) {
      return _logSniffError(const WebViewSniffResult.error(errorCode: 'invalid_url'));
    }
    try {
      final raw = await _invoke(request.sessionId, 'sniffMediaPage', request.toChannelArguments());
      return _logSniffError(_parsePlatformResult(raw, request.excludedUrls));
    } on MissingPluginException {
      return _logSniffError(const WebViewSniffResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode, message: 'WebView2 runtime or host is unavailable',
      ));
    } on PlatformException catch (error) {
      return _logSniffError(WebViewSniffResult.error(errorCode: _formatPlatformErrorCode(error.code, null, null)));
    } catch (_) {
      return _logSniffError(const WebViewSniffResult.error(errorCode: 'platform_error'));
    }
  }

  static int? _depth(Object? raw) {
    final depth = raw is int ? raw : raw is String ? int.tryParse(raw) : null;
    return depth != null && depth >= 0 && depth <= 3 ? depth : null;
  }

  static WebViewSniffResult _parsePlatformResult(
    Object? raw,
    Set<String> excluded,
  ) {
    if (raw is! Map) {
      return const WebViewSniffResult.error(errorCode: 'invalid_response');
    }
    final status = raw['status']?.toString();
    final diagnostics = Map<String, Object>.unmodifiable({
      for (final key in [
        'iframeDiscovered',
        'framesCreated',
        'framesScriptable',
        'framesObserved',
        'framesRecursive',
        'frameFailures',
        'frameSamples',
        'scriptFailures',
        'videoElementCount',
        'blobCount',
        'mseCount',
        'srcObjectCount',
        'videoReadyState',
        'navigationEpoch',
        'originalStatus',
        'originalFrames',
        'followAttempted',
        'navigationCommitted',
        'candidateCount',
        'httpStatusCode',
      ])
        if (raw[key] is int) key: raw[key] as int,
      if (const {
        'no_video',
        'initializing',
        'paused',
        'observing',
        'play_started',
        'play_rejected',
        'activation_required',
      }.contains(raw['playback']))
        'playback': raw['playback'] as String,
    });
    if (status == 'found') {
      final seen = {...excluded};
      final valid = <WebViewSniffResult>[];
      final others = raw['candidates'];
      for (final item in [
        raw,
        if (others is List)
          ...others.whereType<Map<Object?, Object?>>().take(12),
      ]) {
        final status = item['httpStatus'];
        if (status != null && status != 200 && status != 206) continue;
        final url = item['mediaUrl']?.toString().trim() ?? '';
        if (!seen.add(url) || url.contains('#')) continue;
        final hint = switch (item['mediaKind']) {
          'dash' => 'application/dash+xml',
          'hls' => 'application/vnd.apple.mpegurl',
          'mp4' || 'webm' || 'flv' => 'video/mp4',
          _ => null,
        };
        final kind = classifyWebViewMediaUrl(url, contentType: hint);
        if (kind == null) continue;
        valid.add(
          WebViewSniffResult.found(
            iframeDepth: _depth(raw['iframeDepth']),
            mediaUrl: url,
            mediaKind: kind,
            headers: safeWebViewResponseHeaders(item['headers']),
          ),
        );
      }
      if (valid.isEmpty) {
        return WebViewSniffResult.error(errorCode: 'invalid_media_url', iframeDepth: _depth(raw['iframeDepth']));
      }
      final first = valid.first;
      return WebViewSniffResult.found(
        mediaUrl: first.mediaUrl,
        mediaKind: first.mediaKind,
        headers: first.headers,
        alternatives: List.unmodifiable(valid.skip(1)),
        diagnostics: diagnostics,
        iframeDepth: _depth(raw['iframeDepth']),
      );
    }
    final code = raw['errorCode']?.toString().trim();
    final webError = raw['web_error'];
    final httpStatus = raw['http_status'];
    final iframeDepth = _depth(raw['iframeDepth']);
    final resolvedCode = _formatPlatformErrorCode(code, webError, httpStatus);
    return WebViewSniffResult.error(
      errorCode: resolvedCode, diagnostics: diagnostics, iframeDepth: iframeDepth,
    );
  }

  WebViewPageResult _logPageError(WebViewPageResult result) {
    if (!result.ok) {
      recordWebViewSniffDiagnostic(
        operation: 'capturePage', code: result.errorCode ?? 'unknown', iframeDepth: result.iframeDepth,
      );
    }
    return result;
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    if (!_validSessionId(request.sessionId)) {
      return _logPageError(const WebViewPageResult.error(errorCode: 'invalid_session'));
    }
    if (_invalidCustomProxy) {
      return _logPageError(const WebViewPageResult.error(errorCode: 'invalid_proxy', message: _proxyMessage));
    }
    final captureScheme = request.url.scheme.toLowerCase();
    if ((captureScheme != 'http' && captureScheme != 'https') ||
        request.url.host.isEmpty ||
        request.url.userInfo.isNotEmpty ||
        _isBlockedWebViewHost(request.url.host)) {
      return _logPageError(const WebViewPageResult.error(errorCode: 'invalid_url'));
    }
    try {
      final raw = await _invoke(request.sessionId, 'capturePage', request.toChannelArguments());
      return _logPageError(_parsePlatformPageResult(raw));
    } on MissingPluginException {
      return _logPageError(const WebViewPageResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode, message: 'WebView2 runtime or host is unavailable',
      ));
    } on PlatformException catch (error) {
      return _logPageError(WebViewPageResult.error(errorCode: _formatPlatformErrorCode(error.code, null, null)));
    } catch (_) {
      return _logPageError(const WebViewPageResult.error(errorCode: 'platform_error'));
    }
  }

  static WebViewPageResult _parsePlatformPageResult(Object? raw) {
    if (raw is! Map) {
      return const WebViewPageResult.error(errorCode: 'invalid_response');
    }
    final depth = _depth(raw['iframeDepth']);
    final status = raw['status']?.toString();
    if (status == 'page') {
      final html = raw['html']?.toString() ?? '';
      final text = raw['bodyText']?.toString() ?? '';
      if (html.isEmpty && text.isEmpty) {
        return WebViewPageResult.error(errorCode: 'empty_page', iframeDepth: depth);
      }
      final finalRaw = raw['finalUrl']?.toString().trim() ?? '';
      final parsedFinal = finalRaw.isEmpty ? null : Uri.tryParse(finalRaw);
      final safeFinal =
          parsedFinal != null &&
              (parsedFinal.scheme.toLowerCase() == 'http' ||
                  parsedFinal.scheme.toLowerCase() == 'https') &&
              parsedFinal.host.isNotEmpty &&
              parsedFinal.userInfo.isEmpty
          ? parsedFinal
          : null;
      if (finalRaw.isNotEmpty &&
          (safeFinal == null || _isBlockedWebViewHost(safeFinal.host))) {
        return WebViewPageResult.error(errorCode: 'invalid_page_url', iframeDepth: depth);
      }
      final codeRaw = raw['httpStatusCode'] ?? raw['statusCode'];
      final statusCode = codeRaw is int
          ? codeRaw
          : int.tryParse(codeRaw?.toString() ?? '') ?? 0;
      if (raw['truncated'] == true) {
        return WebViewPageResult.error(errorCode: 'page_truncated', iframeDepth: depth, truncated: true,
            statusCode: statusCode, htmlLength: raw['htmlLength'] as int?);
      }
      return WebViewPageResult.page(
        iframeDepth: depth,
        html: html,
        text: text,
        finalUrl: safeFinal,
        statusCode: statusCode,
        truncated: raw['truncated'] == true,
        htmlLength: raw['htmlLength'] as int?,
      );
    }
    final code = raw['errorCode']?.toString().trim();
    final webError = raw['web_error'];
    final httpStatus = raw['http_status'];
    final resolvedCode = _formatPlatformErrorCode(code, webError, httpStatus);
    return WebViewPageResult.error(
      iframeDepth: depth,
      errorCode: resolvedCode,
      statusCode: (raw['httpStatusCode'] ?? httpStatus) as int? ?? 0,
      truncated: raw['truncated'] == true,
      htmlLength: raw['htmlLength'] as int?,
    );
  }

  static String _formatPlatformErrorCode(
    String? rawCode,
    Object? webError,
    Object? httpStatus,
  ) {
    final code = rawCode?.trim();
    if (code == null || code.isEmpty) return 'no_media';
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(code)) {
      return 'platform_error';
    }
    if (code != 'navigation_failed') return code;
    final parts = <String>[
      if (webError is int) 'web_error=$webError',
      if (httpStatus is int) 'http=$httpStatus',
    ];
    return parts.isEmpty
        ? 'navigation_failed'
        : 'navigation_failed(${parts.join(',')})';
  }

  @override
  Future<bool> showChallengeWindow(String sessionId) async {
    if (!_validSessionId(sessionId) || _disposed ||
        !identical(_routes[hostKey]?[sessionId], this)) {
      return false;
    }
    try {
      final shown = await _channel.invokeMethod<Object?>(
        'showChallengeWindow',
        <String, Object?>{'sessionId': sessionId},
      );
      if (shown == true && !_disposed) _windowShown.add(sessionId);
      return shown == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    if (!_validSessionId(sessionId) || !identical(_routes[hostKey]?[sessionId], this)) return;
    try {
      await _channel.invokeMethod<Object?>(
        'hideChallengeWindow',
        <String, Object?>{'sessionId': sessionId},
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  @override
  Future<void> cancelSession(String sessionId) async {
    if (!_validSessionId(sessionId)) return;
    final owner = _routes[hostKey]?[sessionId];
    if (!identical(owner, this)) return;
    _preparing[sessionId]?.cancel();
    _manual[sessionId]?.call();
    try {
      await _channel.invokeMethod<Object?>('cancelSession', <String, Object?>{
        'sessionId': sessionId,
      });
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }
}

/// One-shot background prewarm scheduler for the shared WebView2 environment.
final class WebViewPrewarmScheduler {
  static const String officialInstallerUrl = kWebView2BootstrapperUrl;
  static Future<WebView2RuntimeSummary> probeRuntime() async => (await probeWebView2Runtime()).toSummary();
  static Future<bool> openOfficialInstaller() => launchWebView2OfficialInstaller();
  static String get recentDiagnostics => formatWebViewSniffDiagnostics();

  Timer? _timer;
  bool _scheduled = false;
  final _cancelled = Completer<void>();

  void schedule(
    Future<void> Function() prewarm, {
    Duration delay = const Duration(seconds: 2),
    bool enabled = true,
  }) {
    if (!enabled || _scheduled) return;
    _scheduled = true;
    scheduleStartupWebViewSniffCleanupOnce();
    _timer = Timer(delay, () {
      _timer = null;
      if (prewarm is Future<void> Function([Future<void>?])) {
        unawaited(prewarm(_cancelled.future));
      } else {
        unawaited(prewarm());
      }
    });
  }

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    _timer?.cancel();
    _timer = null;
  }
}
