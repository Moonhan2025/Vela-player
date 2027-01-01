import 'dart:convert';
import 'dart:io';

import '../safe_redirect_guard.dart';
import 'transport_types.dart';

final class RequestPolicy {
  RequestPolicy(Set<String> allowedHosts, this._addressPolicy, this.hostPolicy)
    : _allowedHosts = _normalizeAllowedHosts(allowedHosts, _addressPolicy);

  final StreamAddressPolicy _addressPolicy;
  final StreamTransportHostPolicy hostPolicy;
  final Set<String> _allowedHosts;

  static const int _maxPostBodyBytes = 256 * 1024;
  static const int _maxTemplateLength = 32 * 1024;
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
        if (!policy.isLoopbackTest ||
            !StreamAddressPolicy.isLoopbackAddress(literal)) {
          throw ArgumentError.value(raw, 'allowedHosts');
        }
        normalized.add(host);
        continue;
      }
      // Reject alternate numeric IPv4 forms before DNS or proxy selection.
      if (host.contains(':') ||
          RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
              .hasMatch(host)) {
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

  String renderTemplate(
    String template,
    Map<String, String> variables,
    String contentType,
  ) {
    if (template.isEmpty || template.length > _maxTemplateLength) {
      throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    if (RegExp(r'[\x00-\x09\x0b-\x1f\x7f]').hasMatch(template) ||
        _headerUnsafe.hasMatch(contentType)) {
      throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    final lower = contentType.toLowerCase();
    final isJson = lower.startsWith('application/json');
    final isForm = lower.startsWith('application/x-www-form-urlencoded');
    if (!isJson && !isForm) {
      throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    final namePattern = RegExp(r'^[A-Za-z][A-Za-z0-9_]*$');
    final buffer = StringBuffer();
    var index = 0;
    while (index < template.length) {
      final open = template.indexOf('{{', index);
      final strayClose = template.indexOf('}}', index);
      if (strayClose != -1 && (open == -1 || strayClose < open)) {
        throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
      }
      if (open == -1) {
        buffer.write(template.substring(index));
        break;
      }
      buffer.write(template.substring(index, open));
      final close = template.indexOf('}}', open + 2);
      if (close == -1) {
        throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
      }
      final name = template.substring(open + 2, close);
      if (!namePattern.hasMatch(name) || !variables.containsKey(name)) {
        throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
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
      throw const TransportFailure(StreamFetchStatus.blockedPostTemplate);
    }
    return rendered;
  }

  bool sameOriginForRedirect(String? location, Uri currentUri) {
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

  Uri resolveRedirect(Uri currentUri, String location) =>
      resolveRedirectForPolicy(currentUri, location, hostPolicy: hostPolicy);

  static Uri resolveRedirectForPolicy(
    Uri currentUri,
    String location, {
    required StreamTransportHostPolicy hostPolicy,
  }) {
    final trimmed = location.trim();
    if (trimmed.isEmpty || RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(trimmed)) {
      throw const TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    Uri next;
    try {
      next = currentUri.resolve(trimmed);
    } catch (_) {
      throw const TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    if (currentUri.scheme.toLowerCase() == 'https' &&
        next.scheme.toLowerCase() != 'https') {
      throw const TransportFailure(StreamFetchStatus.blockedRedirect);
    }
    return next;
  }

  Map<String, String> sanitizeOutgoingHeaders(Map<String, String> headers) {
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

  Map<String, String> crossOriginHeaders(Map<String, String> headers) {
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

  bool headersValid(Map<String, String> headers) {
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

  void validateUri(
    Uri uri,
    Map<String, String> headers, {
    bool allowSensitiveQuery = false,
  }) {
    if (!headersValid(headers)) {
      throw const TransportFailure(StreamFetchStatus.blockedHeader);
    }
    final scheme = uri.scheme.toLowerCase();
    final publicMediaOnly =
        hostPolicy == StreamTransportHostPolicy.publicHttpsMediaOnly;
    if (scheme != 'https' &&
        (scheme != 'http' ||
            (publicMediaOnly && !_addressPolicy.allowsInsecureHttp))) {
      throw const TransportFailure(StreamFetchStatus.schemeNotAllowed);
    }
    if (uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
      throw const TransportFailure(StreamFetchStatus.invalidRequest);
    }
    final host = uri.host.toLowerCase();
    if (publicMediaOnly) {
      if (!_isValidHostName(host) ||
          !SafeRedirectGuard.accepts(uri, headers, allowSensitiveQuery: true)) {
        throw const TransportFailure(StreamFetchStatus.invalidRequest);
      }
      final literal = InternetAddress.tryParse(host);
      if (!_addressPolicy.isLoopbackTest &&
          literal == null &&
          (!host.contains('.') ||
              host.endsWith('.local') ||
              host.endsWith('.localhost') ||
              host.endsWith('.lan') ||
              host.endsWith('.internal') ||
              host.endsWith('.home.arpa'))) {
        throw const TransportFailure(StreamFetchStatus.blockedAddress);
      }
      if (literal != null &&
          !(_addressPolicy.isLoopbackTest
              ? StreamAddressPolicy.isLoopbackAddress(literal)
              : StreamAddressPolicy.isPublicAddress(literal))) {
        throw const TransportFailure(StreamFetchStatus.blockedAddress);
      }
      if (RegExp(r'[\x00-\x20\x7f\\]').hasMatch(uri.toString())) {
        throw const TransportFailure(StreamFetchStatus.invalidRequest);
      }
      return;
    }
    if (!_allowedHosts.contains(host)) {
      throw const TransportFailure(StreamFetchStatus.hostNotAllowed);
    }
    if (!SafeRedirectGuard.accepts(
      uri,
      headers,
      allowSensitiveQuery: allowSensitiveQuery,
    )) {
      throw const TransportFailure(StreamFetchStatus.invalidRequest);
    }
  }

  bool _isValidHostName(String host) {
    if (host.isEmpty || host.length > 253) return false;
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return true;
    if (host.contains(':') ||
        RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
            .hasMatch(host)) {
      return false;
    }
    return host.split('.').every(_hostLabel.hasMatch);
  }
}
