import 'dart:io';

import 'safety.dart' show StreamRuleSafety, StreamRuleUrlGuard;

/// Internal implementation. Consumers use StreamRuleSafety.
final class DeclarativeHeaders {
  const DeclarativeHeaders(this._random);
  final bool Function(String) _random;

  static const _forbiddenHeaders = {
    'host',
    'range',
    'if-range',
    'content-range',
    'expect',
    'content-length',
    'transfer-encoding',
    'connection',
    'proxy-connection',
    'upgrade',
    'te',
    'trailer',
    'keep-alive',
    'cookie',
    'set-cookie',
    'authorization',
    'proxy-authorization',
    'proxy-authenticate',
    'www-authenticate',
    'apikey',
    'api-key',
    'x-api-key',
    'forwarded',
    'via',
    'x-real-ip',
    'client-ip',
    'true-client-ip',
    'cf-connecting-ip',
    'x-original-url',
    'x-rewrite-url',
    'x-http-method-override',
  };
  static const _standard = {
    'accept',
    'accept-language',
    'content-type',
    'user-agent',
  };
  static final _name = RegExp(r'^[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*$');
  static final _label = RegExp(r'^[a-zA-Z0-9._-]{1,64}$');
  static final _controls = RegExp(r'[\x00-\x1f\x7f-\x9f\\]');
  static final _sensitive = RegExp(
    'auth|apikey|accesskey|password|passwd|secret|credential|token|bearer|'
    'session|cookie|signature|jwt|csrf|xsrf|privatekey|passphrase|passcode',
  );
  static String _compact(String name) =>
      name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');
  static bool isHeaderMap(String key) => const {
    'headers',
    'header',
    'requestheaders',
    'requestheader',
    'httpheaders',
    'httpheader',
    'xheaders',
  }.contains(_compact(key));

  static bool _secretName(String name) =>
      StreamRuleSafety.isSensitiveKey(name) ||
      _sensitive.hasMatch(_compact(name)) ||
      RegExp(
        r'(^|[-_])(sid|pwd|sig|sign|key)($|[-_])',
        caseSensitive: false,
      ).hasMatch(name);

  static final _controlsByName = _forbiddenHeaders.map(_compact).toSet();
  static bool forbidden(String name) {
    final lower = name.toLowerCase();
    final compact = _compact(name);
    final bare = compact.startsWith('x') ? compact.substring(1) : compact;
    return _secretName(name) ||
        _forbiddenHeaders.contains(lower) ||
        _controlsByName.contains(compact) ||
        _controlsByName.contains(bare) ||
        lower.startsWith('sec-') ||
        lower.startsWith('x-sec-') ||
        bare.startsWith('proxy') ||
        bare.startsWith('forwarded') ||
        const {
              'origin',
              'referer',
              'realip',
              'originalurl',
              'rewriteurl',
              'httpmethodoverride',
              'methodoverride',
              'httpmethod',
              'urlscheme',
            }.contains(bare) &&
            compact.startsWith('x');
  }

  bool _secret(String value) {
    if (RegExp(
      r'\b(?:digest|negotiate|ntlm|oauth|token|apikey|bearer|basic)\s+\S+',
      caseSensitive: false,
    ).hasMatch(value)) {
      return true;
    }
    if (_name.hasMatch(value) && _secretName(value)) return true;
    for (final match in RegExp(r'([\w.-]+)\s*[:=]').allMatches(value)) {
      if (_secretName(match[1]!)) return true;
    }
    return RegExp(r'[a-zA-Z0-9_+=/-]{16,}')
        .allMatches(value)
        .any((m) => _random(m[0]!));
  }

  String? validate(String name, String value) {
    if (name.length > 64 || !_name.hasMatch(name)) return 'invalid_header';
    if (_secretName(name)) return 'secret_field';
    if (forbidden(name)) return 'forbidden_header';
    if (StreamRuleSafety.isDangerousKey(name)) return 'dangerous_field';
    if (value.length > 512 ||
        value.trim().isEmpty ||
        _controls.hasMatch(value) ||
        name.toLowerCase() == 'x-bangumi-app' && !_label.hasMatch(value)) {
      return 'invalid_header';
    }
    var text = value;
    for (var round = 0; ; round++) {
      if (_controls.hasMatch(text)) return 'invalid_header';
      if (StreamRuleSafety.containsSecretValue(text, headerContext: true) ||
          _secret(text)) {
        return 'secret_field';
      }
      if (StreamRuleSafety.containsDangerousValue(text)) {
        return 'dangerous_value';
      }
      if (!text.contains('%')) return null;
      if (round == 3) return 'invalid_header';
      try {
        text = Uri.decodeComponent(text);
      } on FormatException {
        return 'invalid_header';
      } on ArgumentError {
        return 'invalid_header';
      }
    }
  }

  static bool _safeBase(Uri? base) =>
      base != null &&
      StreamRuleUrlGuard.isSafeUri(base) &&
      !StreamRuleSafety.hasCredentials(base) &&
      base.host.contains('.') &&
      InternetAddress.tryParse(base.host) == null;

  static Uri? ruleBase(Map<Object?, Object?> fields) {
    for (final key in ['baseUrl', 'baseURL', 'base_url']) {
      final raw = fields[key];
      if (raw is String && raw.trim().isNotEmpty) {
        if (raw.length > 4096 || _controls.hasMatch(raw)) return null;
        final parsed = Uri.tryParse(raw.trim());
        return _safeBase(parsed) ? parsed : null;
      }
    }
    return null;
  }

  // Match the compiler's case and underscore normalization for root fields.
  static String? defaultName(String lower) =>
      switch (lower.replaceAll('_', '')) {
        'referer' => 'Referer',
        'useragent' => 'User-Agent',
        _ => null,
      };

  static bool _sameOrigin(String value, Uri? base, bool expanded) {
    if (base == null || base.scheme != 'https' || !_safeBase(base)) {
      return false;
    }
    var raw = value;
    if (!expanded) {
      raw = raw.replaceFirst(
        RegExp(r'^\{(?:baseUrl|baseURL)\}(?=/|$)'),
        base.toString(),
      );
    }
    if (!RegExp(
          r'^https://[a-z0-9.-]+(?::[0-9]+)?(?:/|$)',
          caseSensitive: false,
        ).hasMatch(raw) ||
        RegExp(
          r'[\s?#\\]|%(?:25|2f|5c|3f|23|2e|7b|7d|40)',
          caseSensitive: false,
        ).hasMatch(raw)) {
      return false;
    }
    if (!expanded) {
      raw = raw.replaceAll(RegExp(r'\{\s*[A-Za-z_][A-Za-z0-9_]*\s*\}'), 'v');
    }
    if (raw.contains('{') || raw.contains('}')) return false;
    final uri = Uri.tryParse(raw);
    return uri != null &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        _safeBase(uri) &&
        uri.origin == base.origin;
  }

  String? check(Object? raw, Uri? base, {bool expanded = false}) {
    if (raw is! Map) return 'invalid_header';
    if (raw.length > 24) return 'too_many_headers';
    final names = <String>{};
    for (final entry in raw.entries) {
      final name = entry.key, value = entry.value;
      if (name is! String || value is! String) return 'invalid_header';
      if (name.length > 64) return 'invalid_header';
      final lower = name.toLowerCase();
      if (!names.add(lower)) return 'invalid_header';
      final code = validate(name, value);
      if (code != null) return code;
      if (_standard.contains(lower)) continue;
      if (lower == 'referer') {
        if (!_sameOrigin(value, base, expanded)) return 'unsafe_referer';
      } else if (!lower.startsWith('x-') || !_safeBase(base)) {
        return 'header_not_allowed';
      }
    }
    return null;
  }
}
