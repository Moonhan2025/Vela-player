import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'remote/auth/stream_transport.dart';
import 'stream_rule_adapter.dart';

const String kWebViewRuntimeMissingErrorCode = 'webview_runtime_missing';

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

@immutable
final class WebViewSniffRequest {
  const WebViewSniffRequest({
    required this.sessionId,
    required this.url,
    this.headers = const <String, String>{},
    this.excludedUrls = const {},
    this.timeoutMs = 30000,
    this.interactiveChallengeAllowed = true,
  });

  final String sessionId;
  final Uri url;
  final Map<String, String> headers;
  final Set<String> excludedUrls;
  final int timeoutMs;
  final bool interactiveChallengeAllowed;

  Map<String, Object?> toChannelArguments() => <String, Object?>{
    'sessionId': sessionId,
    'url': url.toString(),
    'headers': sanitizeWebViewSniffHeaders(headers),
    'excludedUrls': excludedUrls.take(32).toList(),
    'initialTimeoutMs': (timeoutMs * 3 ~/ 4).clamp(10, 18000),
    'timeoutMs': timeoutMs,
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
  }) : status = 'found',
       errorCode = null,
       errorMessage = null;

  const WebViewSniffResult.error({
    required this.errorCode,
    String? message,
    this.iframeDepth,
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
    this.interactiveChallengeAllowed = true,
  });

  final String sessionId;
  final Uri url;
  final Map<String, String> headers;
  final int timeoutMs;
  final bool interactiveChallengeAllowed;

  Map<String, Object?> toChannelArguments() => <String, Object?>{
    'sessionId': sessionId,
    'url': url.toString(),
    'headers': sanitizeWebViewSniffHeaders(headers),
    'timeoutMs': timeoutMs,
    'interactiveChallengeAllowed': interactiveChallengeAllowed,
    'initialTimeoutMs': (timeoutMs * 2 ~/ 3).clamp(10, 9000),
    'captureHtml': true,
  };
}

@immutable
final class WebViewPageResult {
  const WebViewPageResult.page({
    required this.html,
    required this.text,
    this.finalUrl,
    this.statusCode = 200,
  }) : status = 'page',
       errorCode = null,
       errorMessage = null;

  const WebViewPageResult.error({required this.errorCode, String? message})
    : status = 'error',
      html = null,
      text = null,
      finalUrl = null,
      statusCode = 0,
      errorMessage = message;

  final String status;
  final String? html;
  final String? text;
  final Uri? finalUrl;
  final int statusCode;
  final String? errorCode;
  final String? errorMessage;

  bool get ok => status == 'page' && (html != null || text != null);

  @override
  String toString() =>
      'WebViewPageResult(status: $status, errorCode: $errorCode)';
}

@immutable
final class WebViewChallengeEvent {
  const WebViewChallengeEvent({required this.sessionId, this.url});

  final String sessionId;
  final Uri? url;

  @override
  String toString() => 'WebViewChallengeEvent(sessionId: $sessionId)';
}

typedef WebViewChallengeCallback = FutureOr<void> Function(
  WebViewChallengeEvent event,
);

abstract class StreamWebViewSniffer {
  Stream<WebViewChallengeEvent> get challengeRequired =>
      const Stream<WebViewChallengeEvent>.empty();

  Stream<String> get challengeWindowClosed => const Stream<String>.empty();

  Future<void> prewarm() async {}

  Future<WebViewSniffResult> sniff(WebViewSniffRequest request);

  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async =>
      const WebViewPageResult.error(errorCode: 'page_capture_unsupported');

  Future<bool> showChallengeWindow(String sessionId);

  Future<void> hideChallengeWindow(String sessionId);

  Future<void> cancelSession(String sessionId);
}

final class MethodChannelWebViewSniffer extends StreamWebViewSniffer {
  MethodChannelWebViewSniffer({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('vela/webview_sniffer');

  final MethodChannel _channel;
  final StreamController<WebViewChallengeEvent> _challengeController =
      StreamController<WebViewChallengeEvent>.broadcast();
  final StreamController<String> _challengeClosedController =
      StreamController<String>.broadcast();
  bool _handlerInstalled = false;
  bool _disposed = false;
  Future<void>? _disposeFuture;

  Future<void> dispose() => _disposeFuture ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _handlerInstalled = false;
    try {
      _channel.setMethodCallHandler(null);
    } catch (_) {}
    await Future.wait<void>(<Future<void>>[
      _challengeController.close(),
      _challengeClosedController.close(),
    ]);
  }

  void _ensureHandler() {
    if (_handlerInstalled || _disposed) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler(_handlePlatformCall);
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
      _challengeController.add(
        WebViewChallengeEvent(sessionId: sessionId, url: parsed),
      );
    } else if (call.method == 'challengeWindowClosed') {
      _challengeClosedController.add(sessionId);
    }
    return null;
  }

  @override
  Stream<WebViewChallengeEvent> get challengeRequired {
    _ensureHandler();
    return _challengeController.stream;
  }

  @override
  Stream<String> get challengeWindowClosed {
    _ensureHandler();
    return _challengeClosedController.stream;
  }

  static bool _validSessionId(String sessionId) =>
      sessionId.isNotEmpty &&
      sessionId.length <= 128 &&
      RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(sessionId);

  @override
  Future<void> prewarm() async {
    if (_disposed) return;
    try {
      await _channel.invokeMethod<Object?>('prewarm');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    } catch (_) {
      return;
    }
  }

  @override
  Future<WebViewSniffResult> sniff(WebViewSniffRequest request) async {
    if (!_validSessionId(request.sessionId)) {
      return const WebViewSniffResult.error(errorCode: 'invalid_session');
    }
    final sniffScheme = request.url.scheme.toLowerCase();
    if ((sniffScheme != 'http' && sniffScheme != 'https') ||
        request.url.host.isEmpty ||
        request.url.userInfo.isNotEmpty ||
        _isBlockedWebViewHost(request.url.host)) {
      return const WebViewSniffResult.error(errorCode: 'invalid_url');
    }
    try {
      final raw = await _channel.invokeMethod<Object?>(
        'sniffMediaPage',
        request.toChannelArguments(),
      );
      return _parsePlatformResult(raw, request.excludedUrls);
    } on MissingPluginException {
      return const WebViewSniffResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode,
        message: 'WebView2 runtime or host is unavailable',
      );
    } on PlatformException catch (error) {
      return WebViewSniffResult.error(
        errorCode: _formatPlatformErrorCode(error.code, null, null),
      );
    } catch (_) {
      return const WebViewSniffResult.error(errorCode: 'platform_error');
    }
  }

  static WebViewSniffResult _parsePlatformResult(
    Object? raw,
    Set<String> excluded,
  ) {
    if (raw is! Map) {
      return const WebViewSniffResult.error(errorCode: 'invalid_response');
    }
    final status = raw['status']?.toString();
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
            mediaUrl: url,
            mediaKind: kind,
            headers: safeWebViewResponseHeaders(item['headers']),
          ),
        );
      }
      if (valid.isEmpty) {
        return const WebViewSniffResult.error(errorCode: 'invalid_media_url');
      }
      final first = valid.first;
      return WebViewSniffResult.found(
        mediaUrl: first.mediaUrl,
        mediaKind: first.mediaKind,
        headers: first.headers,
        alternatives: List.unmodifiable(valid.skip(1)),
        iframeDepth: raw['iframeDepth'] as int?,
      );
    }
    final code = raw['errorCode']?.toString().trim();
    final webError = raw['web_error'];
    final httpStatus = raw['http_status'];
    final iframeDepthRaw = raw['iframeDepth'];
    final iframeDepth = iframeDepthRaw is int
        ? iframeDepthRaw
        : int.tryParse(iframeDepthRaw?.toString() ?? '');
    final resolvedCode = _formatPlatformErrorCode(code, webError, httpStatus);
    return WebViewSniffResult.error(
      errorCode: resolvedCode,

      iframeDepth: iframeDepth,
    );
  }

  @override
  Future<WebViewPageResult> capturePage(WebViewPageRequest request) async {
    if (!_validSessionId(request.sessionId)) {
      return const WebViewPageResult.error(errorCode: 'invalid_session');
    }
    final captureScheme = request.url.scheme.toLowerCase();
    if ((captureScheme != 'http' && captureScheme != 'https') ||
        request.url.host.isEmpty ||
        request.url.userInfo.isNotEmpty ||
        _isBlockedWebViewHost(request.url.host)) {
      return const WebViewPageResult.error(errorCode: 'invalid_url');
    }
    try {
      final raw = await _channel.invokeMethod<Object?>(
        'capturePage',
        request.toChannelArguments(),
      );
      return _parsePlatformPageResult(raw);
    } on MissingPluginException {
      return const WebViewPageResult.error(
        errorCode: kWebViewRuntimeMissingErrorCode,
        message: 'WebView2 runtime or host is unavailable',
      );
    } on PlatformException catch (error) {
      return WebViewPageResult.error(
        errorCode: _formatPlatformErrorCode(error.code, null, null),
      );
    } catch (_) {
      return const WebViewPageResult.error(errorCode: 'platform_error');
    }
  }

  static WebViewPageResult _parsePlatformPageResult(Object? raw) {
    if (raw is! Map) {
      return const WebViewPageResult.error(errorCode: 'invalid_response');
    }
    final status = raw['status']?.toString();
    if (status == 'page') {
      final html = raw['html']?.toString() ?? '';
      final text = raw['bodyText']?.toString() ?? '';
      if (html.isEmpty && text.isEmpty) {
        return const WebViewPageResult.error(errorCode: 'empty_page');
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
      final codeRaw = raw['statusCode'];
      final statusCode = codeRaw is int
          ? codeRaw
          : int.tryParse(codeRaw?.toString() ?? '') ?? 200;
      return WebViewPageResult.page(
        html: html,
        text: text,
        finalUrl: safeFinal,
        statusCode: statusCode,
      );
    }
    final code = raw['errorCode']?.toString().trim();
    final webError = raw['web_error'];
    final httpStatus = raw['http_status'];
    final resolvedCode = _formatPlatformErrorCode(code, webError, httpStatus);
    return WebViewPageResult.error(errorCode: resolvedCode);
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
    if (!_validSessionId(sessionId)) return false;
    try {
      final shown = await _channel.invokeMethod<Object?>(
        'showChallengeWindow',
        <String, Object?>{'sessionId': sessionId},
      );
      return shown == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<void> hideChallengeWindow(String sessionId) async {
    if (!_validSessionId(sessionId)) return;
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
  Timer? _timer;
  bool _scheduled = false;

  void schedule(
    Future<void> Function() prewarm, {
    Duration delay = const Duration(seconds: 2),
    bool enabled = true,
  }) {
    if (!enabled || _scheduled) return;
    _scheduled = true;
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(prewarm());
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
  }
}
