import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../remote/auth/safe_redirect_guard.dart';
import '../remote/auth/stream_transport/transport_types.dart'
    show StreamAddressPolicy;
import 'diagnostics.dart';
import 'selectors.dart';
import 'xpath_parser.dart';

enum RuleFieldDisposition { allow, authRequired, secret, dangerous }

abstract final class StreamRuleSafety {
  static final RegExp _sensitiveQuery = RegExp(
    r'^(?:token|access_token|refresh_token|id_token|api[_-]?key|key|'
    r'password|passwd|secret|client_secret|signature|sign|sig|auth|authorization|cookie|session|'
    r'expires|expire|exp|x-amz-signature|x-amz-credential|x-amz-security-token|'
    r'x-oss-signature|x-oss-credential|x-oss-security-token|ossaccesskeyid|'
    r'awsaccesskeyid|key-pair-id|policy)$',
    caseSensitive: false,
  );
  static final _queryField = RegExp(r'[?&]([^?&=#;"\s:]+)(?:\s*[:=]([^?&#;"\s]*))?');
  static final _placeholder = RegExp(
    r'^(?:\$?\{[A-Za-z_][A-Za-z0-9_]*\}|\{\{[A-Za-z_][A-Za-z0-9_]*\}\})$',
  );
  static final _queryJwt = RegExp(r'^[A-Za-z0-9_-]{10,}(?:\.[A-Za-z0-9_-]{10,}){2}$');
  static final _hex = RegExp(r'^[0-9a-fA-F]{32,}$');
  static final _base64 = RegExp(r'^[A-Za-z0-9+/=_-]{24,}$');
  static final _slug = RegExp(r'^[A-Za-z0-9]{1,16}(?:[-_][A-Za-z0-9]{1,16})+$');
  static final _slugSeparator = RegExp('[-_]');
  static final _longPart = RegExp(r'^[A-Za-z0-9]{16,}$');
  static final _base64Marker = RegExp(r'[+/=]');
  static final _mixedRun = RegExp(r'[a-z0-9][A-Z]|[a-zA-Z][0-9]+[a-zA-Z]');
  // Allow short words like No/Of, but keep repeated case alternation (aBcDeFgH) suspect.
  static final _camelWord = RegExp(r'^(?!.*(?:[a-z][A-Z]){4})[A-Za-z]{1,24}[0-9]{0,4}$');

  static bool _highEntropy(String value) {
    var upper = false, lower = false, digit = false, standard = false;
    final counts = <int, int>{};
    for (final unit in value.codeUnits) {
      upper |= unit >= 65 && unit <= 90;
      lower |= unit >= 97 && unit <= 122;
      digit |= unit >= 48 && unit <= 57;
      standard |= unit == 43 || unit == 47 || unit == 61; // + / =
      counts[unit] = (counts[unit] ?? 0) + 1;
    }
    if (!(upper && lower && digit || standard && (upper && lower || digit))) {
      return false;
    }
    var entropy = 0.0;
    for (final count in counts.values) {
      final p = count / value.length;
      entropy -= p * math.log(p) / math.ln2;
    }
    // A 16-character key fragment can have at most 4 bits per character.
    return entropy >= (value.length < 24 ? 3.5 : 4.2);
  }

  static bool _isRandomToken(String value, {bool inPhrase = false}) {
    if (value.length < 16) return false;
    if (_queryJwt.hasMatch(value) || _hex.hasMatch(value)) return true;
    if (value.contains(_slugSeparator)) {
      // Check individual key fragments before allowing readable title parts.
      for (final part in value.split(_slugSeparator)) {
        if (_hex.hasMatch(part) || _longPart.hasMatch(part) && _highEntropy(part)) {
          return true;
        }
      }
      if (_slug.hasMatch(value)) return false;
    } else if (inPhrase && _longPart.hasMatch(value)) {
      return _highEntropy(value);
    }
    return _base64.hasMatch(value) && _highEntropy(value);
  }

  static bool _sensitiveQueryValue(String raw, String value) {
    if (_headerBearer.hasMatch(value)) return true;
    if (!value.contains(' ')) return _isRandomToken(value);
    var possibleBase64 = _base64Marker.hasMatch(value) || !value.trim().contains(' ');
    for (final word in value.split(' ')) {
      if (_isRandomToken(word, inPhrase: true)) return true;
      if (word.length >= 8 && !_camelWord.hasMatch(word) &&
          (word.length > 20 || _mixedRun.allMatches(word).length >= 2)) {
        possibleBase64 = true;
      }
    }
    // Form '+' means space. Reconsider it only with independent Base64
    // evidence (literal %2B, slash, padding or mixed runs within a word).
    if (!raw.contains('+') || !possibleBase64) return false;
    return _isRandomToken(_decodeQuery(raw.replaceAll('+', '%2B')));
  }

  static String _decodeQuery(String raw) {
    try {
      return Uri.decodeQueryComponent(raw);
    } on ArgumentError {
      // Raw Unicode and truncated percent escapes are not encoded components.
      return raw;
    } on FormatException {
      // Percent-decoded bytes need not be valid UTF-8.
      return raw;
    }
  }

  static bool hasSensitiveQuery(String text) {
    for (final match in _queryField.allMatches(text)) {
      final key = _decodeQuery(match[1]!);
      final raw = match[2] ?? '';
      final value = _decodeQuery(raw);
      if (_placeholder.hasMatch(value) &&
          (match.end == text.length || text[match.end] != '?')) {
        continue;
      }
      if (_sensitiveQuery.hasMatch(key) ||
          value.isNotEmpty && isCookieName(key) ||
          _sensitiveQueryValue(raw, value)) {
        return true;
      }
    }
    return false;
  }

  static final RegExp _userInfoUrl = RegExp(r'://[^/\s@]+@');
  static final RegExp _jwt = RegExp(
    r'\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+',
  );
  static final RegExp _privateKey = RegExp(
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----',
  );
  static final RegExp _headerBearer = RegExp(
    r'\b(?:bearer|basic)\s+\S+',
    caseSensitive: false,
  );
  static final RegExp _credentialHeader = RegExp(
    r'(?:^|;\s*)(?:token|auth|authorization|password|passwd|secret)\s*=|'
    r'(?:^|[;\s])(?:token|auth|password|secret|api[_-]?key|authorization)\s*[:=]\s*\S',
    caseSensitive: false,
  );
  // Scan each left-hand token independently, including inside quoted JSON.
  static final _assignment = RegExp(
    r'''(?<![a-zA-Z0-9_.!#$%*+^`|~-])([a-zA-Z0-9_.!#$%*+^`|~-]+)["']?\s*([=:])\s*''',
  );
  static final _querySpan = RegExp(r'\?[^#;"\s]*');
  // Every cookie-octet accepted by StreamSessionCookieJar is data, including
  // apostrophes, closing brackets and braces. JSON strings end at a quote.
  static final _assignedValue = RegExp(r'"?([^;"\s]+)');
  static final _queryValue = RegExp(r'"?([^;"\s&#]+)');
  static final _escapedAscii = RegExp(r'%([0-7][a-fA-F0-9])');
  static String _decodeAscii(String text) => !text.contains('%') ? text :
      text.replaceAllMapped(_escapedAscii, (m) => String.fromCharCode(int.parse(m[1]!, radix: 16)));

  static final _attribute = RegExp(
    r''';\s*(?:(path|domain|samesite|max-age|expires)\s*=|(secure|httponly)(?=\s*(?:;|$|["',])))''',
    caseSensitive: false,
  );

  static bool _hasCookieAssignment(String text) {
    var custom = false;
    final queries = _querySpan.allMatches(text).iterator;
    var hasQuery = queries.moveNext();
    for (final match in _assignment.allMatches(text)) {
      final key = match[1]!;
      final cookie = isCookieName(key);
      // Scan at most one non-empty custom value per assignment chain.
      if (!cookie && (custom || match[2] != '=' || const {
        'path', 'domain', 'samesite', 'max-age', 'expires',
      }.contains(key.toLowerCase()))) {
        continue;
      }
      while (hasQuery && queries.current.end <= match.start) {
        hasQuery = queries.moveNext();
      }
      // '&' separates query parameters, but is a valid first Cookie octet.
      final inQuery = hasQuery && queries.current.start < match.start &&
          (text[match.start - 1] == '?' || text[match.start - 1] == '&');
      final assigned = (inQuery ? _queryValue : _assignedValue).matchAsPrefix(text, match.end);
      if (assigned == null || _placeholder.hasMatch(_decodeAscii(assigned[1]!))) continue;
      if (cookie) return true;
      custom = true;
    }
    if (!custom) return false;
    final attributes = <String>{};
    for (final match in _attribute.allMatches(text)) {
      attributes.add((match[1] ?? match[2]!).toLowerCase());
      if (attributes.length >= 2) return true;
    }
    return false;
  }

  // Some extension fields contain JSON-encoded header records or tuples.
  static final RegExp _quotedCookie = RegExp(
    r'''(?:^|[\[{:,])\s*["']([a-zA-Z0-9_.% -]{1,128})["'](?=\s*[,}\]:])''',
  );
  static final RegExp _credentialAssignment = RegExp(
    r'''["'](?:authorization|password|passwd|secret|client[_-]?secret|access[_-]?token|token|api[_-]?key)["']\s*:\s*["']?[^"'\s,}]''',
    caseSensitive: false,
  );
  static final RegExp _dangerousValue = RegExp(
    r'(?:javascript\s*:|vbscript\s*:|data\s*:\s*text/html|file\s*:|<script\b|document\.cookie|\beval\s*\()',
    caseSensitive: false,
  );
  static final RegExp _headerName = RegExp(r'^[A-Za-z0-9-]{1,64}$');
  static final RegExp _controlOrBreak = RegExp(r'[\x00-\x1f\x7f]');

  static const Set<String> _forbiddenHeaders = <String>{
    'host', 'range', 'if-range', 'content-range', 'expect', 'content-length',
    'transfer-encoding', 'connection', 'proxy-connection', 'upgrade', 'te', 'trailer',
    'cookie', 'set-cookie', 'authorization', 'proxy-authorization', 'x-api-key',
  };

  static const Set<String> _dangerousKeyTokens = <String>{
    'script', 'scripts', 'javascript', 'eval', 'exec', 'execute',
    'command', 'commands', 'cmd', 'shell', 'powershell', 'bash',
    'plugin', 'plugins', 'function', 'functions', 'sourcecode',
    'inject', 'injection', 'hook', 'hooks',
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

  static RuleFieldDisposition classifyRuleField(
    String key,
    Object? value, {
    required bool headerContext,
    required bool credentialContext,
    required bool selectorContext,
  }) => switch (rejectionCode({key: value}, header: headerContext,
      credentials: credentialContext, selectors: selectorContext)) {
    null => RuleFieldDisposition.allow,
    'auth_required' => RuleFieldDisposition.authRequired,
    'secret_field' => RuleFieldDisposition.secret,
    _ => RuleFieldDisposition.dangerous,
  };

  static RuleFieldDisposition _classify(
    String key,
    Object? value, {
    required bool headerContext,
    required bool credentialContext,
    required bool selectorContext,
  }) {
    final name = _keyTokens(key).join();
    if (isDangerousKey(key) || name == 'captchascript' ||
        value is String && containsDangerousValue(value)) {
      return RuleFieldDisposition.dangerous;
    }
    if (containsSecretValue(key) ||
        value is String && containsSecretValue(value, headerContext: headerContext,
            displayField: !credentialContext && _displayFields.contains(key))) {
      return RuleFieldDisposition.secret;
    }
    if (!headerContext && !credentialContext) {
      if (key == 'auth') {
        if (value == null ||
            value is Map && value.length == 1 && value['enabled'] == false) {
          return RuleFieldDisposition.allow;
        }
        if (value is Map && value['enabled'] == true || value == true) {
          return RuleFieldDisposition.authRequired;
        }
      }
      if (const {'requiresauth', 'authrequired', 'requireslogin', 'loginrequired',
          'login', 'refreshcredentials'}.contains(name) &&
          (value == true || value is Map)) {
        return RuleFieldDisposition.authRequired;
      }
      if (selectorContext && (key == 'tokenPath' || key == 'signatureField') &&
          value is String && value.length <= 512) {
        try {
          parseFieldPlan(value, StreamRuleResponseFormat.api);
          return RuleFieldDisposition.allow;
        } on SelectorSyntaxException {
          return RuleFieldDisposition.secret;
        }
      }
    }
    if (isSensitiveKey(key) ||
        credentialContext && const {'username', 'sid', 'pwd', 'credential', 'passphrase'}.contains(name)) {
      return RuleFieldDisposition.secret;
    }
    return RuleFieldDisposition.allow;
  }

  // Check every sibling before deciding whether a capability is merely missing.
  static String? rejectionCode(Object? root, {
    bool header = false,
    bool credentials = false,
    bool selectors = false,
    bool envelope = false,
    bool snapshot = false,
  }) {
    String? result;
    var nodes = 0;
    void record(String code) {
      const rank = ['auth_required', 'secret_field', 'dangerous_value', 'dangerous_field'];
      if (result == null || rank.indexOf(code) > rank.indexOf(result!)) result = code;
    }

    void visit(Object? value, int depth, String parent,
        {bool header = false, bool credentials = false, bool selectors = false, bool inPayload = false}) {
      if (depth > 40) throw const StreamRuleFormatException('dangerous_field');
      if (++nodes > 10000) {
        throw const StreamRuleFormatException('payload_too_large');
      }
      if (value is String) {
        if (value.length > 65536) throw const StreamRuleFormatException('invalid_field');
        if (containsDangerousValue(value)) record('dangerous_value');
        if (containsSecretValue(value, headerContext: header,
            displayField: !credentials && _displayFields.contains(parent))) {
          record('secret_field');
        }
        // Extension fields can contain a serialized record or list. Reuse
        // this walk's depth and node budgets even for nested JSON strings.
        final text = value.trim();
        if ((text.startsWith('{') && text.endsWith('}')) ||
            (text.startsWith('[') && text.endsWith(']'))) {
          Object? decoded;
          try {
            decoded = jsonDecode(text);
          } on FormatException {
            // CSS / XPath expressions and templates can also use brackets.
            return;
          }
          visit(decoded, depth + 1, parent, header: header,
              credentials: credentials, inPayload: inPayload);
        }
      } else if (value is List) {
        for (final item in value) {
          visit(item, depth + 1, '', header: header, credentials: credentials, inPayload: inPayload);
        }
      } else if (value is Map) {
        for (final entry in value.entries) {
          final key = entry.key;
          if (key is! String || key.length > 128) {
            throw const StreamRuleFormatException('invalid_field');
          }
          final child = entry.value;
          if (child is String && child.length > 65536) {
            throw const StreamRuleFormatException('invalid_field');
          }
          if (depth == 1 && parent == 'antiCrawlerConfig' && key == 'captchaScript') {
            if (child == '') continue;
            record(child is String && containsDangerousValue(child)
                ? 'dangerous_value' : 'dangerous_field');
          } else {
            final disposition = _classify(key, child, headerContext: header,
                credentialContext: credentials, selectorContext: selectors);
            switch (disposition) {
              case RuleFieldDisposition.dangerous:
                record(isDangerousKey(key) || _keyTokens(key).join() == 'captchascript'
                    ? 'dangerous_field' : 'dangerous_value');
              case RuleFieldDisposition.secret:
                record('secret_field');
              case RuleFieldDisposition.authRequired:
                record('auth_required');
              case RuleFieldDisposition.allow:
                break;
            }
          }
          final lower = key.toLowerCase();
          final isPayload = snapshot && key == 'rule' && !header && !credentials &&
              (parent.isEmpty && depth == 0 ||
                  (parent == 'document' || parent == 'rule') &&
                  value['schema'] == 'vela.stream_rule.v1') && !inPayload;
          final childDepth = isPayload ? 0 : depth == -1 ? (key == 'rule' ? 0 : 1) : depth + 1;
          visit(child, childDepth, key,
              inPayload: inPayload || isPayload,
              header: header || lower == 'headers' || lower == 'header',
              credentials: credentials || const {
                'auth', 'login', 'credentials', 'body', 'data', 'query',
              }.contains(lower),
              selectors: depth == 0 && const {
                'searchApiConfig', 'chapterApiConfig', 'playApiConfig', 'playApi',
              }.contains(key) || selectors && const {'response', 'play'}.contains(key));
        }
        if (isStructuredCookie(value)) record('secret_field');
      }
    }

    try {
      visit(root, envelope ? -1 : 0, '', header: header, credentials: credentials, selectors: selectors);
    } on StreamRuleFormatException catch (error) {
      return result == 'dangerous_field' ? result : error.code;
    }
    return result;
  }

  static bool isStructuredCookie(Map<Object?, Object?> fields) {
    if (fields.length < 2) return false;
    var named = false, valued = false, cookieAttribute = false, sensitiveName = false;
    for (final entry in fields.entries) {
      final key = entry.key;
      if (key is! String) continue;
      final field = _keyTokens(key).join();
      final child = entry.value;
      if (field == 'name' && child is String && child.trim().isNotEmpty) {
        named = true;
        sensitiveName |= isSensitiveKey(child.trim());
      } else if (field == 'value' && child != null && (child is! String || child.isNotEmpty)) {
        valued = true;
      } else if (const {'path', 'domain', 'httponly', 'samesite', 'secure',
          'expires', 'maxage', 'partitioned'}.contains(field)) {
        cookieAttribute = true;
      }
    }
    return named && valued && (sensitiveName || cookieAttribute);
  }

  // Header arrays, name/value records and extension maps share this check.
  // Match whole names only so descriptive lists remain harmless.
  static final _cookiePrefix = RegExp(r'^__(?:host-http|host|secure|http)-', caseSensitive: false);

  static bool isCookieName(String value) {
    if (value.length > 512) return _cookiePrefix.hasMatch(value.trimLeft());
    final decoded = _decodeAscii(value);
    // Reserved prefixes identify cookies even with an unknown suffix.
    final name = decoded.trim();
    final bare = name.replaceFirst(_cookiePrefix, '');
    return bare != name || const {
      'cookie', 'cookies', 'setcookie', 'setcookie2', 'cfclearance', 'cfbm',
      'cfduid', 'phpsessid', 'jsessionid', 'sessionid', 'session', 'sid',
      'csrftoken', 'xsrftoken', 'aspnetsessionid',
    }.contains(_keyTokens(bare).join());
  }

  static bool isSensitiveKey(String key) {
    if (isCookieName(key)) return true;
    final tokens = _keyTokens(key);
    if (const {
      'accesstoken', 'refreshtoken', 'privatekey', 'clientsecret', 'secretkey',
      'authtoken', 'sessionkey', 'accesskey', 'tokenpath', 'signaturefield',
      'accesskeyid', 'secretaccesskey', 'apikey', 'password', 'authorization',
      'cookie', 'secret', 'token', 'pwd', 'passphrase', 'privatekeypem',
    }.contains(tokens.join())) {
      return true;
    }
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

  /// Preserve opaque release labels. Only an explicit zero minor is optional.
  static String declaredVersion(String text) =>
      RegExp(r'^[0-9]+\.0$').hasMatch(text) ? text.split('.').first : text;

  static bool? parseSwitch(Object? value) => switch (value) {
    true || 1 => true,
    false || 0 => false,
    String s => switch (s.trim().toLowerCase()) {
      'true' || '1' => true,
      'false' || '0' || '' => false,
      _ => null,
    },
    _ => null,
  };

  static bool validApiLevels(Map<dynamic, dynamic> fields) {
    for (final key in ['api', 'apiLevel']) {
      if (!fields.containsKey(key)) continue;
      final value = fields[key];
      if ((value is! int && value is! String) ||
          !RegExp(r'^[1-9][0-9]?$').hasMatch(value.toString().trim())) {
        return false;
      }
    }
    return true;
  }

  static bool isScriptKey(String key) => const {
    'script',
    'customscript',
    'customjs',
    'customjavascript',
    'javascript',
    'js',
  }.contains(key.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), ''));

  // Also used for envelopes and callers compiling documents directly.
  static bool containsScriptField(Object? value, [int depth = 0]) {
    if (depth > 40) return true;
    if (value is List) {
      return value.any((v) => containsScriptField(v, depth + 1));
    }
    if (value is Map) {
      return isStructuredCookie(value) || value.entries.any(
        (e) =>
            (e.key is String && isScriptKey(e.key as String)) ||
            containsScriptField(e.value, depth + 1),
      );
    }
    return false;
  }

  static bool isDangerousKey(String key) {
    if (isScriptKey(key)) return true;
    final tokens = _keyTokens(key);
    final joined = tokens.join();
    if (_safeDeclarativeKeys.contains(joined) ||
        joined.startsWith('anticrawler')) {
      return false;
    }
    if (_dangerousKeyExact.contains(joined)) return true;
    return tokens.any(_dangerousKeyTokens.contains);
  }

  static bool hasCredentials(Uri uri) {
    try {
      return !SafeRedirectGuard.accepts(uri, const {}) ||
          containsSecretValue(uri.toString()) ||
          uri.queryParameters.keys.any(isSensitiveKey);
    } on FormatException {
      return true;
    }
  }

  static bool unsafeRequestData(Object? value) {
    if (value is Map) {
      return value.entries.any(
        (e) =>
            isSensitiveKey(e.key.toString()) ||
            isScriptKey(e.key.toString()) ||
            unsafeRequestData(e.value),
      );
    }
    if (value is List) return value.any(unsafeRequestData);
    return value is String &&
        (containsSecretValue(value, headerContext: true) ||
            containsDangerousValue(value));
  }

  static const _displayFields = {'name', 'description', 'author'};
  // A list of authentication terms can describe a rule. Keep standalone
  // schemes, arbitrary token words and every assignment strictly rejected.
  static final _authTerms = RegExp(
    r'^(?:cookie|authentication) +(?:bearer|basic) +(?:password|cookie|authentication)$',
    caseSensitive: false,
  );

  static bool containsSecretValue(String value, {bool headerContext = false, bool displayField = false}) {
    if (displayField && !headerContext && _authTerms.hasMatch(value)) return false;
    if (value.contains('%')) {
      // Match escaped ASCII keys even when the rest contains a literal percent.
      final decoded = _decodeAscii(value);
      if (_matchesSecret(decoded)) return true;
    }
    return _matchesSecret(value);
  }

  static bool _matchesSecret(String value) {
    if (_quotedCookie.allMatches(value).any((m) => isCookieName(m[1]!))) return true;
    if ((!value.contains('=') && !value.contains(':') && isCookieName(value)) ||
        _hasCookieAssignment(value) || _privateKey.hasMatch(value) ||
        _credentialAssignment.hasMatch(value) ||
        _jwt.hasMatch(value) ||
        _userInfoUrl.hasMatch(value) ||
        hasSensitiveQuery(value)) {
      return true;
    }
    if (_headerBearer.hasMatch(value) || _credentialHeader.hasMatch(value)) {
      return true;
    }
    return false;
  }

  static bool containsDangerousValue(String value) =>
      _dangerousValue.hasMatch(value);

  static bool isForbiddenHeaderName(String name) {
    final lower = name.toLowerCase();
    return _forbiddenHeaders.contains(lower) ||
        lower.startsWith('proxy-') ||
        lower.startsWith('sec-') ||
        lower.startsWith('x-forwarded-') ||
        const {
          'forwarded',
          'via',
          'x-real-ip',
          'client-ip',
          'true-client-ip',
          'cf-connecting-ip',
          'x-original-url',
          'x-rewrite-url',
          'x-http-method-override',
        }.contains(lower) ||
        isSensitiveKey(name);
  }

  static bool canStoreHeader(String name, String value) {
    try {
      validateHeader(name, value);
    } on StreamRuleFormatException {
      return false;
    }
    return const {'accept', 'accept-language', 'content-type',
      'x-bangumi-app', 'referer'}.contains(name.toLowerCase()) &&
        (name.toLowerCase() != 'referer' || _publicOrigin(value));
  }

  static bool _publicOrigin(String value) {
    final uri = Uri.tryParse(value);
    return uri != null && uri.scheme == 'https' && StreamRuleUrlGuard.isSafeUri(uri) &&
        (value == uri.origin || value == '${uri.origin}/');
  }

  static void validateHeader(String name, String value) {
    if (!_headerName.hasMatch(name) || isForbiddenHeaderName(name)) {
      throw const StreamRuleFormatException('forbidden_header');
    }
    if (value.isEmpty ||
        name.toLowerCase() == 'x-bangumi-app' &&
            !RegExp(r'^[a-zA-Z0-9._-]{1,64}$').hasMatch(value) ||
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
    if (host.endsWith('.')) return true;
    final address = InternetAddress.tryParse(host);
    if (address != null) return !StreamAddressPolicy.isPublicAddress(address);
    // Reject noncanonical numeric hosts before platform-specific resolution.
    return host.contains(':') ||
        RegExp(r'^(?:0x[0-9a-f]+|[0-9]+)(?:\.(?:0x[0-9a-f]+|[0-9]+))*$')
            .hasMatch(host);
  }
}
