import 'dart:convert';

import '../../media/stream_rules/safety.dart';

final class StreamStorageRejected implements Exception {
  const StreamStorageRejected(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'StreamStorageRejected($code)';
}

String streamToken(String value, String field) {
  final trimmed = value.trim();
  if (trimmed.isEmpty ||
      trimmed.length > 256 ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  return trimmed;
}

String streamChapterKey(String value) {
  final trimmed = value.trim();
  if (trimmed.length > 256 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid chapter_key');
  }
  return trimmed;
}

String streamOptionalText(String value, {required String field}) {
  final trimmed = value.trim();
  if (trimmed.length > 4096 || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw ArgumentError('Invalid $field');
  }
  if (trimmed.isNotEmpty) {
    _streamRejectUnsafeString(trimmed, template: false);
  }
  return trimmed;
}

String streamValidatedLabel(String value) {
  final cleaned = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
  if (cleaned.length > 512) {
    throw const StreamStorageRejected('invalid_field', '文本字段过长');
  }
  if (cleaned.isNotEmpty) {
    _streamRejectUnsafeString(cleaned, template: false);
  }
  return cleaned;
}

Map<String, Object?> streamJsonMap(Object? decoded) {
  if (decoded is! Map) {
    throw StateError('Invalid stored JSON object');
  }
  final result = <String, Object?>{};
  for (final entry in decoded.entries) {
    final key = entry.key;
    if (key is! String) throw StateError('Invalid stored JSON key');
    result[key] = entry.value;
  }
  return result;
}

Map<String, Object?> streamValidatedTemplate(Map<String, Object?> rules) =>
    _streamNormalizeJsonMap(rules, template: true);

Map<String, Object?> streamValidatedPayload(Map<String, Object?> value) =>
    _streamNormalizeJsonMap(value, template: false);

Map<String, Object?> _streamNormalizeJsonMap(
  Map<String, Object?> raw, {
  required bool template,
}) {
  if (template) {
    final code = StreamRuleSafety.rejectionCode(raw, snapshot: true);
    if (code != null) throw StreamStorageRejected(code, '规则内容未通过安全检查');
  }
  var nodes = 0;
  Object? clone(Object? value, int depth, {bool antiCrawlerConfig = false}) {
    if (depth > 32) {
      throw const StreamStorageRejected('payload_too_deep', '存储内容嵌套过深');
    }
    nodes += 1;
    if (nodes > 10000) {
      throw const StreamStorageRejected('payload_too_large', '存储内容节点过多');
    }
    if (value == null || value is bool) return value;
    if (value is num) {
      if (!value.isFinite) {
        throw const StreamStorageRejected('invalid_payload', '存储内容包含非法数值');
      }
      return value;
    }
    if (value is String) {
      if (value.length > 65536) {
        throw const StreamStorageRejected('invalid_payload', '存储内容字段过长');
      }
      _streamRejectUnsafeString(value, template: template);
      return value;
    }
    if (value is List) {
      return List<Object?>.unmodifiable(<Object?>[
        for (final item in value) clone(item, depth + 1),
      ]);
    }
    if (value is Map) {
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const StreamStorageRejected('invalid_payload', '存储内容字段名必须为字符串');
        }
        if (key.length > 128) {
          throw const StreamStorageRejected('invalid_payload', '存储内容字段名过长');
        }
        final joinedKey = _streamKeyTokens(key).join();
        final allowSafeHeaders =
            template &&
            _streamHeaderKeys.contains(joinedKey) &&
            _streamIsSafeDeclarativeHeaderMap(entry.value);
        final allowAntiCrawler =
            antiCrawlerConfig &&
            _streamAntiCrawlerDeclarativeKeys.contains(joinedKey);
        if (StreamRuleSafety.isScriptKey(key) ||
            joinedKey == 'captchascript' &&
                !(antiCrawlerConfig && key == 'captchaScript' && entry.value == '')) {
          throw const StreamStorageRejected('dangerous_field', '存储内容包含危险字段，已拒绝保存');
        }
        _streamRejectUnsafeKey(
          key,
          template: template,
          allowSafeHeaders: allowSafeHeaders,
          allowAntiCrawlerDeclarative: allowAntiCrawler,
        );
        result[key] = clone(
          entry.value,
          depth + 1,
          antiCrawlerConfig: key == 'antiCrawlerConfig' && (template || depth == 0),
        );
      }
      if (!template && StreamRuleSafety.isStructuredCookie(result)) {
        throw const StreamStorageRejected('secret_field', '存储内容包含敏感字段，已拒绝保存');
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    throw const StreamStorageRejected('invalid_payload', '存储内容包含不支持的数据类型');
  }

  final cloned = clone(raw, 1) as Map<String, Object?>;
  if (utf8.encode(streamCanonicalJson(cloned)).length > 256 * 1024) {
    throw const StreamStorageRejected('payload_too_large', '存储内容过大');
  }
  return cloned;
}

String streamCanonicalJson(Object? value) {
  Object? normalize(Object? current) {
    if (current is Map) {
      final keys = current.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(current[key]),
      };
    }
    if (current is List) {
      return current.map(normalize).toList(growable: false);
    }
    return current;
  }

  return jsonEncode(normalize(value));
}

const Set<String> _streamHeaderKeys = <String>{
  'headers',
  'header',
  'requestheaders',
  'requestheader',
  'httpheaders',
  'httpheader',
  'xheaders',
};

const Set<String> _streamSensitiveTokens = <String>{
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
  'session',
  'sessionid',
  'signature',
  'jwt',
  'passcode',
  'csrftoken',
};

const Set<String> _streamSensitivePairs = <String>{
  'apikey',
  'accesstoken',
  'refreshtoken',
  'idtoken',
  'clientsecret',
  'privatekey',
  'secretkey',
  'sessionid',
  'authtoken',
};

const Set<String> _streamDangerousKeyTokens = <String>{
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
  'webview',
  'function',
  'functions',
  'sourcecode',
  'inject',
  'injection',
  'hook',
  'hooks',
};

List<String> _streamKeyTokens(String key) {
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

const Set<String> _streamAntiCrawlerDeclarativeKeys = <String>{
  'enabled',
  'captchatype',
  'captchaimage',
  'captchainput',
  'captchabutton',
  'captchadetecttype',
  'captchadetectvalue',
  'captchascript',
};

const Set<String> _streamSafeDeclarativeHeaderNames = <String>{
  'accept',
  'accept-language',
  'content-type',
};

bool _streamIsSafeDeclarativeHeaderMap(Object? value) {
  if (value is! Map) return false;
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) return false;
    if (!_streamSafeDeclarativeHeaderNames.contains(key.trim().toLowerCase())) {
      return false;
    }
    if (entry.value is! String) return false;
  }
  return true;
}

void _streamRejectUnsafeKey(
  String key, {
  required bool template,
  bool allowSafeHeaders = false,
  bool allowAntiCrawlerDeclarative = false,
}) {
  final tokens = _streamKeyTokens(key);
  final joined = tokens.join();
  if (StreamRuleSafety.isCookieName(key)) {
    throw const StreamStorageRejected('secret_field', '不保存会话凭据');
  }
  if (_streamHeaderKeys.contains(joined) && !allowSafeHeaders) {
    throw const StreamStorageRejected('header_not_allowed', '不保存请求头');
  }
  // Only the path-aware pass above can authorize these declarative fields.
  final classified = template && const {'auth', 'tokenPath', 'signatureField'}.contains(key);
  if (!classified && _streamIsSensitiveKey(tokens)) {
    throw StreamStorageRejected(
      'secret_field',
      template ? '规则包含敏感参数，已拒绝保存' : '存储内容包含敏感字段，已拒绝保存',
    );
  }
  if (!allowAntiCrawlerDeclarative && _streamIsDangerousKey(tokens, joined)) {
    throw const StreamStorageRejected('dangerous_field', '存储内容包含危险字段，已拒绝保存');
  }
}

bool _streamIsSensitiveKey(List<String> tokens) {
  if (tokens.isEmpty) return false;
  for (final token in tokens) {
    if (_streamSensitiveTokens.contains(token)) return true;
  }
  for (var i = 0; i + 1 < tokens.length; i++) {
    if (_streamSensitivePairs.contains('${tokens[i]}${tokens[i + 1]}')) {
      return true;
    }
  }
  return false;
}

bool _streamIsDangerousKey(List<String> tokens, String joined) {
  if (joined == 'usewebview') return false;
  if (joined == 'code' || joined == 'expression') return true;
  return tokens.any(_streamDangerousKeyTokens.contains);
}

final RegExp _streamSensitiveQuery = RegExp(
  r'[?&](?:token|access_token|refresh_token|id_token|api_?key|apikey|'
  r'password|passwd|secret|client_secret|signature|sig|auth|authorization|'
  r'cookie|session|sessionid|expires|expire|exp|x-amz-signature|'
  r'x-amz-credential|x-amz-security-token|x-oss-signature|'
  r'x-oss-credential|x-oss-security-token|ossaccesskeyid|awsaccesskeyid|'
  r'key-pair-id|policy)(?:=[^&#\s]*)?(?=[&#]|$)',
  caseSensitive: false,
);
final RegExp _streamTokenLikeQueryValue = RegExp(
  r'[?&][A-Za-z0-9_.-]+=(?:[A-Za-z0-9_-]{24,}|[A-Fa-f0-9]{16,})(?=[&#]|$)',
);
final RegExp _streamUserInfoUrl = RegExp(r'://[^/\s@]+@');
final RegExp _streamJwt = RegExp(
  r'\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{4,}\b',
);
final RegExp _streamPrivateKey = RegExp(r'-----BEGIN [A-Z ]*PRIVATE KEY-----');
final RegExp _streamBearer = RegExp(
  r'^\s*(?:bearer|basic)\s+\S{4,}',
  caseSensitive: false,
);
final RegExp _streamCookieLike = RegExp(
  r'(?:^|;\s*)(?:cookie|session(?:id)?|token|auth|authorization|password|'
  r'passwd|secret|sid|csrftoken)\s*=',
  caseSensitive: false,
);
final RegExp _streamDangerousValue = RegExp(
  r'(?:javascript\s*:|vbscript\s*:|data\s*:\s*text/html|file\s*:|'
  r'<script\b|document\.cookie|\beval\s*\()',
  caseSensitive: false,
);

void _streamRejectUnsafeString(String value, {required bool template}) {
  if (_streamPrivateKey.hasMatch(value) ||
      _streamJwt.hasMatch(value) ||
      _streamUserInfoUrl.hasMatch(value) ||
      _streamBearer.hasMatch(value) ||
      _streamCookieLike.hasMatch(value)) {
    throw const StreamStorageRejected('secret_field', '存储内容包含凭据，已拒绝保存');
  }
  if (_streamSensitiveQuery.hasMatch(value) ||
      _streamTokenLikeQueryValue.hasMatch(value)) {
    throw StreamStorageRejected(
      'sensitive_url',
      template ? '规则包含敏感参数，已拒绝保存' : '不保存临时地址或敏感参数',
    );
  }
  if (!template && StreamRuleSafety.containsSecretValue(value)) {
    throw const StreamStorageRejected('secret_field', '存储内容包含凭据，已拒绝保存');
  }
  if (_streamDangerousValue.hasMatch(value)) {
    throw const StreamStorageRejected('dangerous_value', '存储内容包含危险内容，已拒绝保存');
  }
}
