import 'dart:convert';
import 'dart:math';

import 'stream_transport.dart';

enum StreamCdnHeaderPolicy { full, noOrigin, bare }

/// Only the host and a successful stripping policy survive a request.
final class StreamCdnHeaderPolicyCache {
  static final shared = StreamCdnHeaderPolicyCache();
  final _policies = <String, StreamCdnHeaderPolicy>{};

  String _key(Uri uri) =>
      uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  StreamCdnHeaderPolicy? lookup(Uri uri) => _policies[_key(uri)];
  void clear() => _policies.clear();

  /// Call only after the transport-specific header safety checks. Retry
  /// distinct header sets on 403 only. Never cache a request or its result.
  Future<({T value, Map<String, String> headers})> negotiate<T>(
    Uri uri,
    Map<String, String> safeHeaders,
    Future<T> Function(Map<String, String>) attempt,
    bool Function(Object) forbidden, {
    StreamCdnHeaderPolicy? initialPolicy,
    void Function(StreamCdnHeaderPolicy)? onSuccess,
  }) async {
    final host = _key(uri);
    final preferred = initialPolicy ?? _policies[host];
    final attempts = <int, (StreamCdnHeaderPolicy, Map<String, String>)>{};
    for (final policy in [?preferred, ...StreamCdnHeaderPolicy.values]) {
      final headers = Map.of(safeHeaders);
      headers.removeWhere((key, _) {
        final name = key.trim().toLowerCase();
        return policy != StreamCdnHeaderPolicy.full && name == 'origin' ||
            policy == StreamCdnHeaderPolicy.bare && name == 'referer';
      });
      // Each policy removes a superset of the previous fields.
      attempts.putIfAbsent(headers.length, () => (policy, headers));
    }
    for (final (policy, headers) in attempts.values) {
      try {
        final value = await attempt(headers);
        if (attempts.length > 1) {
          _policies.remove(host);
          if (_policies.length >= 256) _policies.remove(_policies.keys.first);
          _policies[host] = policy;
        }
        onSuccess?.call(policy);
        return (value: value, headers: headers);
      } catch (error) {
        if (_policies[host] == policy) _policies.remove(host);
        if (!forbidden(error) || identical(headers, attempts.values.last.$2)) {
          rethrow;
        }
      }
    }
    throw StateError('No distinct CDN header policy');
  }
}

/// Per-lease transport adapter. Only the policy enum enters the shared cache.
/// The caller scopes headers to the resource origin before negotiation.
final class StreamCdnTransport {
  const StreamCdnTransport(this.transport);
  final StreamTransport transport;

  Future<StreamFetchResult> get(
    Uri uri, {
    required Map<String, String> headers,
    required int maxBytes,
    required StreamRequestCancellation cancellation,
    required bool allowSensitiveQuery,
  }) => fetch(
    uri,
    headers,
    cancellation,
    (h) => transport.get(
      uri,
      headers: h,
      maxBytes: maxBytes,
      cancellation: cancellation,
      allowSensitiveQuery: allowSensitiveQuery,
    ),
  );

  Future<StreamFetchResult> getRange(
    Uri uri, {
    required Map<String, String> headers,
    required int maxBytes,
    required StreamRequestCancellation cancellation,
    required bool allowSensitiveQuery,
    required int start,
    required int end,
  }) => fetch(
    uri,
    headers,
    cancellation,
    (h) => transport.getRange(
      uri,
      start: start,
      end: end,
      headers: h,
      maxBytes: maxBytes,
      cancellation: cancellation,
      allowSensitiveQuery: allowSensitiveQuery,
    ),
  );

  static Future<StreamFetchResult> fetch(
    Uri uri,
    Map<String, String> headers,
    StreamRequestCancellation cancellation,
    Future<StreamFetchResult> Function(Map<String, String>) send,
  ) async {
    try {
      final negotiated = await StreamCdnHeaderPolicyCache.shared.negotiate(
        uri,
        headers,
        (h) async {
          if (cancellation.isCancelled) {
            throw const StreamFetchResult.failure(StreamFetchStatus.cancelled);
          }
          final result = await send(h);
          final response = result.response;
          if (!result.ok || response == null) throw result;
          if (cancellation.isCancelled || !validResource(response)) {
            throw const StreamFetchResult.failure(
              StreamFetchStatus.protocolError,
            );
          }
          return result;
        },
        (e) =>
            !cancellation.isCancelled &&
            e is StreamFetchResult &&
            e.status == StreamFetchStatus.httpError &&
            e.statusCode == 403,
      );
      return negotiated.value;
    } on StreamFetchResult catch (failure) {
      return failure;
    }
  }

  static bool validResource(StreamFetchResponse response) {
    final type =
        response.headers['content-type']
            ?.split(';')
            .first
            .trim()
            .toLowerCase() ??
        '';
    final bytes = response.bodyBytes;
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        bytes.isEmpty ||
        type == 'text/html' ||
        type.endsWith('xml') ||
        type.endsWith('json')) {
      return false;
    }
    final start = utf8
        .decode(bytes.take(128).toList(), allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    if (start.startsWith('access denied') ||
        start.startsWith('forbidden') ||
        start.startsWith('unauthorized') ||
        start.startsWith('<?xml') ||
        start.startsWith('<html') ||
        start.startsWith('<!doctype') ||
        RegExp(r'^(?:\{\s*"|\[\s*\{)').hasMatch(start)) {
      return false;
    }
    return true;
  }

  Future<StreamRangeOpenResult> open(
    Uri uri,
    Map<String, String> headers,
    StreamRequestCancellation cancellation,
    int start,
    int end, {
    bool sequential = false,
    StreamCdnHeaderPolicy? initialPolicy,
    void Function(StreamCdnHeaderPolicy)? onSuccess,
  }) async {
    try {
      final result = await StreamCdnHeaderPolicyCache.shared.negotiate(
        uri,
        headers,
        (h) async {
          final result = await transport.openRange(
            uri,
            start: start,
            end: end,
            headers: h,
            maxBytes: end - start + 1,
            cancellation: cancellation,
            allowSequential: sequential,
            allowShorterRange: true,
            allowSensitiveQuery: true,
          );
          if (!result.ok) throw result;
          return result;
        },
        (e) =>
            !cancellation.isCancelled &&
            e is StreamRangeOpenResult &&
            e.status == StreamFetchStatus.httpError &&
            e.statusCode == 403,
        initialPolicy: initialPolicy,
        onSuccess: onSuccess,
      );
      return result.value;
    } on StreamRangeOpenResult catch (failure) {
      return failure;
    }
  }

  /// openRange needs a known length. For small chunked 200s only, obtain
  /// exact length through the same bounded, policy-checked transport.
  Future<StreamRangeOpenResponse?> chunked(
    Uri uri,
    Map<String, String> headers,
    StreamRequestCancellation? cancellation,
  ) async {
    final result = await get(
      uri,
      headers: headers,
      cancellation: cancellation ?? StreamRequestCancellation(),
      allowSensitiveQuery: true,
      maxBytes: min(transport.maxResponseBytes, 8 * 1024 * 1024),
    );
    final response = result.response;
    final encoding = response?.headers['transfer-encoding'];
    if (response == null ||
        response.statusCode != 200 ||
        encoding?.split(',').last.trim().toLowerCase() != 'chunked' ||
        response.headers.containsKey('content-range') ||
        response.headers.containsKey('content-length') ||
        !validResource(response)) {
      return null;
    }
    final bytes = response.bodyBytes;
    return StreamRangeOpenResponse(
      statusCode: 200,
      headers: response.headers,
      body: Stream.value(bytes),
      rangeStart: 0,
      rangeEnd: bytes.length - 1,
      totalBytes: bytes.length,
    );
  }
}
