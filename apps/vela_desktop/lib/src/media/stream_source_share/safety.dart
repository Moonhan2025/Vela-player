import 'dart:convert';

import '../stream_rule_adapter.dart';

import 'models.dart';

final class ShareCancelled implements Exception {
  const ShareCancelled();
}

const Set<String> topLevelRuleFields = <String>{
  'name',
  'version',
  'useNativePlayer',
  'antiCrawlerEnabled',
  'author',
  'lastUpdate',
  'api',
  'type',
  'muliSources',
  'useWebview',
  'baseURL',
  'searchURL',
  'searchList',
  'searchName',
  'searchResult',
  'chapterRoads',
  'chapterResult',
  'searchMode',
  'chapterMode',
  'searchApiConfig',
  'chapterApiConfig',
};

const Set<String> searchApiConfigFields = <String>{
  'request',
  'listPath',
  'namePath',
  'sourcePath',
  'sourceTemplate',
};

const Set<String> chapterApiConfigFields = <String>{
  'request',
  'episodePage',
  'format',
  'roadsPath',
  'roadNamePath',
  'episodesPath',
  'episodeNamePath',
  'episodeUrlPath',
  'roadNamesPath',
  'roadEpisodesPath',
  'roadSeparator',
  'episodeSeparator',
  'fieldSeparator',
};

const Set<String> requestFields = <String>{
  'method',
  'url',
  'query',
  'bodyType',
  'body',
  'data',
};

const Set<String> episodePageFields = <String>{'url', 'method', 'query'};

const Set<String> shareItemFields = <String>{
  'name',
  'version',
  'useNativePlayer',
  'antiCrawlerEnabled',
  'author',
  'lastUpdate',
  'enabled',
  'reference',
  'revision',
  'license',
  'content',
};

const Set<String> licenseFields = <String>{'name', 'notice'};

final RegExp _urlTemplatePattern = RegExp(
  r'\{\{\s*[A-Za-z_][A-Za-z0-9_]*\s*\}\}|\{[A-Za-z_][A-Za-z0-9_]*\}|(?<![A-Za-z0-9._%+-])@[A-Za-z_][A-Za-z0-9_]*',
);

final RegExp _privateHostPattern = RegExp(
  r'(?:^|[/.@:?#=\s])(?:localhost|127\.0\.0\.1|0\.0\.0\.0|'
  r'10\.\d{1,3}\.\d{1,3}\.\d{1,3}|'
  r'192\.168\.\d{1,3}\.\d{1,3}|'
  r'172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|'
  r'169\.254\.\d{1,3}\.\d{1,3}|'
  r'[a-z0-9-]+\.(?:local|internal|lan|home|corp|localhost))(?:$|[/:?#\s])',
  caseSensitive: false,
);

final List<RegExp> _localPathPatterns = <RegExp>[
  RegExp(r'(?:^|[\s\x22\x27=])[a-z]:[\\/]', caseSensitive: false),
  RegExp(r'file:', caseSensitive: false),
  RegExp(r'\\\\'),
  RegExp(r'(?:^|[\s\x22\x27=])~[\\/]', caseSensitive: false),
  RegExp(r'/(?:users|home|var|tmp|etc)/', caseSensitive: false),
  RegExp(
    r'%(?:userprofile|appdata|localappdata|temp|tmp)%',
    caseSensitive: false,
  ),
  RegExp(r'(?:^|/)\.\.(?:/|$)'),
];

const Set<String> _sensitiveQueryKeys = <String>{
  'token',
  'access_token',
  'refresh_token',
  'id_token',
  'auth',
  'authorization',
  'key',
  'api_key',
  'apikey',
  'sig',
  'sign',
  'signature',
  'secret',
  'password',
  'passwd',
  'cookie',
  'cookies',
  'session',
  'sessionid',
  'credential',
  'credentials',
  'expires',
  'expire',
  'nonce',
  'policy',
  'hmac',
};

const Set<String> _credentialTokens = <String>{
  'password',
  'passwd',
  'token',
  'tokens',
  'secret',
  'secrets',
  'apikey',
  'credential',
  'credentials',
  'auth',
  'authorization',
  'cookie',
  'cookies',
  'session',
  'sessionid',
  'account',
  'username',
  'login',
  'bearer',
  'jwt',
};

const Set<String> _signatureTokens = <String>{
  'sign',
  'signature',
  'sig',
  'nonce',
  'timestamp',
  'expires',
  'expire',
  'policy',
  'hmac',
  'checksum',
  'hash',
  'md5',
  'sha1',
  'sha256',
};

bool isUrlField(String key) =>
    key == 'baseURL' || key == 'searchURL' || key == 'sourceTemplate';

Set<StreamSourceShareIssueCode> classifyKey(String key) {
  final reasons = <StreamSourceShareIssueCode>{};
  if (key.isEmpty) return reasons;
  final lower = key.toLowerCase();
  final spaced = key
      .replaceAllMapped(RegExp(r'([a-z0-9])([A-Z])'), (m) => '${m[1]}_${m[2]}')
      .toLowerCase();
  final tokens = spaced
      .split(RegExp(r'[^a-z0-9]+'))
      .where((token) => token.isNotEmpty)
      .toSet();
  final joined = tokens.join();
  if (joined.contains('header') ||
      joined == 'useragent' ||
      tokens.contains('useragent')) {
    reasons.add(StreamSourceShareIssueCode.headerField);
  }
  if (joined.contains('proxy') ||
      tokens.any((token) => token.startsWith('proxy'))) {
    reasons.add(StreamSourceShareIssueCode.proxyField);
  }
  if (joined.contains('history') ||
      tokens.any(
        (token) =>
            token == 'history' ||
            token == 'recent' ||
            token == 'resume' ||
            token == 'lastplayed',
      )) {
    reasons.add(StreamSourceShareIssueCode.historyField);
  }
  if (joined.contains('preference') ||
      joined.contains('setting') ||
      tokens.any(
        (token) =>
            token == 'preference' ||
            token == 'preferences' ||
            token == 'setting' ||
            token == 'settings' ||
            token == 'favorite' ||
            token == 'favorites' ||
            token == 'theme' ||
            token == 'layout',
      )) {
    reasons.add(StreamSourceShareIssueCode.preferenceField);
  }
  if (tokens.any(_credentialTokens.contains) ||
      joined.contains('apikey') ||
      joined.contains('credential') ||
      joined.contains('password') ||
      joined.contains('authorization')) {
    reasons.add(StreamSourceShareIssueCode.credentialField);
  }
  if (tokens.any(_signatureTokens.contains) ||
      joined.contains('signature') ||
      lower.contains('x-amz')) {
    reasons.add(StreamSourceShareIssueCode.signatureParameter);
  }
  if (tokens.contains('path') ||
      tokens.contains('localpath') ||
      tokens.contains('filepath') ||
      joined.contains('localpath') ||
      joined.contains('filepath')) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  return reasons;
}

bool _containsLocalPath(String value) {
  for (final pattern in _localPathPatterns) {
    if (pattern.hasMatch(value)) return true;
  }
  return false;
}

bool _isPrivateOrLocalHost(String host) {
  final lower = host.toLowerCase();
  if (lower.isEmpty || lower.contains('%')) return true;
  if (lower == 'localhost' ||
      lower.endsWith('.localhost') ||
      lower.endsWith('.local') ||
      lower.endsWith('.internal') ||
      lower.endsWith('.lan') ||
      lower.endsWith('.home') ||
      lower.endsWith('.corp')) {
    return true;
  }
  if (RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$').hasMatch(lower)) {
    final parts = lower.split('.').map(int.parse).toList(growable: false);
    if (parts.any((part) => part > 255)) return true;
    if (parts[0] == 0 ||
        parts[0] == 10 ||
        parts[0] == 127 ||
        parts[0] >= 224 ||
        (parts[0] == 100 && parts[1] >= 64 && parts[1] <= 127) ||
        (parts[0] == 169 && parts[1] == 254) ||
        (parts[0] == 172 && parts[1] >= 16 && parts[1] <= 31) ||
        (parts[0] == 192 && parts[1] == 168)) {
      return true;
    }
    return false;
  }
  if (lower.contains(':')) {
    if (lower == '::1' ||
        lower == '::' ||
        lower.startsWith('fc') ||
        lower.startsWith('fd') ||
        lower.startsWith('fe8') ||
        lower.startsWith('fe9') ||
        lower.startsWith('fea') ||
        lower.startsWith('feb') ||
        lower.startsWith('::ffff:')) {
      return true;
    }
  }
  return false;
}

bool isSensitiveQueryKey(String key) {
  final lower = key.toLowerCase();
  if (_sensitiveQueryKeys.contains(lower)) return true;
  return lower.contains('token') ||
      lower.contains('signature') ||
      lower.contains('secret') ||
      lower.contains('password') ||
      lower.contains('credential') ||
      lower.startsWith('sig') ||
      lower.startsWith('sign') ||
      lower.contains('apikey') ||
      lower.contains('api_key') ||
      lower.contains('access_key') ||
      lower == 'expires' ||
      lower == 'nonce';
}

void scanUrlValue(
  String value,
  Set<StreamSourceShareIssueCode> reasons, {
  bool allowEmpty = false,
}) {
  if (value.isEmpty) {
    if (!allowEmpty) reasons.add(StreamSourceShareIssueCode.invalidRule);
    return;
  }
  if (RegExp(r'[\x00-\x20\x7f\\<>"]').hasMatch(value)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
  }
  if (_containsLocalPath(value)) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  if (StreamRuleSafety.containsDangerousValue(value)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
  }
  if (StreamRuleSafety.containsSecretValue(value)) {
    reasons.add(StreamSourceShareIssueCode.credentialValue);
  }
  if (_privateHostPattern.hasMatch(value)) {
    reasons.add(StreamSourceShareIssueCode.privateOrIntranetHost);
  }
  final safeTemplate = value.replaceAllMapped(_urlTemplatePattern, (_) => 'x');
  final uri = Uri.tryParse(safeTemplate);
  if (uri == null) {
    reasons.add(StreamSourceShareIssueCode.insecureScheme);
    return;
  }
  if (uri.scheme.toLowerCase() != 'https') {
    reasons.add(StreamSourceShareIssueCode.insecureScheme);
  }
  if (uri.host.isEmpty) {
    reasons.add(StreamSourceShareIssueCode.insecureScheme);
  }
  if (uri.userInfo.isNotEmpty) {
    reasons.add(StreamSourceShareIssueCode.credentialValue);
  }
  if (uri.hasFragment) {
    reasons.add(StreamSourceShareIssueCode.invalidRule);
  }
  if (uri.hasPort && (uri.port <= 0 || uri.port > 65535)) {
    reasons.add(StreamSourceShareIssueCode.invalidRule);
  }
  if (_isPrivateOrLocalHost(uri.host)) {
    reasons.add(StreamSourceShareIssueCode.privateOrIntranetHost);
  }
  if (RegExp(r'%(?:2e|2f|5c)', caseSensitive: false).hasMatch(uri.path) ||
      uri.pathSegments.any((segment) => segment == '..' || segment == '.')) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  final query = uri.query;
  if (query.isNotEmpty) {
    for (final pair in query.split('&')) {
      final separator = pair.indexOf('=');
      final rawKey = separator < 0 ? pair : pair.substring(0, separator);
      final rawValue = separator < 0 ? '' : pair.substring(separator + 1);
      String decodedKey;
      try {
        decodedKey = Uri.decodeQueryComponent(rawKey);
      } catch (_) {
        decodedKey = rawKey;
      }
      final decodedValue = safeDecodeQueryValue(rawValue);
      if (isSensitiveQueryKey(decodedKey)) {
        reasons.add(StreamSourceShareIssueCode.signatureParameter);
      }
      reasons.addAll(classifyKey(decodedKey));
      if (StreamRuleSafety.containsDangerousValue(decodedValue)) {
        reasons.add(StreamSourceShareIssueCode.dangerousValue);
      }
      if (StreamRuleSafety.containsSecretValue(decodedValue)) {
        reasons.add(StreamSourceShareIssueCode.credentialValue);
      }
      if (_privateHostPattern.hasMatch(decodedValue)) {
        reasons.add(StreamSourceShareIssueCode.privateOrIntranetHost);
      }
      if (_containsLocalPath(decodedValue)) {
        reasons.add(StreamSourceShareIssueCode.pathField);
      }
    }
  }
}

String safeDecodeQueryValue(String raw) {
  try {
    return Uri.decodeQueryComponent(raw);
  } catch (_) {
    return raw;
  }
}

void scanPlainString(
  String value,
  Set<StreamSourceShareIssueCode> reasons, {
  int maxLength = 4096,
}) {
  if (value.length > maxLength) {
    reasons.add(StreamSourceShareIssueCode.contentTooLarge);
  }
  if (RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(value)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
  }
  if (_containsLocalPath(value)) {
    reasons.add(StreamSourceShareIssueCode.pathField);
  }
  if (StreamRuleSafety.containsDangerousValue(value)) {
    reasons.add(StreamSourceShareIssueCode.dangerousValue);
  }
  if (StreamRuleSafety.containsSecretValue(value)) {
    reasons.add(StreamSourceShareIssueCode.credentialValue);
  }
  if (_privateHostPattern.hasMatch(value)) {
    reasons.add(StreamSourceShareIssueCode.privateOrIntranetHost);
  }
  final sensitive = RegExp(
    r'[?&](?:token|access_token|refresh_token|api_?key|sig|sign|signature|auth|secret|password|cookie|session|expires|nonce|hmac)=',
    caseSensitive: false,
  );
  if (sensitive.hasMatch(value)) {
    reasons.add(StreamSourceShareIssueCode.signatureParameter);
  }
}

void checkCancellation(StreamSourceShareCancellation? cancellation) {
  if (cancellation?.isCancelled ?? false) {
    throw const ShareCancelled();
  }
}

void prescanLimits(
  Object? value,
  int depth,
  int maxDepth,
  int maxNodes,
  int maxContentBytes,
  StreamSourceShareCancellation? cancellation,
  Set<StreamSourceShareIssueCode> reasons,
  List<int> counter,
) {
  checkCancellation(cancellation);
  if (reasons.contains(StreamSourceShareIssueCode.contentTooDeep) ||
      reasons.contains(StreamSourceShareIssueCode.contentTooLarge)) {
    return;
  }
  if (depth > maxDepth) {
    reasons.add(StreamSourceShareIssueCode.contentTooDeep);
    return;
  }
  counter[0] += 1;
  if (counter[0] > maxNodes) {
    reasons.add(StreamSourceShareIssueCode.contentTooDeep);
    return;
  }
  if (value == null || value is bool || value is String) {
    if (value is String && utf8.encode(value).length > maxContentBytes) {
      reasons.add(StreamSourceShareIssueCode.contentTooLarge);
    }
    return;
  }
  if (value is num) {
    if (value is double && !value.isFinite) {
      reasons.add(StreamSourceShareIssueCode.invalidFieldType);
    }
    return;
  }
  if (value is List) {
    for (final item in value) {
      prescanLimits(
        item,
        depth + 1,
        maxDepth,
        maxNodes,
        maxContentBytes,
        cancellation,
        reasons,
        counter,
      );
    }
    return;
  }
  if (value is Map) {
    for (final entry in value.entries) {
      if (entry.key is! String) {
        reasons.add(StreamSourceShareIssueCode.invalidFieldType);
        continue;
      }
      prescanLimits(
        entry.value,
        depth + 1,
        maxDepth,
        maxNodes,
        maxContentBytes,
        cancellation,
        reasons,
        counter,
      );
    }
    return;
  }
  reasons.add(StreamSourceShareIssueCode.invalidFieldType);
}
