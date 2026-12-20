import 'diagnostics.dart';

abstract final class StreamRuleSafety {
  static final RegExp _sensitiveQuery = RegExp(
    r'[?&](?:token|access_token|refresh_token|api_?key|password|passwd|secret|expires|signature|sig|auth|cookie)=[^&#\s]+',
    caseSensitive: false,
  );
  static final RegExp _userInfoUrl = RegExp(r'://[^/\s@]+@');
  static final RegExp _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\b',
  );
  static final RegExp _privateKey = RegExp(
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----',
  );
  static final RegExp _headerBearer = RegExp(
    r'^\s*(?:bearer|basic)\s+\S{4,}',
    caseSensitive: false,
  );
  static final RegExp _cookieLikeHeader = RegExp(
    r'(?:^|;\s*)(?:session(?:id)?|token|auth|password|secret|sid|csrftoken)\s*=',
    caseSensitive: false,
  );
  static final RegExp _dangerousValue = RegExp(
    r'(?:javascript\s*:|vbscript\s*:|data\s*:\s*text/html|file\s*:|<script\b|document\.cookie|\beval\s*\()',
    caseSensitive: false,
  );
  static final RegExp _headerName = RegExp(r'^[A-Za-z0-9-]{1,64}$');
  static final RegExp _controlOrBreak = RegExp(r'[\x00-\x1f\x7f]');

  static const Set<String> _forbiddenHeaders = <String>{
    'host',
    'content-length',
    'transfer-encoding',
    'connection',
    'proxy-connection',
    'upgrade',
    'te',
    'trailer',
    'cookie',
    'set-cookie',
    'authorization',
    'proxy-authorization',
    'x-api-key',
  };

  static const Set<String> _dangerousKeyTokens = <String>{
    'script',
    'scripts',
    'javascript',
    'eval',
    'exec',
    'execute',
    'command',
    'commands',
    'cmd',
    'shell',
    'powershell',
    'bash',
    'plugin',
    'plugins',
    'function',
    'functions',
    'sourcecode',
    'inject',
    'injection',
    'hook',
    'hooks',
  };

  static const Set<String> _dangerousKeyExact = <String>{'code', 'expression'};

  static List<String> _keyTokens(String key) {
    final spaced = key.replaceAllMapped(
      RegExp(r'([a-z0-9])([A-Z])'),
      (match) => '${match[1]}_${match[2]}',
    );
    return spaced
        .toLowerCase()
        .split(RegExp(r'[^a-z0-9]+'))
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
  }

  static bool isSensitiveKey(String key) {
    final tokens = _keyTokens(key);
    if (tokens.isEmpty) return false;
    const single = <String>{
      'authorization',
      'cookie',
      'cookies',
      'password',
      'passwd',
      'secret',
      'secrets',
      'token',
      'tokens',
      'apikey',
      'apikeys',
      'credential',
      'credentials',
      'auth',
      'bearer',
      'sessionid',
      'signature',
      'jwt',
    };
    for (final token in tokens) {
      if (single.contains(token)) return true;
    }
    for (var i = 0; i + 1 < tokens.length; i++) {
      final pair = '${tokens[i]}${tokens[i + 1]}';
      if (pair == 'apikey' ||
          pair == 'accesstoken' ||
          pair == 'refreshtoken' ||
          pair == 'idtoken' ||
          pair == 'clientsecret' ||
          pair == 'privatekey' ||
          pair == 'secretkey' ||
          pair == 'sessionid' ||
          pair == 'authToken'.toLowerCase()) {
        return true;
      }
    }
    return false;
  }

  static const Set<String> _safeDeclarativeKeys = <String>{
    'referer',
    'usepost',
    'uselegacyparser',
    'adblocker',
    'adblockrules',
    'adblockfilters',
    'anticrawler',
    'anticrawlerenabled',
    'anticrawlerconfig',
    'anticrawlermode',
    'anticrawlertimeout',
    'identifier',
  };

  static const Set<String> _antiCrawlerDeclarativeKeys = <String>{
    'enabled',
    'captchatype',
    'captchaimage',
    'captchainput',
    'captchabutton',
    'captchadetecttype',
    'captchadetectvalue',
    'captchascript',
  };

  static bool isAntiCrawlerDeclarativeKey(String key) {
    final joined = _keyTokens(key).join();
    return _antiCrawlerDeclarativeKeys.contains(joined);
  }

  static bool isDangerousKey(String key) {
    final tokens = _keyTokens(key);
    final joined = tokens.join();
    if (_safeDeclarativeKeys.contains(joined) ||
        joined.startsWith('anticrawler')) {
      return false;
    }
    if (_dangerousKeyExact.contains(joined)) return true;
    return tokens.any(_dangerousKeyTokens.contains);
  }

  static bool containsSecretValue(String value, {bool headerContext = false}) {
    if (_privateKey.hasMatch(value) ||
        _jwt.hasMatch(value) ||
        _userInfoUrl.hasMatch(value) ||
        _sensitiveQuery.hasMatch(value)) {
      return true;
    }
    if (headerContext &&
        (_headerBearer.hasMatch(value) || _cookieLikeHeader.hasMatch(value))) {
      return true;
    }
    return false;
  }

  static bool containsDangerousValue(String value) =>
      _dangerousValue.hasMatch(value);

  static bool isForbiddenHeaderName(String name) {
    final lower = name.toLowerCase();
    return _forbiddenHeaders.contains(lower) || isSensitiveKey(name);
  }

  static void validateHeader(String name, String value) {
    if (!_headerName.hasMatch(name) || isForbiddenHeaderName(name)) {
      throw const StreamRuleFormatException('forbidden_header');
    }
    if (value.isEmpty ||
        value.length > 512 ||
        _controlOrBreak.hasMatch(value) ||
        containsSecretValue(value, headerContext: true) ||
        containsDangerousValue(value)) {
      throw const StreamRuleFormatException('invalid_header');
    }
  }
}

abstract final class StreamRuleUrlGuard {
  static const int maxUrlLength = 4096;

  static bool isSafeUri(Uri uri) {
    if (!<String>{'http', 'https'}.contains(uri.scheme)) return false;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
    if (uri.host.contains('%')) return false;
    if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) return false;
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        host.endsWith('.local') ||
        host.endsWith('.internal')) {
      return false;
    }
    if (_isUnsafeIp(host)) return false;
    final raw = uri.toString();
    if (raw.length > maxUrlLength) return false;
    if (RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(raw)) return false;
    return true;
  }

  static Uri resolveUrl(String raw, {Uri? baseUri}) =>
      _resolve(raw, baseUri, false);
  static Uri resolveMediaUrl(String raw, {Uri? baseUri}) =>
      _resolve(raw, baseUri, true);

  static Uri _resolve(String raw, Uri? baseUri, bool media) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        trimmed.length > maxUrlLength ||
        RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(trimmed)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    if (StreamRuleSafety.containsDangerousValue(trimmed) ||
        StreamRuleSafety.containsSecretValue(
          media ? trimmed.split("?").first : trimmed,
        )) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    final Uri? resolved;
    if (parsed.hasScheme) {
      resolved = parsed;
    } else if (baseUri != null) {
      if (!isSafeUri(baseUri)) {
        throw const StreamRuleFormatException('unsafe_url');
      }
      resolved = baseUri.resolveUri(parsed);
    } else {
      throw const StreamRuleFormatException('unsafe_url');
    }
    if ((media && resolved.hasFragment) || !isSafeUri(resolved)) {
      throw const StreamRuleFormatException('unsafe_url');
    }
    return resolved;
  }

  static Uri parseBaseUrl(String raw) => resolveUrl(raw);

  static bool _isUnsafeIp(String host) {
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    if (RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(host)) {
      final parts = host.split('.').map(int.parse).toList(growable: false);
      if (parts.any((part) => part > 255)) return true;
      final a = parts[0];
      final b = parts[1];
      if (a == 0 ||
          a == 10 ||
          a == 127 ||
          a >= 224 ||
          (a == 100 && b >= 64 && b <= 127) ||
          (a == 169 && b == 254) ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 168)) {
        return true;
      }
      return false;
    }
    if (host.contains(':')) {
      final lower = host.toLowerCase();
      if (lower == '::1' ||
          lower == '::' ||
          lower.startsWith('fc') ||
          lower.startsWith('fd') ||
          lower.startsWith('fe8') ||
          lower.startsWith('fe9') ||
          lower.startsWith('fea') ||
          lower.startsWith('feb') ||
          lower.startsWith('::ffff:127.') ||
          lower.startsWith('::ffff:10.') ||
          lower.startsWith('::ffff:192.168.')) {
        return true;
      }
    }
    return false;
  }
}
