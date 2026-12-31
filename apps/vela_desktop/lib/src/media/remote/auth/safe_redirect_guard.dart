import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:vela_core/vela_core.dart';

import 'stream_transport/transport_types.dart' show StreamAddressPolicy;

/// Diagnostic only. The transport still validates and pins the entire answer.
enum RestrictedAddressReason {
  fakeIpDns('检测到代理或虚拟网卡合成 IP（Fake-IP），安全策略已拦截测活。请在代理中为该域名关闭合成解析，或改用跟随系统代理。'),
  privateNetwork('目标包含私网、回环或保留地址，安全策略已拦截测活。请检查站点地址和 DNS 设置。');

  const RestrictedAddressReason(this.message);
  final String message;

  static RestrictedAddressReason classify(List<InternetAddress> addresses) {
    if (addresses.any(
          (ip) =>
              ip.type == InternetAddressType.IPv4 &&
              StreamAddressPolicy.isTunFakeIpAddress(ip),
        ) &&
        addresses.every(StreamAddressPolicy.isTunFakeIpAddress)) {
      return fakeIpDns;
    }
    return privateNetwork;
  }
}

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

  static bool accepts(
    Uri uri,
    Map<String, String> headers, {
    bool allowSensitiveQuery = false,
  }) {
    if (!{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasFragment || uri.port <= 0 ||
        uri.port > 65535 || uri.host.contains('%')) {
      return false;
    }
    final secrets = <String>[];
    final shortSecrets = <String>{};
    final numericPasswords = <String>{};
    void addCredential(String value) {
      if (value.length >= 8) {
        secrets.add(value);
      } else if (value.isNotEmpty) {
        shortSecrets.add(value);
      }
    }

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
      // Context headers can be prefixes of the target URI. Unknown
      // headers remain confidential by default, including custom API keys.
      final context = const {'referer', 'origin', 'user-agent', 'accept',
        'accept-language', 'accept-encoding', 'content-type'}.contains(entry.key.toLowerCase());
      if (context && !_sensitive.hasMatch(value)) continue;
      if (entry.key.toLowerCase() == 'x-emby-token' ||
          entry.key.toLowerCase() == 'x-mediabrowser-token') {
        addCredential(value);
      } else {
        secrets.add(value);
      }
      if (entry.key.toLowerCase() == 'cookie' ||
          value.toLowerCase().startsWith('mediabrowser ')) {
        for (final match in _parts.allMatches(value)) {
          final part = match[1]!;
          if (entry.key.toLowerCase() == 'cookie') {
            addCredential(part);
          } else if (part.length >= 8) {
            secrets.add(part);
          }
        }
      }
      if (value.toLowerCase().startsWith('basic ')) {
        final encoded = value.substring(6);
        addCredential(encoded);
        try {
          final decoded = utf8.decode(base64Decode(encoded));
          final password = decoded.substring(decoded.indexOf(':') + 1);
          if (RegExp(r'^[0-9]$').hasMatch(password)) {
            numericPasswords.add(password);
          } else {
            addCredential(password);
          }
        } on FormatException {
          return false;
        }
      } else if (value.toLowerCase().startsWith('bearer ')) {
        addCredential(value.substring(7).trim());
      }
    }
    var text = uri.toString();
    for (var depth = 0; depth < 8; depth++) {
      final queryStart = text.indexOf('?');
      final sensitiveText = allowSensitiveQuery && queryStart >= 0
          ? text.substring(0, queryStart)
          : text;
      if (_sensitive.hasMatch(sensitiveText) ||
          secrets.any((s) => s.isNotEmpty && text.contains(s))) {
        return false;
      }
      // Short credentials can be part of a legitimate host, port or filename.
      // Still reject exact query values, including at each URL decoding layer.
      if (queryStart >= 0 && (shortSecrets.isNotEmpty || numericPasswords.isNotEmpty)) {
        // Match with delimiters intact. A decoded credential can itself
        // contain '&', so splitting into fields first could hide a leak.
        final query = '&${text.substring(queryStart + 1)}&';
        bool containsValue(String q) {
          if (shortSecrets.any(
            (secret) => q.contains('=$secret&') || q.contains('&$secret&'),
          )) {
            return true;
          }
          // A one-digit Basic password often equals the season number.
          // Keep rejecting the same value in every other parameter.
          return numericPasswords.any((digit) => q.split('&').any((field) =>
              field == digit ||
              (field.endsWith('=$digit') && field != 'season=$digit')));
        }
        if (containsValue(query) ||
            (query.contains('+') && containsValue(query.replaceAll('+', ' ')))) {
          return false;
        }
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
    bool Function(Uri)? matchesVersion,
  }) => _get(uri, headers, allowPublicRedirect, null, matchesVersion);

  /// Consume the very response that passed the guard. Subtitles always use
  /// strict 2A. No second GET and no forwarding to an untrusted origin.
  Future<ConnectionReport> download(Uri uri, {
    required Map<String, String> headers,
    required Future<void> Function(http.StreamedResponse) consume,
  }) async => (await _get(uri, headers, false, consume, null)).report;

  Future<RedirectDecision> _get(
    Uri uri,
    Map<String, String> headers,
    bool allowPublic,
    Future<void> Function(http.StreamedResponse)? consume,
    bool Function(Uri)? matchesVersion,
  ) async {
    headers = Map.unmodifiable(headers);
    var crossed = false;
    Uri? target;
    final report = await safeConnectionReport(() async {
      final visited = <Uri>{};
      for (var hop = 0; hop <= 5; hop++) {
        if (!accepts(
              uri,
              headers,
              allowSensitiveQuery: crossed && allowPublic,
            ) ||
            !visited.add(uri) ||
            (crossed && !allowPublic)) {
          break;
        }
        if (matchesVersion != null && !matchesVersion(uri)) {
          return ConnectionReport(status: ConnectionStatus.unsupported);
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
          401 => ConnectionStatus.authFailed,
          403 => ConnectionStatus.forbidden,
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
