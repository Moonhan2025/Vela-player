enum StreamCdnHeaderPolicy { full, noOrigin, bare }

/// Only the host and a successful stripping policy survive a request.
final class StreamCdnHeaderPolicyCache {
  static final shared = StreamCdnHeaderPolicyCache();
  final _policies = <String, StreamCdnHeaderPolicy>{};

  String _key(Uri uri) => uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  StreamCdnHeaderPolicy? lookup(Uri uri) => _policies[_key(uri)];
  void clear() => _policies.clear();

  /// Call only after the transport-specific header safety checks. Retry
  /// distinct header sets on 403 only. Never cache a request or its result.
  Future<({T value, Map<String, String> headers})> negotiate<T>(
    Uri uri,
    Map<String, String> safeHeaders,
    Future<T> Function(Map<String, String>) attempt,
    bool Function(Object) forbidden,
  ) async {
    final host = _key(uri);
    final preferred = _policies[host];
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
        return (value: value, headers: headers);
      } catch (error) {
        if (_policies[host] == policy) _policies.remove(host);
        if (!forbidden(error) || identical(headers, attempts.values.last.$2)) rethrow;
      }
    }
    throw StateError('No distinct CDN header policy');
  }
}
