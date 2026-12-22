import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'stream_rule_adapter.dart';

typedef StreamSessionScope = ({
  String ruleId,
  String ruleRevision,
  String origin,
  Object routeKey,
  int networkRevision,
});

final class StreamSessionCookie {
  const StreamSessionCookie({
    required this.name,
    required this.value,
    required this.domain,
    required this.path,
    required this.secure,
    required this.httpOnly,
    this.expiresAt,
  });

  final String name, value, domain, path;
  final bool secure, httpOnly;
  final DateTime? expiresAt;
}

// The transport gets a short-lived read-only map. Never interpolate its contents.
final class _Headers extends UnmodifiableMapView<String, String> {
  _Headers(super.map);

  @override
  String toString() => 'StreamSessionHeaders(redacted)';
}

typedef _Entry = ({
  int version,
  Duration deadline,
  String agent,
  List<({StreamSessionCookie cookie, Duration deadline})> cookies,
});

/// Process-local. Call only at the final, uncrossed hop after route resolution.
final class StreamSessionCookieJar {
  StreamSessionCookieJar({Duration Function()? monotonicNow})
      : _now = monotonicNow ?? _clock();

  static Duration Function() _clock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  final Duration Function() _now;
  final _entries = <StreamSessionScope, _Entry>{};
  int _sequence = 0;
  bool _disposed = false;
  // Guard in-flight manual results even when the scope has no stored cookies.
  final _pending = <StreamSessionScope, Object>{};

  Object? beginVerification(StreamSessionScope scope) {
    if (_disposed || _pending.isNotEmpty) return null;
    return _pending[scope] = Object();
  }

  bool endVerification(StreamSessionScope scope, Object token) {
    if (!identical(_pending[scope], token)) return false;
    _pending.remove(scope);
    return true;
  }

  static final _controls = RegExp(r'[\x00-\x1f\x7f-\x9f]');
  static final _token = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");
  static final _cookieValue = RegExp(r'^[\x21\x23-\x2b\x2d-\x3a\x3c-\x5b\x5d-\x7e]*$');
  static final _label = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');

  // WebView2's CookieManager already applies browser public-suffix policy.
  // Reject ambiguous domains again before admitting its filtered result.
  static bool _matchesDomain(String host, String raw) {
    final domain = (raw.startsWith('.') ? raw.substring(1) : raw).toLowerCase();
    if (domain.length > 253 || host.endsWith('.') ||
        (host != domain && !host.endsWith('.$domain'))) {
      return false;
    }
    if (InternetAddress.tryParse(host) != null) return host == domain && !raw.startsWith('.');
    final labels = domain.split('.');
    if (labels.length < 2 || !labels.every(_label.hasMatch)) return false;
    if (labels.length == 2 && labels.last.length == 2 &&
        const {'ac', 'co', 'com', 'edu', 'go', 'gov', 'mil', 'net', 'ne', 'org', 'or',
          'id', 'asn', 'gen', 'gr', 'lg', 'nom', 'sch', 'school', 'biz', 'info',
          'firm', 'ind', 'ad', 'ed', 'geo', 'res', 'web', 'gob'}.contains(labels.first)) {
      return false;
    }
    if (host != domain) {
      if (host != 'www.$domain') return false;
      // Exactly one registrant label above an explicitly supported suffix.
      final suffix = labels.skip(1).join('.');
      if (!const {'com', 'net', 'org', 'tv', 'cc', 'me', 'io', 'xyz', 'top',
          'vip', 'fun', 'site', 'app', 'dev', 'icu', 'cn', 'jp', 'tw', 'hk', 'uk',
          'co.uk', 'org.uk', 'com.cn',
          'com.hk', 'com.tw', 'ne.jp', 'co.jp', 'org.cn', 'net.cn'}.contains(suffix)) {
        return false;
      }
    }
    return !const {'uk.com', 'us.com', 'eu.com', 'gb.com', 'uk.net', 'gb.net', 'jp.net', 'k12.ca.us', 'github.io', 'appspot.com', 'pages.dev', 'workers.dev', 'vercel.app',
      'netlify.app', 'cloudfront.net', 'azurewebsites.net', 'blogspot.com', 'herokuapp.com',
      's3.amazonaws.com'}.contains(domain);
  }

  static bool _matchesOrigin(StreamSessionScope scope, Uri uri) =>
      uri.scheme == 'https' && !uri.hasFragment && !uri.host.endsWith('.') &&
      StreamRuleUrlGuard.isSafeUri(uri) && uri.origin == scope.origin;

  static bool _matchesPath(String path, Uri uri) {
    final target = uri.path.isEmpty ? '/' : uri.path;
    return path.startsWith('/') && (path == target ||
        (target.startsWith(path) && (path.endsWith('/') || target[path.length] == '/')));
  }

  bool store(
    StreamSessionScope scope, {
    required Uri verifiedUri,
    required List<StreamSessionCookie> cookies,
    required String userAgent,
  }) {
    if (_disposed || !_matchesOrigin(scope, verifiedUri) ||
        scope.ruleId.isEmpty || scope.ruleRevision.isEmpty ||
        cookies.isEmpty || cookies.length > 32 ||
        userAgent.trim().isEmpty || _controls.hasMatch(userAgent) ||
        utf8.encode(userAgent).length > 1024) {
      return false;
    }
    final now = _now();
    final wall = DateTime.now();
    final deadline = now + const Duration(minutes: 10);
    final accepted = <({StreamSessionCookie cookie, Duration deadline})>[];
    final seen = <(String, String)>{};
    var bytes = 0;
    for (final c in cookies) {
      if (!_matchesDomain(verifiedUri.host, c.domain) || !_matchesPath(c.path, verifiedUri) ||
          !_token.hasMatch(c.name) || !_cookieValue.hasMatch(c.value) ||
          _controls.hasMatch(c.path)) {
        continue;
      }
      final expires = c.expiresAt;
      final until = expires == null ? deadline : now + expires.difference(wall);
      if (until <= now) continue;
      if (!seen.add((c.name, c.path))) return false;
      bytes += utf8.encode('${c.name}=${c.value}').length + (accepted.isEmpty ? 0 : 2);
      if (bytes > 4096) return false;
      accepted.add((cookie: c, deadline: until < deadline ? until : deadline));
    }
    if (accepted.isEmpty) return false;
    accepted.sort((a, b) => b.cookie.path.length.compareTo(a.cookie.path.length));
    _pending.remove(scope);
    _entries.remove(scope);
    if (_entries.length >= 16) _entries.remove(_entries.keys.first);
    _entries[scope] = (version: ++_sequence, deadline: deadline, cookies: accepted, agent: userAgent);
    return true;
  }

  int? versionFor(StreamSessionScope scope) => _entries[scope]?.version;

  Map<String, String> headersFor(StreamSessionScope scope, Uri target) {
    if (!_matchesOrigin(scope, target)) return const {};
    final entry = _entries[scope];
    if (entry == null) return const {};
    final now = _now();
    final wall = DateTime.now();
    entry.cookies.removeWhere((item) => now >= item.deadline ||
        (item.cookie.expiresAt?.isAfter(wall) == false));
    if (now >= entry.deadline || entry.cookies.isEmpty) {
      _entries.remove(scope);
      return const {};
    }
    final pairs = <String>[];
    for (final item in entry.cookies) {
      final c = item.cookie;
      if ((c.secure && target.scheme != 'https') || !_matchesPath(c.path, target)) continue;
      pairs.add('${c.name}=${c.value}');
    }
    if (pairs.isEmpty) return const {};
    _entries.remove(scope);
    _entries[scope] = entry;
    return _Headers({'Cookie': pairs.join('; '), 'User-Agent': entry.agent});
  }

  void invalidate(StreamSessionScope scope, {int? version}) {
    if (version == null) _pending.remove(scope);
    if (version == null || versionFor(scope) == version) _entries.remove(scope);
  }

  void invalidateRule(String ruleId) {
    _pending.removeWhere((key, _) => key.ruleId == ruleId);
    _entries.removeWhere((key, _) => key.ruleId == ruleId);
  }

  void clear() {
    _pending.clear();
    _entries.clear();
  }

  void dispose() {
    _disposed = true;
    clear();
  }
}
