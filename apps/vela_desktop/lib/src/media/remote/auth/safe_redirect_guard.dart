import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

/// Invoke *inside* withSecret / withEndpointCredential. Never stringify the
/// exception, its request, the endpoint or the borrowed bytes.
Future<ConnectionReport> safeConnectionReport(
  FutureOr<ConnectionReport> Function() action,
) async {
  try {
    return await action();
  } catch (error) {
    return ConnectionReport(status: switch (error) {
      TimeoutException() => ConnectionStatus.timeout,
      TlsException() => ConnectionStatus.tlsError,
      SocketException() || http.ClientException() => ConnectionStatus.unreachable,
      FormatException() || HttpException() => ConnectionStatus.protocolError,
      _ => ConnectionStatus.unknown,
    });
  }
}

final class RedirectDecision {
  const RedirectDecision._(this.report, this.target, this.anonymous);

  final ConnectionReport report;
  final Uri? target;

  /// Sticky, including when a redirect chain returns to the original origin.
  final bool anonymous;
}

/// Use one short-lived client per operation. The caller owns cancellation and
/// closes the client. No response headers, exceptions or body leave preflight.
final class SafeRedirectGuard {
  const SafeRedirectGuard(this.client, {
    this.timeout = const Duration(seconds: 8),
  });

  final http.Client client;
  final Duration timeout;
  static const _redirects = {301, 302, 303, 307, 308};
  static final _sensitive = RegExp(
    r'(?:password|passwd|token|cookies?|secret|api[-_]?key|authorization|'
    r'credential|auth|signature|sig|sessionid)\s*[:=/]|\b(?:basic|bearer)\s+'
    r'|[\x00-\x1f\x7f\\]|://[^/\s]*@',
    caseSensitive: false,
  );
  static final _encoded = RegExp(r'%[a-fA-F0-9]{2}');
  static final _parts = RegExp(
    r'(?:^|[,;]\s*)(?:[^=;,]+)=\s*"?([^";,]+)', caseSensitive: false,
  );

  static bool accepts(Uri uri, Map<String, String> headers) {
    if (!{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasFragment || uri.port <= 0 ||
        uri.port > 65535 || uri.host.contains('%')) {
      return false;
    }
    final secrets = <String>[];
    final names = <String>{};
    for (final entry in headers.entries) {
      if (!names.add(entry.key.toLowerCase()) ||
          !RegExp(r'^[a-zA-Z0-9-]+$').hasMatch(entry.key) ||
          const {'host', 'content-length', 'transfer-encoding', 'connection',
            'proxy-authorization', 'range'}.contains(entry.key.toLowerCase()) ||
          RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(entry.value)) {
        return false;
      }
      final value = entry.value;
      if (value.isEmpty) return false;
      secrets.add(value);
      if (entry.key.toLowerCase() == 'cookie' ||
          value.toLowerCase().startsWith('mediabrowser ')) {
        for (final match in _parts.allMatches(value)) {
          final part = match[1]!;
          if (part.length >= 8) secrets.add(part);
        }
      }
      if (value.toLowerCase().startsWith('basic ')) {
        final encoded = value.substring(6);
        secrets.add(encoded);
        try {
          final decoded = utf8.decode(base64Decode(encoded));
          secrets.add(decoded.substring(decoded.indexOf(':') + 1));
        } on FormatException {
          return false;
        }
      } else if (value.toLowerCase().startsWith('bearer ')) {
        secrets.add(value.substring(7));
      }
    }
    var text = uri.toString();
    for (var depth = 0; depth < 8; depth++) {
      if (_sensitive.hasMatch(text) ||
          secrets.any((s) => s.isNotEmpty && text.contains(s))) {
        return false;
      }
      if (!_encoded.hasMatch(text)) return true;
      try {
        text = Uri.decodeComponent(text);
      } catch (_) {
        return false;
      }
    }
    return false;
  }

  Future<RedirectDecision> preflight(Uri uri, {
    required Map<String, String> headers,
    bool allowPublicRedirect = false,
  }) => _get(uri, headers, allowPublicRedirect, null);

  /// Consume the very response that passed the guard. Subtitles always use
  /// strict 2A. No second GET and no forwarding to an untrusted origin.
  Future<ConnectionReport> download(Uri uri, {
    required Map<String, String> headers,
    required Future<void> Function(http.StreamedResponse) consume,
  }) async => (await _get(uri, headers, false, consume)).report;

  Future<RedirectDecision> _get(
    Uri uri,
    Map<String, String> headers,
    bool allowPublic,
    Future<void> Function(http.StreamedResponse)? consume,
  ) async {
    headers = Map.unmodifiable(headers);
    var crossed = false;
    Uri? target;
    final report = await safeConnectionReport(() async {
      final visited = <Uri>{};
      for (var hop = 0; hop <= 5; hop++) {
        if (!accepts(uri, headers) || !visited.add(uri) ||
            (crossed && (!allowPublic || uri.hasQuery))) {
          break;
        }
        final request = http.Request('GET', uri)..followRedirects = false;
        if (!crossed) request.headers.addAll(headers);
        if (consume == null) request.headers['Range'] = 'bytes=0-0';
        final response = await client.send(request).timeout(timeout);
        final status = response.statusCode;
        if (_redirects.contains(status)) {
          await response.stream.listen(null).cancel();
          final location = response.headers['location'];
          if (location == null || location.trim().isEmpty) break;
          final next = uri.resolve(location);
          if (!{'http', 'https'}.contains(next.scheme) ||
              next.origin != uri.origin) {
            crossed = true;
          }
          if (uri.scheme == 'https' && next.scheme != 'https') break;
          uri = next;
          continue;
        }
        final mime = response.headers['content-type']?.toLowerCase() ?? '';
        final success = consume == null ? status == 200 || status == 206 : status == 200;
        if (success && !mime.contains('html') &&
            (!crossed || mime.startsWith('video/') ||
                mime.startsWith('application/octet-stream'))) {
          if (consume == null) {
            await response.stream.listen(null).cancel();
          } else {
            await consume(response);
          }
          target = uri;
          return ConnectionReport(status: ConnectionStatus.ok);
        }
        await response.stream.listen(null).cancel();
        return ConnectionReport(status: switch (status) {
          401 || 403 => ConnectionStatus.authFailed,
          404 => ConnectionStatus.notFound,
          _ => ConnectionStatus.protocolError,
        });
      }
      return ConnectionReport(status: ConnectionStatus.protocolError);
    });
    return RedirectDecision._(
      crossed && !report.ok
          ? ConnectionReport(status: ConnectionStatus.redirectedCrossOrigin)
          : report,
      target, crossed || headers.isEmpty,
    );
  }
}
