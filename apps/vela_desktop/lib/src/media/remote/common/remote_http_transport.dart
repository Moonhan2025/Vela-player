import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import '../../../quality/vela_http_client_factory.dart';
import 'package:vela_core/vela_core.dart';

import '../auth/safe_redirect_guard.dart';

final class RemoteHttpResponse {
  const RemoteHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.finalUri,
  });

  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final Uri finalUri;

  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);
}

final class RemoteHttpResult {
  const RemoteHttpResult({
    required this.report,
    this.response,
  });

  final ConnectionReport report;
  final RemoteHttpResponse? response;
}

/// Shared redirect-safe HTTP transport for remote metadata, discovery, and
/// reporting requests. Never uses `followRedirects = true`, rejects any
/// cross-origin redirect or HTTPS->HTTP downgrade, and applies [timeout] across
/// both headers and body streaming.
final class RemoteHttpTransport {
  const RemoteHttpTransport({
    http.Client Function()? createClient,
    this.timeout = const Duration(seconds: 8),
    this.maxRedirects = 5,
  }) : _createClient = createClient ?? VelaHttpClientFactory.privateMedia;

  final http.Client Function() _createClient;
  final Duration timeout;
  final int maxRedirects;

  static const _redirects = {301, 302, 303, 307, 308};
  static const _safeRedirectMethods = {'GET', 'HEAD', 'OPTIONS', 'PROPFIND'};
  static const _nonSecretHeaders = {
    'depth',
    'content-type',
    'accept',
    'user-agent',
  };
  static final _validRange = RegExp(r'^bytes=(?:\d+-\d*|-\d+)$');
  static final _validHeaderName = RegExp(r'^[a-zA-Z0-9-]+$');
  static final _unsafeHeaderValue = RegExp(r'[\x00-\x1f\x7f\\]');

  static bool _validateHeadersAndUri(Uri uri, Map<String, String> headers) {
    final secretHeaders = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.toLowerCase();
      if (!_validHeaderName.hasMatch(entry.key) ||
          entry.value.isEmpty ||
          _unsafeHeaderValue.hasMatch(entry.value)) {
        return false;
      }
      if (!_nonSecretHeaders.contains(lower)) {
        secretHeaders[entry.key] = entry.value;
      }
    }
    return SafeRedirectGuard.accepts(uri, secretHeaders);
  }

  Future<RemoteHttpResult> send({
    required String method,
    required Uri uri,
    required String serverName,
    Map<String, String> headers = const {},
    String? rangeHeader,
    Uint8List? bodyBytes,
    String? bodyText,
    Set<int> expectedStatuses = const {200},
    int maxResponseBytes = 32 * 1024 * 1024,
  }) async {
    final normalizedMethod = method.toUpperCase();
    if (rangeHeader != null && !_validRange.hasMatch(rangeHeader.trim())) {
      return RemoteHttpResult(
        report: ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        ),
      );
    }
    final client = _createClient();
    try {
      RemoteHttpResponse? responsePayload;
      final report = await safeConnectionReport(() async {
        var currentUri = uri;
        final visited = <Uri>{};
        for (var hop = 0; hop <= maxRedirects; hop++) {
          if (!_validateHeadersAndUri(currentUri, headers) ||
              !visited.add(currentUri)) {
            return ConnectionReport(
              status: ConnectionStatus.protocolError,
              serverName: serverName,
            );
          }

          final request = http.Request(normalizedMethod, currentUri)
            ..followRedirects = false
            ..headers.addAll(headers);
          if (rangeHeader != null) {
            request.headers['Range'] = rangeHeader.trim();
          }
          if (bodyBytes != null) {
            request.bodyBytes = bodyBytes;
          } else if (bodyText != null) {
            request.body = bodyText;
          }

          final streamed = await client.send(request).timeout(timeout);
          final status = streamed.statusCode;

          if (_redirects.contains(status)) {
            await streamed.stream.listen(null).cancel();
            final location = streamed.headers['location'];
            if (location == null || location.trim().isEmpty) {
              return ConnectionReport(
                status: ConnectionStatus.protocolError,
                serverName: serverName,
              );
            }
            final next = currentUri.resolve(location);
            if (!{'http', 'https'}.contains(next.scheme) ||
                next.origin != currentUri.origin ||
                (currentUri.scheme == 'https' && next.scheme != 'https')) {
              return ConnectionReport(
                status: ConnectionStatus.redirectedCrossOrigin,
                serverName: serverName,
              );
            }
            if (!_safeRedirectMethods.contains(normalizedMethod) &&
                status != 307 &&
                status != 308) {
              return ConnectionReport(
                status: ConnectionStatus.protocolError,
                serverName: serverName,
              );
            }
            currentUri = next;
            continue;
          }

          final collected = await _collectBytes(
            streamed.stream,
            maxBytes: maxResponseBytes,
          );
          if (expectedStatuses.contains(status)) {
            responsePayload = RemoteHttpResponse(
              statusCode: status,
              headers: streamed.headers,
              bodyBytes: collected,
              finalUri: currentUri,
            );
            return ConnectionReport(
              status: ConnectionStatus.ok,
              serverName: serverName,
            );
          }

          return ConnectionReport(
            status: mapHttpStatus(status),
            serverName: serverName,
          );
        }

        return ConnectionReport(
          status: ConnectionStatus.protocolError,
          serverName: serverName,
        );
      });

      return RemoteHttpResult(
        report: report,
        response: report.ok ? responsePayload : null,
      );
    } finally {
      client.close();
    }
  }

  Future<Uint8List> _collectBytes(
    http.ByteStream stream, {
    required int maxBytes,
  }) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream.timeout(timeout)) {
      if (builder.length + chunk.length > maxBytes) {
        throw const FormatException('Response payload exceeds limit');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  static ConnectionStatus mapHttpStatus(int statusCode) => switch (statusCode) {
    401 => ConnectionStatus.authFailed,
    403 => ConnectionStatus.forbidden,
    404 => ConnectionStatus.notFound,
    408 || 504 => ConnectionStatus.timeout,
    405 || 501 => ConnectionStatus.unsupported,
    _ => ConnectionStatus.protocolError,
  };
}
